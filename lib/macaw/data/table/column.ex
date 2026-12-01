defmodule Macaw.Data.Table.Column do
  @moduledoc false
  # One table column's storage (spec/01 §1.1): a type's values packed into Arrow's own
  # buffers where the values allow it, kept as a list where they don't. Packing never
  # changes a value: every form reads back values `==` to those given.
  #
  # Every buffer is little-endian, and every bitmap least-significant-bit first, as Arrow
  # numbers bits: value i is bit (i rem 8) of byte (i div 8), its padding bits 0. A slot
  # whose value is missing holds zeros. Each form, and its Arrow equivalent:
  #
  #   {:int64, data, validity}                  int64
  #   {:float64, data, validity}                float64
  #   {:integral, data, validity, integral}     `macaw.integral`, a struct of the float64
  #                                             values (first) and a bool child, the
  #                                             bitmap of the slots that were integers
  #   {:union, types, offsets, {ints, ints_validity}, floats}
  #                                             a dense union of int64 (type id 0) and
  #                                             float64 (type id 1): per slot an int8 type
  #                                             id and an int32 offset into that child; a
  #                                             missing value is a missing int64 slot
  #   {:utc, us, validity, precision}           timestamp[us, UTC]
  #   {:zoned, us, validity, precision, zones, codes}
  #                                             `macaw.zoned`: UTC microseconds, and an
  #                                             int32 code per value into zones, a tuple of
  #                                             {time_zone, zone_abbr, utc_offset,
  #                                             std_offset}, in first-appearance order
  #   {:naive, us, validity, precision}         timestamp[us] with no zone: wall-clock
  #                                             microseconds since 1970-01-01 00:00:00
  #   {:date, days, validity}                   date32: int32 days since 1970-01-01
  #   {:text, offsets, data, validity}          utf8: n + 1 int32 offsets into data,
  #                                             every string valid UTF-8
  #   {:binary, offsets, data, validity}        binary: the same, a string not UTF-8
  #   {:dictionary, codes, validity, {offsets, data}, booleans}
  #                                             dictionary<int32, utf8>: an int32 code per
  #                                             value into a text column of the distinct
  #                                             strings, in first-appearance order;
  #                                             booleans `nil`, or {kinds, values} bitmaps
  #                                             of the slots holding a boolean and its
  #                                             value: `macaw.category`, a struct of the
  #                                             dictionary (first) and a bool child
  #   {:bool, values, validity}                 bool: the values a bitmap
  #   {:point, xs, ys, validity}                `macaw.point`, a struct of two number
  #                                             columns, x (first) and y, each in the
  #                                             form above its coordinates take
  #                                             (`Column.Point`)
  #   {:terms, codes, validity, terms}         `:term`, no Arrow form: an int32 code per
  #                                             value into terms, a tuple of the distinct
  #                                             values in first-appearance order, each
  #                                             the term given (`Column.Terms`)
  #   {:list, values}                           the values as given, where no packed form
  #                                             of the column's type holds them; a
  #                                             category's atom as its string
  #
  # A time's precision, the microsecond's second element, is an integer 0..6 when every
  # value shares it (Arrow field metadata), else a binary of one byte per value (a uint8
  # struct field: `macaw.zoned`'s, or `macaw.precise`'s beside a UTC or naive instant).

  alias Macaw.Data.Native
  alias Macaw.Data.Table.{Bitmap, Digest, Indexes}
  alias Macaw.Data.Table.Column.{Point, Terms}

  @typedoc "A column's storage, one of the forms above."
  @type t :: tuple()

  @s64_min -0x8000000000000000
  @s64_max 0x7FFFFFFFFFFFFFFF
  # A float64 holds every integer within ±2^53 exactly.
  @exact 0x20000000000000
  @s32_max 0x7FFFFFFF
  @utc {"Etc/UTC", "UTC", 0, 0}

  defguardp exact?(v) when is_integer(v) and v >= -@exact and v <= @exact
  defguardp s64?(v) when is_integer(v) and v >= @s64_min and v <= @s64_max

  # -- packing ----------------------------------------------------------------------------

  # A `:point` value: a pair of numbers, any range (a position or an x/y point). What a
  # `:point` column packs, and what `Table.column_types/1` infers one from (macaw_data#298).
  @doc false
  @spec point?(term()) :: boolean()
  def point?({x, y}) when is_number(x) and is_number(y), do: true
  def point?(_value), do: false

  @doc false
  @spec pack(atom(), [term()], term()) :: {:ok, t()} | {:error, [{list(), term()}, ...]}
  def pack(:number, values, name) do
    case number_form(values, false, false, false) do
      :fault -> {:error, faults(values, name, &is_number/1, :number)}
      form -> {:ok, number(form, values)}
    end
  end

  def pack(:time, values, name) do
    case time_form(values, nil) do
      :fault -> {:error, faults(values, name, &time?/1, :time)}
      form -> {:ok, time(form, values)}
    end
  end

  def pack(:point, values, name) do
    case faults(values, name, &point?/1, :point) do
      [] -> {:ok, Point.pack(values)}
      faults -> {:error, faults}
    end
  end

  def pack(:text, values, _name) do
    case text(values, <<0::32>>, [], 0, true) do
      {offsets, data, last, true} when last <= @s32_max ->
        {:ok, {:text, offsets, data, Bitmap.validity(values)}}

      {offsets, data, last, false} when last <= @s32_max ->
        {:ok, {:binary, offsets, data, Bitmap.validity(values)}}

      _ ->
        {:ok, {:list, values}}
    end
  end

  def pack(:category, values, _name),
    do: {:ok, category(category_form(values, false, false), values)}

  # A `:term` column holds each distinct value once (macaw_data#235, #447): a column of any
  # nested term repeats few of them, and the tuple of terms is no larger than the list.
  def pack(:term, values, _name), do: {:ok, Terms.pack(values)}

  @doc false
  # A piece of a column packed, its faults' indexes counted from `at`: `pack/3`'s, and a
  # value that is not data (a function, a PID, a reference, a port, an improper list),
  # which has no digest (spec/01 §1.1.2), `{[name, i], :not_data}`. Only the list form and
  # the terms form hold values as given, so only they are read for them: the terms form's
  # distinct terms once each, and its values only where one is not data.
  @spec piece(atom(), [term()], term(), non_neg_integer()) ::
          {:ok, t()} | {:error, [{list(), term()}, ...]}
  def piece(type, values, name, at) do
    case pack(type, values, name) do
      {:ok, {:list, list} = col} ->
        data(col, list, name, at)

      {:ok, {:terms, _codes, _validity, terms} = col} ->
        if Enum.all?(Tuple.to_list(terms), &Digest.data?/1),
          do: {:ok, col},
          else: data(col, values, name, at)

      {:ok, col} ->
        {:ok, col}

      {:error, faults} ->
        {:error, Enum.map(faults, fn {[name, i], fault} -> {[name, i + at], fault} end)}
    end
  end

  @doc false
  # A column a step adds, of `size` rows (spec/04 §1.4): its values packed as `piece/4`
  # packs them, or a column the step wrote packed itself, kept as it is: an int64 or
  # float64 column of a number, a UTC column of a time, each of `size` slots with its
  # validity. Any other, or another count, is `{[name], {:length, size}}`.
  @spec written(atom(), [term()] | t(), term(), non_neg_integer()) ::
          {:ok, t()} | {:error, [{list(), term()}, ...]}
  def written(type, values, name, size) when is_list(values) do
    if length(values) == size,
      do: piece(type, values, name, 0),
      else: {:error, [{[name], {:length, size}}]}
  end

  def written(type, column, name, size) do
    if written_rows(type, column) == size,
      do: {:ok, column},
      else: {:error, [{[name], {:length, size}}]}
  end

  @doc false
  # The rows of a column a step wrote packed (`written/4`), `nil` for any other form.
  @spec written_rows(atom(), term()) :: non_neg_integer() | nil
  def written_rows(:number, {form, data, validity}) when form in [:int64, :float64],
    do: slots(data, validity)

  def written_rows(:time, {:utc, us, validity, precision}) when precision in 0..6,
    do: slots(us, validity)

  def written_rows(_type, _column), do: nil

  defp slots(data, validity) when is_binary(data) and is_binary(validity) do
    n = div(byte_size(data), 8)
    if rem(byte_size(data), 8) == 0 and byte_size(validity) == div(n + 7, 8), do: n
  end

  defp slots(_data, _validity), do: nil

  # The column, or each value of it that is not data, by its path.
  defp data(col, values, name, at) do
    case for(
           {v, i} <- Enum.with_index(values, at),
           not Digest.data?(v),
           do: {[name, i], :not_data}
         ) do
      [] -> {:ok, col}
      faults -> {:error, faults}
    end
  end

  defp faults(values, name, ok?, type) do
    for {v, i} <- Enum.with_index(values), v != nil, not ok?.(v), do: {[name, i], {:type, type}}
  end

  # -- numbers ----------------------------------------------------------------------------

  # The narrowest faithful form of a number column, in one pass: int64 when every value is
  # an integer that fits, float64 when every one is a float, integral when both and every
  # integer is exact as a float, a union when one isn't, a list past int64; `:fault` for a
  # value that is not a number.
  defp number_form([], ints?, floats?, wide?) do
    cond do
      not floats? -> :int64
      not ints? -> :float64
      wide? -> :union
      true -> :integral
    end
  end

  defp number_form([nil | rest], i, f, w), do: number_form(rest, i, f, w)
  defp number_form([v | rest], _i, f, w) when exact?(v), do: number_form(rest, true, f, w)
  defp number_form([v | rest], _i, f, _w) when s64?(v), do: number_form(rest, true, f, true)
  defp number_form([v | rest], i, _f, w) when is_float(v), do: number_form(rest, i, true, w)

  defp number_form([v | rest], _i, _f, _w) when is_integer(v),
    do: if(Enum.all?(rest, &(is_nil(&1) or is_number(&1))), do: :list, else: :fault)

  defp number_form(_values, _i, _f, _w), do: :fault

  defp number(:int64, values),
    do:
      {:int64, for(v <- values, into: <<>>, do: <<v || 0::signed-little-64>>),
       Bitmap.validity(values)}

  defp number(:float64, values),
    do:
      {:float64, for(v <- values, into: <<>>, do: <<v || 0.0::float-little-64>>),
       Bitmap.validity(values)}

  defp number(:integral, values) do
    data = for v <- values, into: <<>>, do: <<(v || 0) / 1::float-little-64>>
    {:integral, data, Bitmap.validity(values), Bitmap.from(values, &is_integer/1)}
  end

  defp number(:union, values) do
    {types, offsets, ints, floats} = union(values, <<>>, <<>>, <<>>, <<>>, 0, 0)
    ints_validity = values |> Enum.reject(&is_float/1) |> Bitmap.validity()
    {:union, types, offsets, {ints, ints_validity}, floats}
  end

  defp number(:list, values), do: {:list, values}

  # A dense union in one pass: each slot's type id and offset, and each child's values.
  defp union([], types, offsets, ints, floats, _ni, _nf), do: {types, offsets, ints, floats}

  defp union([v | rest], types, offsets, ints, floats, ni, nf) when is_float(v) do
    union(
      rest,
      <<types::binary, 1>>,
      <<offsets::binary, nf::signed-little-32>>,
      ints,
      <<floats::binary, v::float-little-64>>,
      ni,
      nf + 1
    )
  end

  defp union([v | rest], types, offsets, ints, floats, ni, nf) do
    union(
      rest,
      <<types::binary, 0>>,
      <<offsets::binary, ni::signed-little-32>>,
      <<ints::binary, v || 0::signed-little-64>>,
      floats,
      ni + 1,
      nf
    )
  end

  # -- times ------------------------------------------------------------------------------

  defp time?(%DateTime{}), do: true
  defp time?(%NaiveDateTime{}), do: true
  defp time?(%Date{}), do: true
  defp time?(_), do: false

  # Which kind of time every value is, `DateTime`, `NaiveDateTime` or `Date`, each in the
  # ISO calendar; `:list` when kinds or calendars mix; `:fault` for a value not a time.
  defp time_form([], kind), do: kind || DateTime
  defp time_form([nil | rest], kind), do: time_form(rest, kind)

  defp time_form([%module{calendar: Calendar.ISO} | rest], kind)
       when module in [DateTime, NaiveDateTime, Date] and (kind == nil or kind == module),
       do: time_form(rest, module)

  defp time_form([v | rest], _kind) do
    if time?(v) and Enum.all?(rest, &(is_nil(&1) or time?(&1))), do: :list, else: :fault
  end

  defp time(DateTime, values) do
    {us, precision, codes, zones} = datetimes(values, <<>>, <<>>, <<>>, %{}, nil)

    case Map.keys(zones) do
      keys when keys in [[], [@utc]] ->
        {:utc, us, Bitmap.validity(values), precision}

      _ ->
        zones = zones |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 0)) |> List.to_tuple()
        {:zoned, us, Bitmap.validity(values), precision, zones, codes}
    end
  end

  defp time(NaiveDateTime, values) do
    {us, precision} = naives(values, <<>>, <<>>, nil)
    {:naive, us, Bitmap.validity(values), precision}
  end

  defp time(Date, values) do
    days = for d <- values, into: <<>>, do: <<if(d, do: date_days(d), else: 0)::signed-little-32>>
    {:date, days, Bitmap.validity(values)}
  end

  defp time(:list, values), do: {:list, values}

  # A `DateTime` column in one pass: each value's UTC microseconds, precision and zone
  # code, the zones numbered as they first appear. `uniform` is the precision every value
  # so far shares, `:mixed` once two differ.
  defp datetimes([], us, precisions, codes, zones, uniform),
    do: {us, precision(uniform, precisions), codes, zones}

  defp datetimes([nil | rest], us, precisions, codes, zones, uniform),
    do:
      datetimes(
        rest,
        <<us::binary, 0::64>>,
        <<precisions::binary, 0>>,
        <<codes::binary, 0::32>>,
        zones,
        uniform
      )

  defp datetimes([t | rest], us, precisions, codes, zones, uniform) do
    zone = {t.time_zone, t.zone_abbr, t.utc_offset, t.std_offset}

    {code, zones} =
      case zones do
        %{^zone => code} -> {code, zones}
        _ -> {map_size(zones), Map.put(zones, zone, map_size(zones))}
      end

    {_, p} = t.microsecond
    instant = wall_us(t) - (t.utc_offset + t.std_offset) * 1_000_000

    datetimes(
      rest,
      <<us::binary, instant::signed-little-64>>,
      <<precisions::binary, p>>,
      <<codes::binary, code::signed-little-32>>,
      zones,
      same(uniform, p)
    )
  end

  defp naives([], us, precisions, uniform), do: {us, precision(uniform, precisions)}

  defp naives([nil | rest], us, precisions, uniform),
    do: naives(rest, <<us::binary, 0::64>>, <<precisions::binary, 0>>, uniform)

  defp naives([t | rest], us, precisions, uniform) do
    {_, p} = t.microsecond

    naives(
      rest,
      <<us::binary, wall_us(t)::signed-little-64>>,
      <<precisions::binary, p>>,
      same(uniform, p)
    )
  end

  defp same(nil, p), do: p
  defp same(p, p), do: p
  defp same(_uniform, _p), do: :mixed

  # The column's precision: the one every value shares, else one byte per value. A column
  # with no value has microsecond precision, which nothing reads.
  defp precision(nil, _precisions), do: 6
  defp precision(:mixed, precisions), do: precisions
  defp precision(p, _precisions), do: p

  # Wall-clock microseconds since 1970-01-01 00:00:00 from a time's fields, rather than
  # through `DateTime`'s own conversion: a fifth of the work per value (macaw#185).
  # `:calendar` counts days from year 0, so a time before it takes `NaiveDateTime`'s own
  # way; the two agree everywhere.
  @epoch_days :calendar.date_to_gregorian_days(1970, 1, 1)
  @day_us 86_400_000_000
  @year_zero_us -@epoch_days * @day_us
  @epoch ~N[1970-01-01 00:00:00.000000]

  defp wall_us(%{year: y} = t) when y >= 0 do
    {us, _precision} = t.microsecond
    days = :calendar.date_to_gregorian_days(y, t.month, t.day) - @epoch_days
    (days * 86_400 + t.hour * 3600 + t.minute * 60 + t.second) * 1_000_000 + us
  end

  defp wall_us(t) do
    {us, _precision} = t.microsecond

    %NaiveDateTime{
      year: t.year,
      month: t.month,
      day: t.day,
      hour: t.hour,
      minute: t.minute,
      second: t.second,
      microsecond: {us, 6}
    }
    |> NaiveDateTime.diff(@epoch, :microsecond)
  end

  defp date_days(%Date{year: y} = d) when y >= 0,
    do: :calendar.date_to_gregorian_days(y, d.month, d.day) - @epoch_days

  defp date_days(%Date{} = d), do: Date.diff(d, ~D[1970-01-01])

  # A time's fields from its wall-clock microseconds, the inverse of `wall_us/1`.
  defp fields(us) when us >= @year_zero_us do
    days = Integer.floor_div(us, @day_us)
    in_day = us - days * @day_us
    {year, month, day} = :calendar.gregorian_days_to_date(@epoch_days + days)
    seconds = div(in_day, 1_000_000)

    {year, month, day, div(seconds, 3600), rem(div(seconds, 60), 60), rem(seconds, 60),
     rem(in_day, 1_000_000)}
  end

  defp fields(us) do
    t = NaiveDateTime.add(@epoch, us, :microsecond)
    {t.year, t.month, t.day, t.hour, t.minute, t.second, elem(t.microsecond, 0)}
  end

  @doc false
  # A naive time of wall-clock microseconds `us` at precision `p`.
  @spec naive(integer(), 0..6) :: NaiveDateTime.t()
  def naive(us, p) do
    {year, month, day, hour, minute, second, micro} = fields(us)

    %NaiveDateTime{
      year: year,
      month: month,
      day: day,
      hour: hour,
      minute: minute,
      second: second,
      microsecond: {micro, p},
      calendar: Calendar.ISO
    }
  end

  # Built from the fields directly where the date is from year 0: the common case, and
  # the hot one when rows are read.
  @doc false
  # A time of UTC microseconds `instant` at precision `p` in a whole zone.
  @spec datetime(integer(), 0..6, tuple()) :: DateTime.t()
  def datetime(instant, p, {time_zone, zone_abbr, utc_offset, std_offset})
      when instant + (utc_offset + std_offset) * 1_000_000 >= @year_zero_us do
    us = instant + (utc_offset + std_offset) * 1_000_000
    days = Integer.floor_div(us, @day_us)
    in_day = us - days * @day_us
    {year, month, day} = :calendar.gregorian_days_to_date(@epoch_days + days)
    seconds = div(in_day, 1_000_000)

    %DateTime{
      year: year,
      month: month,
      day: day,
      hour: div(seconds, 3600),
      minute: rem(div(seconds, 60), 60),
      second: rem(seconds, 60),
      microsecond: {rem(in_day, 1_000_000), p},
      time_zone: time_zone,
      zone_abbr: zone_abbr,
      utc_offset: utc_offset,
      std_offset: std_offset,
      calendar: Calendar.ISO
    }
  end

  def datetime(instant, p, {time_zone, zone_abbr, utc_offset, std_offset}) do
    {year, month, day, hour, minute, second, micro} =
      fields(instant + (utc_offset + std_offset) * 1_000_000)

    %DateTime{
      year: year,
      month: month,
      day: day,
      hour: hour,
      minute: minute,
      second: second,
      microsecond: {micro, p},
      time_zone: time_zone,
      zone_abbr: zone_abbr,
      utc_offset: utc_offset,
      std_offset: std_offset,
      calendar: Calendar.ISO
    }
  end

  @doc false
  # A date of `days` since 1970-01-01.
  @spec date(integer()) :: Date.t()
  def date(days) when days >= -@epoch_days do
    {year, month, day} = :calendar.gregorian_days_to_date(@epoch_days + days)
    %Date{year: year, month: month, day: day, calendar: Calendar.ISO}
  end

  def date(days), do: Date.add(~D[1970-01-01], days)

  # -- text and categories ----------------------------------------------------------------

  # Strings as Arrow's utf8 buffers, in one pass: the offsets, the data, the last offset,
  # which must fit int32, and whether every string is valid UTF-8; `:list` at a value not
  # a binary. A missing value takes no bytes.
  #
  # Every string is valid exactly when the data is and no string starts with a
  # continuation byte (0b10xxxxxx): a boundary inside a character starts with one. So the
  # data is checked once, not each string.
  defp text([], offsets, data, at, utf8?) do
    data = IO.iodata_to_binary(:lists.reverse(data))
    {offsets, data, at, utf8? and String.valid?(data)}
  end

  defp text([nil | rest], offsets, data, at, utf8?),
    do: text(rest, <<offsets::binary, at::signed-little-32>>, data, at, utf8?)

  defp text([s | rest], offsets, data, at, utf8?) when is_binary(s) do
    at = at + byte_size(s)

    text(
      rest,
      <<offsets::binary, at::signed-little-32>>,
      [s | data],
      at,
      utf8? and not match?(<<0b10::2, _::bitstring>>, s)
    )
  end

  defp text(_values, _offsets, _data, _at, _utf8?), do: :list

  # A category column's form: booleans alone as a bitmap; strings and atoms as one
  # dictionary, an atom as the string that spells it, with any booleans beside them in a
  # side bitmap; values of any other type a list. A column with no value is a dictionary.
  defp category_form([], names?, booleans?) do
    cond do
      booleans? and not names? -> :bool
      true -> {:dictionary, booleans?}
    end
  end

  defp category_form([nil | rest], names?, booleans?),
    do: category_form(rest, names?, booleans?)

  defp category_form([v | rest], names?, _booleans?) when is_boolean(v),
    do: category_form(rest, names?, true)

  defp category_form([v | rest], _names?, booleans?) when is_binary(v) or is_atom(v),
    do: category_form(rest, true, booleans?)

  defp category_form(_values, _names?, _booleans?), do: :list

  defp category(:bool, values),
    do: {:bool, Bitmap.from(values, &(&1 == true)), Bitmap.validity(values)}

  defp category({:dictionary, booleans?}, values) do
    case dictionary(values, <<>>, %{}, [], 0) do
      {codes, strings} ->
        {offsets, data, _last, true} = text(:lists.reverse(strings), <<0::32>>, [], 0, true)

        booleans =
          if booleans?,
            do: {Bitmap.from(values, &is_boolean/1), Bitmap.from(values, &(&1 == true))}

        {:dictionary, codes, Bitmap.validity(values), {offsets, data}, booleans}

      :invalid ->
        category(:list, values)
    end
  end

  defp category(:list, values), do: {:list, Enum.map(values, &spelled/1)}

  # A category value as the column holds it: an atom as the string that spells it, `nil`,
  # `true` and `false` as themselves.
  defp spelled(v) when is_atom(v) and not is_boolean(v) and v != nil, do: Atom.to_string(v)
  defp spelled(v), do: v

  # Each value's code, the `next` strings numbered as they first appear (`strings`, last
  # first). `seen` holds each string's code, and each atom's beside it, so an atom is
  # spelled out once. A boolean's slot holds code 0 (its value is in the side bitmap); a
  # string not valid UTF-8 is `:invalid`, since the dictionary is Arrow's utf8.
  defp dictionary([], codes, _seen, strings, _next), do: {codes, strings}

  defp dictionary([v | rest], codes, seen, strings, next) when is_boolean(v) or v == nil,
    do: dictionary(rest, <<codes::binary, 0::32>>, seen, strings, next)

  defp dictionary([v | rest], codes, seen, strings, next) when is_map_key(seen, v) do
    code = :erlang.map_get(v, seen)
    dictionary(rest, <<codes::binary, code::little-32>>, seen, strings, next)
  end

  defp dictionary([v | rest], codes, seen, strings, next) do
    s = spelled(v)

    case seen do
      %{^s => code} ->
        seen = Map.put(seen, v, code)
        dictionary(rest, <<codes::binary, code::little-32>>, seen, strings, next)

      _ ->
        if String.valid?(s) do
          seen = seen |> Map.put(s, next) |> Map.put(v, next)
          dictionary(rest, <<codes::binary, next::little-32>>, seen, [s | strings], next + 1)
        else
          :invalid
        end
    end
  end

  # -- reading ----------------------------------------------------------------------------

  @doc false
  # The `n` values of a column, in order, `nil` where one is missing.
  @spec values(t(), non_neg_integer()) :: [term()]
  def values({:list, values}, _n), do: values

  def values({:int64, data, validity}, n),
    do: gaps(for(<<v::signed-little-64 <- data>>, do: v), valid(validity, n))

  def values({:float64, data, validity}, n),
    do: gaps(for(<<v::float-little-64 <- data>>, do: v), valid(validity, n))

  def values({:integral, data, validity, integral}, n) do
    floats = for <<v::float-little-64 <- data>>, do: v
    integrals(floats, Bitmap.bits(integral, n), valid(validity, n))
  end

  def values({:union, types, offsets, ints, floats}, _n) do
    offsets = for <<o::signed-little-32 <- offsets>>, do: o

    for {type, o} <- Enum.zip(:binary.bin_to_list(types), offsets),
        do: slot(type, o, ints, floats)
  end

  def values({:utc, us, validity, precision}, n),
    do: times(us, valid(validity, n), precision, @utc)

  def values({:zoned, us, validity, precision, zones, codes}, n),
    do: zoned(us, valid(validity, n), precision, zones, codes)

  def values({:naive, us, validity, precision}, n),
    do: times(us, valid(validity, n), precision, nil)

  def values({:date, days, validity}, n),
    do: gaps(for(<<d::signed-little-32 <- days>>, do: date(d)), valid(validity, n))

  def values({form, offsets, data, validity}, n) when form in [:text, :binary],
    do: strings(data, for(<<o::signed-little-32 <- offsets>>, do: o), valid(validity, n))

  def values({:dictionary, codes, validity, {offsets, data}, booleans}, n) do
    strings = dictionary_reader(offsets, data, n)

    case booleans do
      nil ->
        decode(codes, valid(validity, n), strings)

      {kinds, values} ->
        decode(
          codes,
          Bitmap.bits(validity, n),
          Bitmap.bits(kinds, n),
          Bitmap.bits(values, n),
          strings
        )
    end
  end

  def values({:bool, values, validity}, n),
    do: gaps(Enum.map(Bitmap.bits(values, n), &(&1 == 1)), valid(validity, n))

  def values({:point, _xs, _ys, _validity} = column, n), do: Point.values(column, n)
  def values({:terms, _codes, _validity, _terms} = column, n), do: Terms.values(column, n)

  # A validity bitmap as the decoders read it: `:all` when no value is missing, so none
  # expands it, else its first `n` bits.
  defp valid(validity, n),
    do: if(Bitmap.all?(validity, n), do: :all, else: Bitmap.bits(validity, n))

  @doc false
  # The rows of a packed number column with no value missing whose value compares with
  # the number `value` as `test` says (`:lt`, `:lte`, `:gt`, `:gte`), ascending, the values
  # buffer scanned as it lies: `{:ok, rows}`. A packed time column (`:utc`, `:zoned`,
  # `:naive`, `:date`) is compared the same way against an instant in Unix microseconds
  # (`Macaw.Data.Source.Order.instant/1`), its buffer holding exactly those (a naive
  # column's by its wall clock) or days since 1970 (a date's midnight), under an ordering,
  # `:eq` or `:ne`, a missing value passing `:ne` alone. `:general` for any other column,
  # test or value, which a caller reads value by value. `into: :packed` answers the rows
  # packed (`Indexes`), as the filter gathers them, built as they are found with no list
  # (macaw_data#484); `:list`, the default, a list.
  @compares [:lt, :lte, :gt, :gte, :eq, :ne]
  @spec where(t(), non_neg_integer(), atom(), term(), :list | :packed) ::
          {:ok, [non_neg_integer()] | binary()} | :general
  def where(column, n, test, value, into \\ :list)

  def where({form, data, validity}, n, test, value, into)
      when form in [:int64, :float64] and test in [:lt, :lte, :gt, :gte] and is_number(value) do
    if Bitmap.all?(validity, n),
      do: {:ok, where(form, test, data, value, 0, acc(into))},
      else: :general
  end

  def where({form, us, validity, _precision}, n, test, instant, into)
      when form in [:utc, :naive] and test in @compares and is_integer(instant),
      do: {:ok, instants(us, valid(validity, n), test, instant, acc(into))}

  def where({:zoned, us, validity, _precision, _zones, _codes}, n, test, instant, into)
      when test in @compares and is_integer(instant),
      do: {:ok, instants(us, valid(validity, n), test, instant, acc(into))}

  def where({:date, days, validity}, n, test, instant, into)
      when test in @compares and is_integer(instant),
      do: {:ok, days(test, days, valid(validity, n), instant, 0, acc(into))}

  def where(_column, _n, _test, _value, _into), do: :general

  defp acc(:list), do: []
  defp acc(:packed), do: <<>>

  defp instants(us, :all, test, x, acc), do: where(:int64, test, us, x, 0, acc)
  defp instants(us, bits, test, x, acc), do: present(test, us, bits, x, 0, acc)

  # A row kept: consed to a list, or appended to packed indexes (`Indexes`) in place, the
  # caller's choice of accumulator; either costs the scan no call.
  defmacrop kept(acc, i) do
    quote do
      case unquote(acc) do
        acc when is_list(acc) -> [unquote(i) | acc]
        acc -> <<acc::binary, unquote(i)::little-32>>
      end
    end
  end

  defp done(acc) when is_list(acc), do: :lists.reverse(acc)
  defp done(acc), do: acc

  # An int64 buffer's slots compared where the validity bit is set; `ne` passes a missing
  # slot too, as the negation of `eq`.
  for {test, op} <- [lt: :<, lte: :<=, gt: :>, gte: :>=, eq: :==] do
    defp present(unquote(test), <<v::signed-little-64, rest::binary>>, [1 | bits], x, i, acc)
         when unquote(op)(v, x),
         do: present(unquote(test), rest, bits, x, i + 1, kept(acc, i))
  end

  defp present(:ne, <<v::signed-little-64, rest::binary>>, [bit | bits], x, i, acc)
       when bit == 0 or v != x,
       do: present(:ne, rest, bits, x, i + 1, kept(acc, i))

  defp present(test, <<_::64, rest::binary>>, [_ | bits], x, i, acc),
    do: present(test, rest, bits, x, i + 1, acc)

  defp present(_test, _rest, [], _x, _i, acc), do: done(acc)

  # A date32 buffer's days, each at its midnight in Unix microseconds, compared where the
  # validity bit is set (`:all`, every slot); `ne` passes a missing slot too.
  @day_us 86_400_000_000
  for {test, op} <- [lt: :<, lte: :<=, gt: :>, gte: :>=, eq: :==] do
    defp days(unquote(test), <<d::signed-little-32, rest::binary>>, bits, x, i, acc)
         when (bits == :all or hd(bits) == 1) and unquote(op)(d * @day_us, x),
         do: days(unquote(test), rest, tail(bits), x, i + 1, kept(acc, i))
  end

  defp days(:ne, <<d::signed-little-32, rest::binary>>, bits, x, i, acc)
       when (bits != :all and hd(bits) == 0) or d * @day_us != x,
       do: days(:ne, rest, tail(bits), x, i + 1, kept(acc, i))

  defp days(test, <<_::32, rest::binary>>, bits, x, i, acc),
    do: days(test, rest, tail(bits), x, i + 1, acc)

  defp days(_test, <<>>, _bits, _x, _i, acc), do: done(acc)

  defp tail(:all), do: :all
  defp tail([_ | bits]), do: bits

  for {test, op} <- [lt: :<, lte: :<=, gt: :>, gte: :>=, eq: :==, ne: :!=] do
    defp where(:float64, unquote(test), <<v::float-little-64, rest::binary>>, x, i, acc)
         when unquote(op)(v, x),
         do: where(:float64, unquote(test), rest, x, i + 1, kept(acc, i))

    defp where(:int64, unquote(test), <<v::signed-little-64, rest::binary>>, x, i, acc)
         when unquote(op)(v, x),
         do: where(:int64, unquote(test), rest, x, i + 1, kept(acc, i))
  end

  defp where(form, test, <<_::64, rest::binary>>, x, i, acc),
    do: where(form, test, rest, x, i + 1, acc)

  defp where(_form, _test, <<>>, _x, _i, acc), do: done(acc)

  @doc false
  # The `n` instants of a packed time column (`:utc`, `:zoned`, `:naive`, `:date`), in
  # order, `nil` where a value is missing: each `Macaw.Data.Source.Order.instant/1` of its
  # value, read from the buffer as it lies (UTC microseconds, a naive column's wall clock,
  # a date's midnight), building no time. `:general` for any other column, which a caller
  # reads value by value.
  @spec instants(t(), non_neg_integer()) :: [integer() | nil] | :general
  def instants({form, us, validity, _precision}, n) when form in [:utc, :naive],
    do: gaps(for(<<v::signed-little-64 <- us>>, do: v), valid(validity, n))

  def instants({:zoned, us, validity, _precision, _zones, _codes}, n),
    do: gaps(for(<<v::signed-little-64 <- us>>, do: v), valid(validity, n))

  def instants({:date, days, validity}, n),
    do: gaps(for(<<d::signed-little-32 <- days>>, do: d * @day_us), valid(validity, n))

  def instants(_column, _n), do: :general

  @doc false
  # The `n` positions of a window column, in order, `nil` where one is missing, as
  # `Origin.position/1` places a value: a time's instant in microseconds, read from its
  # buffer where its form holds one, and a number itself.
  @spec positions(t(), non_neg_integer()) :: [number() | nil]
  def positions(column, n) do
    case instants(column, n) do
      :general -> column |> values(n) |> Enum.map(&Macaw.Data.Table.Origin.position/1)
      instants -> instants
    end
  end

  @doc false
  # A dictionary column's codes, `nil` where a value is missing, and its strings by code:
  # a grouping reads the codes and names a group once (spec/04 §4.10).
  @spec codes(t(), non_neg_integer()) :: {[non_neg_integer() | nil], tuple()}
  def codes({:dictionary, codes, validity, {offsets, data}, nil}, n) do
    offsets = for <<o::signed-little-32 <- offsets>>, do: o
    strings = data |> strings(offsets, :all) |> List.to_tuple()
    {gaps(for(<<c::little-32 <- codes>>, do: c), valid(validity, n)), strings}
  end

  @doc false
  # A dictionary's strings, in code order.
  @spec dictionary_strings({binary(), binary()}) :: [binary()]
  def dictionary_strings({offsets, data}) do
    offsets = for <<o::signed-little-32 <- offsets>>, do: o
    strings(data, offsets, :all)
  end

  defp gaps(values, :all), do: values
  defp gaps([v | values], [1 | bits]), do: [v | gaps(values, bits)]
  defp gaps([_ | values], [0 | bits]), do: [nil | gaps(values, bits)]
  defp gaps([], []), do: []

  # How a dictionary's strings are read for `n` slots (macaw_data#361): every string made
  # once, a tuple by code, when the slots are as many as the strings; else each slot's
  # string read where it lies, at its code's two offsets, so a few slots of a large
  # dictionary cost the slots, not the dictionary.
  defp dictionary_reader(offsets, data, n) when n * 4 >= byte_size(offsets) - 4 do
    offsets = for <<o::signed-little-32 <- offsets>>, do: o
    data |> strings(offsets, List.duplicate(1, length(offsets) - 1)) |> List.to_tuple()
  end

  defp dictionary_reader(offsets, data, _n), do: %{offsets: offsets, data: data}

  defp named(%{offsets: offsets, data: data}, c) do
    <<a::signed-little-32, b::signed-little-32>> = binary_part(offsets, c * 4, 8)
    binary_part(data, a, b - a)
  end

  defp named(strings, c), do: elem(strings, c)

  defp decode(codes, :all, strings), do: for(<<c::little-32 <- codes>>, do: named(strings, c))

  defp decode(<<c::little-32, codes::binary>>, [1 | bits], strings),
    do: [named(strings, c) | decode(codes, bits, strings)]

  defp decode(<<_::32, codes::binary>>, [0 | bits], strings),
    do: [nil | decode(codes, bits, strings)]

  defp decode(<<>>, [], _strings), do: []

  # A dictionary with booleans beside it: a slot whose kind bit is set is the boolean its
  # value bit spells.
  defp decode(<<c::little-32, codes::binary>>, [1 | bits], [0 | kinds], [_ | values], strings),
    do: [named(strings, c) | decode(codes, bits, kinds, values, strings)]

  defp decode(<<_::32, codes::binary>>, [1 | bits], [1 | kinds], [v | values], strings),
    do: [v == 1 | decode(codes, bits, kinds, values, strings)]

  defp decode(<<_::32, codes::binary>>, [0 | bits], [_ | kinds], [_ | values], strings),
    do: [nil | decode(codes, bits, kinds, values, strings)]

  defp decode(<<>>, [], [], [], _strings), do: []

  defp integrals(floats, integral, :all), do: integrals(floats, integral)

  defp integrals([f | floats], [1 | integral], [1 | bits]),
    do: [trunc(f) | integrals(floats, integral, bits)]

  defp integrals([f | floats], [0 | integral], [1 | bits]),
    do: [f | integrals(floats, integral, bits)]

  defp integrals([_ | floats], [_ | integral], [0 | bits]),
    do: [nil | integrals(floats, integral, bits)]

  defp integrals([], [], []), do: []

  defp integrals([f | floats], [1 | integral]), do: [trunc(f) | integrals(floats, integral)]
  defp integrals([f | floats], [0 | integral]), do: [f | integrals(floats, integral)]
  defp integrals([], []), do: []

  # One union slot, read through its offset into its child.
  defp slot(1, o, _ints, floats) do
    <<v::float-little-64>> = binary_part(floats, o * 8, 8)
    v
  end

  defp slot(0, o, {ints, validity}, _floats) do
    if Bitmap.at(validity, o) == 1 do
      <<v::signed-little-64>> = binary_part(ints, o * 8, 8)
      v
    end
  end

  # A time column's values, walking its buffers together: the microseconds, the validity,
  # and the precision, one for the column or a byte each. Every value is in `zone`, `nil`
  # for naive times; a zoned column's are each in the zone its code names.
  defp times(us, :all, p, nil) when is_integer(p),
    do: for(<<v::signed-little-64 <- us>>, do: naive(v, p))

  defp times(us, :all, p, zone) when is_integer(p),
    do: for(<<v::signed-little-64 <- us>>, do: datetime(v, p, zone))

  defp times(<<v::signed-little-64, us::binary>>, :all, p, nil),
    do: [naive(v, precision_here(p)) | times(us, :all, rest_precision(p), nil)]

  defp times(<<v::signed-little-64, us::binary>>, :all, p, zone),
    do: [datetime(v, precision_here(p), zone) | times(us, :all, rest_precision(p), zone)]

  defp times(<<>>, :all, _p, _zone), do: []

  defp times(<<_::64, us::binary>>, [0 | bits], p, zone),
    do: [nil | times(us, bits, rest_precision(p), zone)]

  defp times(<<v::signed-little-64, us::binary>>, [1 | bits], p, nil),
    do: [naive(v, precision_here(p)) | times(us, bits, rest_precision(p), nil)]

  defp times(<<v::signed-little-64, us::binary>>, [1 | bits], p, zone),
    do: [datetime(v, precision_here(p), zone) | times(us, bits, rest_precision(p), zone)]

  defp times(<<>>, [], _p, _zone), do: []

  defp zoned(
         <<v::signed-little-64, us::binary>>,
         :all,
         p,
         zones,
         <<c::little-32, codes::binary>>
       ),
       do: [
         datetime(v, precision_here(p), elem(zones, c))
         | zoned(us, :all, rest_precision(p), zones, codes)
       ]

  defp zoned(<<>>, :all, _p, _zones, _codes), do: []

  defp zoned(<<_::64, us::binary>>, [0 | bits], p, zones, <<_::32, codes::binary>>),
    do: [nil | zoned(us, bits, rest_precision(p), zones, codes)]

  defp zoned(
         <<v::signed-little-64, us::binary>>,
         [1 | bits],
         p,
         zones,
         <<c::little-32, codes::binary>>
       ),
       do: [
         datetime(v, precision_here(p), elem(zones, c))
         | zoned(us, bits, rest_precision(p), zones, codes)
       ]

  defp zoned(<<>>, [], _p, _zones, _codes), do: []

  defp precision_here(p) when is_integer(p), do: p
  defp precision_here(<<p, _::binary>>), do: p

  defp rest_precision(p) when is_integer(p), do: p
  defp rest_precision(<<_, rest::binary>>), do: rest

  # Strings by their offsets into `data`; offsets are absolute, so a slice of them reads
  # the same data.
  defp strings(data, [a | offsets], :all), do: all_strings(data, a, offsets)

  defp strings(data, [a, b | offsets], [1 | bits]),
    do: [binary_part(data, a, b - a) | strings(data, [b | offsets], bits)]

  defp strings(data, [_ | offsets], [0 | bits]), do: [nil | strings(data, offsets, bits)]
  defp strings(_data, [_last], []), do: []

  defp all_strings(data, a, [b | offsets]),
    do: [binary_part(data, a, b - a) | all_strings(data, b, offsets)]

  defp all_strings(_data, _last, []), do: []

  @doc false
  # A column's validity bitmap, a bit set where a value is present; `nil` for a form
  # that keeps none (a union, whose missing value is its int64 child's, and a list).
  @spec validity(t()) :: binary() | nil
  def validity({form, _data, validity}) when form in [:int64, :float64, :date, :bool],
    do: validity

  def validity({form, _us, validity, _precision}) when form in [:utc, :naive], do: validity
  def validity({:zoned, _us, validity, _precision, _zones, _codes}), do: validity
  def validity({form, _offsets, _data, validity}) when form in [:text, :binary], do: validity
  def validity({:dictionary, _codes, validity, _dictionary, _booleans}), do: validity
  def validity({:integral, _data, validity, _integral}), do: validity
  def validity({:point, _xs, _ys, validity}), do: validity
  def validity({:terms, _codes, validity, _terms}), do: validity
  def validity(_column), do: nil

  # -- owning -----------------------------------------------------------------------------

  @doc false
  # The column holding buffers of its own (macaw_data#417): each binary in it that is a
  # proper slice of a larger one (`:binary.referenced_byte_size/1` past its size) copied
  # out of it with `:binary.copy/1`, so the column's bytes are freed with it, never kept
  # alive by, or keeping alive, another column's. A column holding no such binary is
  # answered as it is, nothing copied; the values read are the same either way.
  #
  # Only the forms' buffers are walked: the binaries of the tuple a form is and the
  # tuples inside it (a dictionary's strings, booleans, a union's children, a point's
  # coordinates, a zoned column's zones). The values a list column or a `:term` column's terms
  # hold are the terms given, which a cut never slices, so they are kept as they are,
  # and not walked.
  @spec owned(t()) :: t()
  def owned({:list, _values} = column), do: column

  def owned({:terms, codes, validity, terms}),
    do: {:terms, owned_buffer(codes), owned_buffer(validity), terms}

  def owned(column), do: if(sliced?(column), do: own(column), else: column)

  defp sliced?(b) when is_binary(b), do: :binary.referenced_byte_size(b) > byte_size(b)
  defp sliced?(t) when is_tuple(t), do: sliced_from?(t, tuple_size(t))
  defp sliced?(_other), do: false

  defp sliced_from?(_t, 0), do: false
  defp sliced_from?(t, i), do: sliced?(elem(t, i - 1)) or sliced_from?(t, i - 1)

  defp own(b) when is_binary(b), do: owned_buffer(b)
  defp own(t) when is_tuple(t), do: t |> Tuple.to_list() |> Enum.map(&own/1) |> List.to_tuple()
  defp own(other), do: other

  defp owned_buffer(b) when is_binary(b), do: if(sliced?(b), do: :binary.copy(b), else: b)
  defp owned_buffer(other), do: other

  # -- slicing ----------------------------------------------------------------------------

  @doc false
  # The `n` values from `first`, as a column of the same form. A buffer is sliced, not
  # copied; a bitmap is shifted to start at its first bit, as Arrow's offset would.
  @spec slice(t(), non_neg_integer(), non_neg_integer()) :: t()
  def slice({:list, values}, first, n), do: {:list, Enum.slice(values, first, n)}

  def slice({form, data, validity}, first, n) when form in [:int64, :float64],
    do: {form, binary_part(data, first * 8, n * 8), Bitmap.slice(validity, first, n)}

  def slice({:date, data, validity}, first, n),
    do: {:date, binary_part(data, first * 4, n * 4), Bitmap.slice(validity, first, n)}

  def slice({:bool, values, validity}, first, n),
    do: {:bool, Bitmap.slice(values, first, n), Bitmap.slice(validity, first, n)}

  def slice({:integral, data, validity, integral}, first, n) do
    {:integral, binary_part(data, first * 8, n * 8), Bitmap.slice(validity, first, n),
     Bitmap.slice(integral, first, n)}
  end

  def slice({:union, types, offsets, ints, floats}, first, n),
    do:
      {:union, binary_part(types, first, n), binary_part(offsets, first * 4, n * 4), ints, floats}

  def slice({form, us, validity, precision}, first, n) when form in [:utc, :naive] do
    {form, binary_part(us, first * 8, n * 8), Bitmap.slice(validity, first, n),
     slice_precision(precision, first, n)}
  end

  def slice({:zoned, us, validity, precision, zones, codes}, first, n) do
    {:zoned, binary_part(us, first * 8, n * 8), Bitmap.slice(validity, first, n),
     slice_precision(precision, first, n), zones, binary_part(codes, first * 4, n * 4)}
  end

  def slice({form, offsets, data, validity}, first, n) when form in [:text, :binary] do
    {form, binary_part(offsets, first * 4, (n + 1) * 4), data, Bitmap.slice(validity, first, n)}
  end

  def slice({:dictionary, codes, validity, dictionary, booleans}, first, n) do
    {:dictionary, binary_part(codes, first * 4, n * 4), Bitmap.slice(validity, first, n),
     dictionary, slice_booleans(booleans, first, n)}
  end

  def slice({:point, _xs, _ys, _validity} = column, first, n), do: Point.slice(column, first, n)

  def slice({:terms, _codes, _validity, _terms} = column, first, n),
    do: Terms.slice(column, first, n)

  @doc false
  # A text or binary column's `n` values from `first` as the column packing them alone
  # gives (macaw_data#381): its offsets from 0, its data only theirs, so unlike `slice/3`
  # the cut holds nothing of the values around it. Read in one pass over its offsets.
  @spec cut(t(), non_neg_integer(), non_neg_integer()) :: t()
  def cut({form, offsets, data, validity}, first, n) when form in [:text, :binary] do
    <<from::signed-little-32>> = binary_part(offsets, first * 4, 4)
    <<to::signed-little-32>> = binary_part(offsets, (first + n) * 4, 4)

    rebased =
      for <<o::signed-little-32 <- binary_part(offsets, first * 4, (n + 1) * 4)>>,
        into: <<>>,
        do: <<o - from::little-32>>

    {form, rebased, binary_part(data, from, to - from), Bitmap.slice(validity, first, n)}
  end

  @doc false
  # A text or binary column's values at the slots of `runs`, `{first, count}` each,
  # ascending and apart, as `gather/2` of those slots gives them (macaw_data#382): each
  # run's offsets moved in one pass, its data one part, its validity sliced, so a run
  # costs its offsets, never a list of its slots.
  @spec gather_runs(t(), [{non_neg_integer(), pos_integer()}]) :: t()
  def gather_runs({form, offsets, data, validity}, runs) when form in [:text, :binary] do
    {parts, ends, bits, _at} =
      Enum.reduce(runs, {[], [], [], 0}, fn {first, n}, {parts, ends, bits, at} ->
        <<from::signed-little-32>> = binary_part(offsets, first * 4, 4)
        <<to::signed-little-32>> = binary_part(offsets, (first + n) * 4, 4)

        # A run that lands where it lies, as the first run from slot 0 does, keeps its
        # offsets as they are.
        moved =
          if at == from,
            do: binary_part(offsets, first * 4 + 4, n * 4),
            else:
              for(<<o::signed-little-32 <- binary_part(offsets, first * 4 + 4, n * 4)>>,
                into: <<>>,
                do: <<at + o - from::little-32>>
              )

        {[binary_part(data, from, to - from) | parts], [moved | ends],
         [{Bitmap.slice(validity, first, n), n} | bits], at + to - from}
      end)

    {form, IO.iodata_to_binary([<<0::32>> | Enum.reverse(ends)]),
     IO.iodata_to_binary(Enum.reverse(parts)), Bitmap.concat(Enum.reverse(bits))}
  end

  # -- concatenating ----------------------------------------------------------------------

  @doc false
  # Columns of `n` values each, `[{column, n}]`, as one column of their values in order,
  # nothing decoded (macaw_data#128, #138): fixed-width buffers, text and binary data and
  # dictionary codes joined (`Macaw.Data.Table.Column.Concat`); `:general` for any other
  # form, or pieces of different forms, which a caller reads value by value.
  @spec concat([{t(), non_neg_integer()}]) :: {:ok, t()} | :general
  defdelegate concat(pieces), to: Macaw.Data.Table.Column.Concat

  # -- gathering --------------------------------------------------------------------------

  @doc false
  # Rows picked across views, `{view, row}` in output order, from `sources`, a tuple of
  # each view's storage as read, whole, and its first slot and count, as one column of
  # their form, nothing decoded (`Macaw.Data.Table.Column.Gather`); `:general` for views
  # of different forms or the list form, which a caller reads value by value.
  @spec gather_across(tuple(), [{non_neg_integer(), non_neg_integer()}]) ::
          {:ok, t()} | :general
  defdelegate gather_across(sources, picks), to: Macaw.Data.Table.Column.Gather, as: :across

  @doc false
  # The values at `indexes` (ascending or not, repeats allowed), each with `base` added, as
  # a column of the same form: each buffer's slots copied by runs of consecutive indexes,
  # each bitmap's bits read and packed again. A dictionary, a union's children and a zoned
  # column's zones are kept as they are, so codes and offsets still point into them (spec/04
  # §1.4). The indexes are packed, one binary of little-endian u32 read in place by the
  # kernels and the Elixir path with no list cell an index (macaw_data#484), or a list as a
  # step computed in Elixir holds them, read as it is (`Indexes`).
  @spec gather(t(), Indexes.t(), non_neg_integer()) :: t()
  def gather(column, indexes, base \\ 0)

  def gather({:list, values}, indexes, base) do
    tuple = List.to_tuple(values)
    {:list, for(i <- Indexes.to_list(indexes, base), do: elem(tuple, i))}
  end

  def gather({form, data, validity}, indexes, base) when form in [:int64, :float64],
    do:
      {form, take(data, 8, indexes, base),
       Bitmap.take(validity, indexes, div(byte_size(data), 8), base)}

  def gather({:date, data, validity}, indexes, base),
    do:
      {:date, take(data, 4, indexes, base),
       Bitmap.take(validity, indexes, div(byte_size(data), 4), base)}

  def gather({:bool, values, validity}, indexes, base),
    do:
      {:bool, Bitmap.take(values, indexes, nil, base), Bitmap.take(validity, indexes, nil, base)}

  def gather({:integral, data, validity, integral}, indexes, base),
    do:
      {:integral, take(data, 8, indexes, base),
       Bitmap.take(validity, indexes, div(byte_size(data), 8), base),
       Bitmap.take(integral, indexes, nil, base)}

  def gather({:union, types, offsets, ints, floats}, indexes, base),
    do: {:union, take(types, 1, indexes, base), take(offsets, 4, indexes, base), ints, floats}

  def gather({form, us, validity, precision}, indexes, base) when form in [:utc, :naive],
    do:
      {form, take(us, 8, indexes, base),
       Bitmap.take(validity, indexes, div(byte_size(us), 8), base),
       take_precision(precision, indexes, base)}

  def gather({:zoned, us, validity, precision, zones, codes}, indexes, base) do
    {:zoned, take(us, 8, indexes, base),
     Bitmap.take(validity, indexes, div(byte_size(us), 8), base),
     take_precision(precision, indexes, base), zones, take(codes, 4, indexes, base)}
  end

  def gather({form, offsets, data, validity}, indexes, base) when form in [:text, :binary] do
    {parts, ends, _at} =
      Enum.reduce(Indexes.runs(indexes, base), {[], [], 0}, fn
        # One slot, as most are in a reorder: its two offsets read in one match.
        {first, 1}, {parts, ends, at} ->
          skip = first * 4

          <<_::binary-size(^skip), from::signed-little-32, to::signed-little-32, _::binary>> =
            offsets

          at = at + to - from
          {[binary_part(data, from, to - from) | parts], [<<at::little-32>> | ends], at}

        {first, n}, {parts, ends, at} ->
          <<from::signed-little-32>> = binary_part(offsets, first * 4, 4)

          bounds =
            for <<o::signed-little-32 <- binary_part(offsets, first * 4 + 4, n * 4)>>, do: o

          shifted = for o <- bounds, do: <<at + o - from::little-32>>
          last = List.last(bounds)
          {[binary_part(data, from, last - from) | parts], [shifted | ends], at + last - from}
      end)

    {form, IO.iodata_to_binary([<<0::32>> | Enum.reverse(ends)]),
     IO.iodata_to_binary(Enum.reverse(parts)),
     Bitmap.take(validity, indexes, div(byte_size(offsets), 4) - 1, base)}
  end

  def gather({:dictionary, codes, validity, dictionary, booleans}, indexes, base) do
    booleans =
      case booleans do
        nil ->
          nil

        {kinds, values} ->
          {Bitmap.take(kinds, indexes, nil, base), Bitmap.take(values, indexes, nil, base)}
      end

    {:dictionary, take(codes, 4, indexes, base),
     Bitmap.take(validity, indexes, div(byte_size(codes), 4), base), dictionary, booleans}
  end

  def gather({:point, _xs, _ys, _validity} = column, indexes, base),
    do: Point.gather(column, indexes, base)

  def gather({:terms, codes, validity, terms}, indexes, base),
    do:
      {:terms, take(codes, 4, indexes, base),
       Bitmap.take(validity, indexes, div(byte_size(codes), 4), base), terms}

  # The `width`-byte slots at `indexes`, `base` added to each: by the native kernel where the
  # kernels are loaded (spec/04 §4.1.1), on a dirty scheduler past `Native.sync_rows/0`
  # slots; else copied a run of consecutive slots at a time.
  defp take(data, width, indexes, base) when indexes != <<>> and indexes != [] do
    if Native.active?() do
      args = [data, width, indexes, base]

      case Native.kernel(:take, args, Native.scheduler(Indexes.count(indexes))) do
        :fallback -> take_elixir(data, width, indexes, base)
        slots -> slots
      end
    else
      take_elixir(data, width, indexes, base)
    end
  end

  defp take(_data, _width, _indexes, _base), do: <<>>

  # One pass over the indexes, read in place, each run of consecutive slots appended to the
  # output as one part when the run ends, so a reorder costs one step a slot and a run one
  # part (macaw_data#140); appending to a binary the process owns grows it in place.
  defp take_elixir(_data, _width, <<>>, _base), do: <<>>

  defp take_elixir(data, width, [i | rest], 0),
    do: take_list_runs(data, width, rest, i, 1, <<>>)

  defp take_elixir(data, width, <<i::little-32, rest::binary>>, base),
    do: take_runs(data, width, rest, i + base, 1, base, <<>>)

  defp take_runs(data, width, <<j::little-32, rest::binary>>, first, n, base, acc)
       when j + base == first + n,
       do: take_runs(data, width, rest, first, n + 1, base, acc)

  defp take_runs(data, width, <<j::little-32, rest::binary>>, first, n, base, acc),
    do:
      take_runs(
        data,
        width,
        rest,
        j + base,
        1,
        base,
        <<acc::binary, binary_part(data, first * width, n * width)::binary>>
      )

  defp take_runs(data, width, <<>>, first, n, _base, acc),
    do: <<acc::binary, binary_part(data, first * width, n * width)::binary>>

  defp take_list_runs(data, width, [j | rest], first, n, acc) when j == first + n,
    do: take_list_runs(data, width, rest, first, n + 1, acc)

  defp take_list_runs(data, width, [j | rest], first, n, acc),
    do:
      take_list_runs(
        data,
        width,
        rest,
        j,
        1,
        <<acc::binary, binary_part(data, first * width, n * width)::binary>>
      )

  defp take_list_runs(data, width, [], first, n, acc),
    do: <<acc::binary, binary_part(data, first * width, n * width)::binary>>

  defp take_precision(p, _indexes, _base) when is_integer(p), do: p
  defp take_precision(precisions, indexes, base), do: take(precisions, 1, indexes, base)

  defp slice_booleans(nil, _first, _n), do: nil

  defp slice_booleans({kinds, values}, first, n),
    do: {Bitmap.slice(kinds, first, n), Bitmap.slice(values, first, n)}

  defp slice_precision(p, _first, _n) when is_integer(p), do: p
  defp slice_precision(precisions, first, n), do: binary_part(precisions, first, n)
end
