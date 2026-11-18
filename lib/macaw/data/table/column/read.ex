defmodule Macaw.Data.Table.Column.Read do
  @moduledoc false
  # A packed column read where it lies (spec/01 §1.1.6, macaw_data#317): a run of its
  # slots folded value by value, its buffers cut to a window that shares their bytes, its
  # present values counted and its extent found, each by matching the buffers, never by
  # decoding the column into a list. `Macaw.Data.Table.packed/2`, `window/4`,
  # `fold_column/4`, `extent/2` and `count_valid/2` read a table through it.
  #
  # Every reader takes a run as `offset` and `count`: the slots `offset` to `offset +
  # count - 1` of every buffer of the column, as Arrow's array offset and length are read.
  # A fold reads each value as `Macaw.Data.Table.Column.values/2` reads it, so the two
  # always agree; the values buffer is matched slot by slot with one match context, a
  # validity bit read by its byte, and nothing is kept but the accumulator.

  import Bitwise

  alias Macaw.Data.Source.Order
  alias Macaw.Data.Table.{Bitmap, Column}

  @utc {"Etc/UTC", "UTC", 0, 0}
  @day_us 86_400_000_000

  # -- folding ----------------------------------------------------------------------------

  @doc false
  # `fun.(value, acc)` over the `count` values from slot `offset`, in order, `nil` where a
  # value is missing.
  @spec fold(Column.t(), non_neg_integer(), non_neg_integer(), acc, (term(), acc -> acc)) ::
          acc
        when acc: term()
  def fold(_column, _offset, 0, acc, _fun), do: acc

  def fold({:list, values}, offset, count, acc, fun),
    do: list(Enum.drop(values, offset), count, acc, fun)

  def fold({:int64, data, validity}, offset, count, acc, fun) do
    data = binary_part(data, offset * 8, count * 8)

    if Bitmap.count(validity, offset, count) == count,
      do: int64(data, acc, fun),
      else: int64(data, validity, offset, acc, fun)
  end

  def fold({:float64, data, validity}, offset, count, acc, fun) do
    data = binary_part(data, offset * 8, count * 8)

    if Bitmap.count(validity, offset, count) == count,
      do: float64(data, acc, fun),
      else: float64(data, validity, offset, acc, fun)
  end

  def fold({:integral, data, validity, integral}, offset, count, acc, fun),
    do: integral(binary_part(data, offset * 8, count * 8), validity, integral, offset, acc, fun)

  def fold({:union, types, offsets, ints, floats}, offset, count, acc, fun) do
    union(
      binary_part(types, offset, count),
      binary_part(offsets, offset * 4, count * 4),
      ints,
      floats,
      acc,
      fun
    )
  end

  def fold({form, us, validity, p}, offset, count, acc, fun) when form in [:utc, :naive] do
    zone = if form == :utc, do: @utc
    times(binary_part(us, offset * 8, count * 8), validity, p, zone, offset, acc, fun)
  end

  def fold({:zoned, us, validity, p, zones, codes}, offset, count, acc, fun) do
    us = binary_part(us, offset * 8, count * 8)
    codes = binary_part(codes, offset * 4, count * 4)
    zoned(us, codes, validity, p, zones, offset, acc, fun)
  end

  def fold({:date, days, validity}, offset, count, acc, fun),
    do: dates(binary_part(days, offset * 4, count * 4), validity, offset, acc, fun)

  def fold({form, offsets, data, validity}, offset, count, acc, fun)
      when form in [:text, :binary] do
    <<a::signed-little-32, rest::binary>> = binary_part(offsets, offset * 4, (count + 1) * 4)
    strings(rest, a, data, validity, offset, acc, fun)
  end

  def fold({:dictionary, codes, validity, dictionary, booleans}, offset, count, acc, fun) do
    strings = dictionary |> Column.dictionary_strings() |> List.to_tuple()
    codes = binary_part(codes, offset * 4, count * 4)

    case booleans do
      nil -> coded(codes, validity, strings, offset, acc, fun)
      {kinds, values} -> categories(codes, validity, kinds, values, strings, offset, acc, fun)
    end
  end

  def fold({:bool, values, validity}, offset, count, acc, fun),
    do: booleans(values, validity, offset, offset + count, acc, fun)

  def fold({:terms, codes, validity, terms}, offset, count, acc, fun),
    do: coded(binary_part(codes, offset * 4, count * 4), validity, terms, offset, acc, fun)

  def fold({:point, xs, ys, validity}, offset, count, acc, fun),
    do: points(xs, ys, validity, offset, offset + count, acc, fun)

  defp list(_values, 0, acc, _fun), do: acc
  defp list([v | rest], k, acc, fun), do: list(rest, k - 1, fun.(v, acc), fun)

  defp int64(<<v::signed-little-64, rest::binary>>, acc, fun), do: int64(rest, fun.(v, acc), fun)
  defp int64(<<>>, acc, _fun), do: acc

  defp int64(<<v::signed-little-64, rest::binary>>, validity, i, acc, fun) do
    acc = fun.(if(bit(validity, i) == 1, do: v), acc)
    int64(rest, validity, i + 1, acc, fun)
  end

  defp int64(<<>>, _validity, _i, acc, _fun), do: acc

  defp float64(<<v::float-little-64, rest::binary>>, acc, fun),
    do: float64(rest, fun.(v, acc), fun)

  defp float64(<<>>, acc, _fun), do: acc

  defp float64(<<v::float-little-64, rest::binary>>, validity, i, acc, fun) do
    acc = fun.(if(bit(validity, i) == 1, do: v), acc)
    float64(rest, validity, i + 1, acc, fun)
  end

  defp float64(<<>>, _validity, _i, acc, _fun), do: acc

  defp integral(<<v::float-little-64, rest::binary>>, validity, integral, i, acc, fun) do
    value =
      cond do
        bit(validity, i) == 0 -> nil
        bit(integral, i) == 1 -> trunc(v)
        true -> v
      end

    integral(rest, validity, integral, i + 1, fun.(value, acc), fun)
  end

  defp integral(<<>>, _validity, _integral, _i, acc, _fun), do: acc

  defp union(
         <<type, types::binary>>,
         <<o::signed-little-32, offsets::binary>>,
         ints,
         fl,
         acc,
         fun
       ),
       do: union(types, offsets, ints, fl, fun.(union_slot(type, o, ints, fl), acc), fun)

  defp union(<<>>, <<>>, _ints, _floats, acc, _fun), do: acc

  defp union_slot(1, o, _ints, floats) do
    <<_::binary-size(^o * 8), v::float-little-64, _::binary>> = floats
    v
  end

  defp union_slot(0, o, {ints, validity}, _floats) do
    if bit(validity, o) == 1 do
      <<_::binary-size(^o * 8), v::signed-little-64, _::binary>> = ints
      v
    end
  end

  defp times(<<v::signed-little-64, rest::binary>>, validity, p, zone, i, acc, fun) do
    value = if bit(validity, i) == 1, do: time(v, precision(p, i), zone)
    times(rest, validity, p, zone, i + 1, fun.(value, acc), fun)
  end

  defp times(<<>>, _validity, _p, _zone, _i, acc, _fun), do: acc

  defp time(us, p, nil), do: Column.naive(us, p)
  defp time(us, p, zone), do: Column.datetime(us, p, zone)

  defp zoned(
         <<v::signed-little-64, us::binary>>,
         <<c::little-32, codes::binary>>,
         validity,
         p,
         zones,
         i,
         acc,
         fun
       ) do
    value = if bit(validity, i) == 1, do: Column.datetime(v, precision(p, i), elem(zones, c))
    zoned(us, codes, validity, p, zones, i + 1, fun.(value, acc), fun)
  end

  defp zoned(<<>>, <<>>, _validity, _p, _zones, _i, acc, _fun), do: acc

  defp precision(p, _i) when is_integer(p), do: p
  defp precision(p, i), do: :binary.at(p, i)

  defp dates(<<d::signed-little-32, rest::binary>>, validity, i, acc, fun) do
    value = if bit(validity, i) == 1, do: Column.date(d)
    dates(rest, validity, i + 1, fun.(value, acc), fun)
  end

  defp dates(<<>>, _validity, _i, acc, _fun), do: acc

  defp strings(<<b::signed-little-32, rest::binary>>, a, data, validity, i, acc, fun) do
    value = if bit(validity, i) == 1, do: binary_part(data, a, b - a)
    strings(rest, b, data, validity, i + 1, fun.(value, acc), fun)
  end

  defp strings(<<>>, _a, _data, _validity, _i, acc, _fun), do: acc

  # Codes into a tuple: a dictionary's strings, or a terms column's terms.
  defp coded(<<c::little-32, rest::binary>>, validity, entries, i, acc, fun) do
    value = if bit(validity, i) == 1, do: elem(entries, c)
    coded(rest, validity, entries, i + 1, fun.(value, acc), fun)
  end

  defp coded(<<>>, _validity, _entries, _i, acc, _fun), do: acc

  # A dictionary with booleans beside it: a slot whose kind bit is set is the boolean its
  # value bit spells.
  defp categories(<<c::little-32, rest::binary>>, validity, kinds, values, strings, i, acc, fun) do
    value =
      cond do
        bit(validity, i) == 0 -> nil
        bit(kinds, i) == 1 -> bit(values, i) == 1
        true -> elem(strings, c)
      end

    categories(rest, validity, kinds, values, strings, i + 1, fun.(value, acc), fun)
  end

  defp categories(<<>>, _validity, _kinds, _values, _strings, _i, acc, _fun), do: acc

  defp booleans(_values, _validity, last, last, acc, _fun), do: acc

  defp booleans(values, validity, i, last, acc, fun) do
    value = if bit(validity, i) == 1, do: bit(values, i) == 1
    booleans(values, validity, i + 1, last, fun.(value, acc), fun)
  end

  defp points(_xs, _ys, _validity, last, last, acc, _fun), do: acc

  defp points(xs, ys, validity, i, last, acc, fun) do
    value = if bit(validity, i) == 1, do: {number(xs, i), number(ys, i)}
    points(xs, ys, validity, i + 1, last, fun.(value, acc), fun)
  end

  # A point's coordinate at slot `i` of its number column, which holds one wherever the
  # point is present.
  defp number({:int64, data, _validity}, i) do
    <<_::binary-size(^i * 8), v::signed-little-64, _::binary>> = data
    v
  end

  defp number({:float64, data, _validity}, i) do
    <<_::binary-size(^i * 8), v::float-little-64, _::binary>> = data
    v
  end

  defp number({:integral, data, _validity, integral}, i) do
    <<_::binary-size(^i * 8), v::float-little-64, _::binary>> = data
    if bit(integral, i) == 1, do: trunc(v), else: v
  end

  defp number({:union, types, offsets, ints, floats}, i) do
    <<_::binary-size(^i * 4), o::signed-little-32, _::binary>> = offsets
    union_slot(:binary.at(types, i), o, ints, floats)
  end

  # Bit `i` of a bitmap, least-significant first.
  defp bit(bitmap, i), do: :binary.at(bitmap, i >>> 3) >>> (i &&& 7) &&& 1

  # -- sums and ends (spec/04 §1.4, macaw_data#319) ---------------------------------------

  @doc false
  # The integer sum of the present values of an int64 column's `count` slots from
  # `offset`: one loop over its buffer carrying the sum as an argument, so a slot costs no
  # term while the sum is a small integer. `:other` for a column of another form.
  @spec int64_sum(Column.t(), non_neg_integer(), non_neg_integer()) :: integer() | :other
  def int64_sum({:int64, data, validity}, offset, count) do
    data = binary_part(data, offset * 8, count * 8)

    if Bitmap.count(validity, offset, count) == count,
      do: int64_sum(data, 0),
      else: int64_sum(data, validity, offset, 0)
  end

  def int64_sum(_column, _offset, _count), do: :other

  defp int64_sum(<<v::signed-little-64, rest::binary>>, sum), do: int64_sum(rest, sum + v)
  defp int64_sum(<<>>, sum), do: sum

  defp int64_sum(<<v::signed-little-64, rest::binary>>, validity, i, sum) do
    sum = if bit(validity, i) == 1, do: sum + v, else: sum
    int64_sum(rest, validity, i + 1, sum)
  end

  defp int64_sum(<<>>, _validity, _i, sum), do: sum

  @doc false
  # The first present value of the `count` slots from `offset`, `{:ok, value}`, or `:none`:
  # the validity bits scanned and the one value decoded, a form that keeps none folded.
  @spec first_present(Column.t(), non_neg_integer(), non_neg_integer()) :: {:ok, term()} | :none
  def first_present(column, offset, count) do
    case Column.validity(column) do
      nil ->
        fold(column, offset, count, :none, fn
          nil, held -> held
          v, :none -> {:ok, v}
          _v, held -> held
        end)

      validity ->
        case set_bit(validity, offset, offset + count, 1) do
          nil -> :none
          i -> {:ok, one(column, i)}
        end
    end
  end

  @doc false
  # The last present value of the `count` slots from `offset`, as `first_present/3`.
  @spec last_present(Column.t(), non_neg_integer(), non_neg_integer()) :: {:ok, term()} | :none
  def last_present(column, offset, count) do
    case Column.validity(column) do
      nil ->
        fold(column, offset, count, :none, fn
          nil, held -> held
          v, _held -> {:ok, v}
        end)

      validity ->
        case set_bit(validity, offset + count - 1, offset - 1, -1) do
          nil -> :none
          i -> {:ok, one(column, i)}
        end
    end
  end

  # The first slot from `i` toward `stop` (excluded), a step of `by`, whose bit is set.
  defp set_bit(_bitmap, stop, stop, _by), do: nil

  defp set_bit(bitmap, i, stop, by),
    do: if(bit(bitmap, i) == 1, do: i, else: set_bit(bitmap, i + by, stop, by))

  defp one(column, i), do: fold(column, i, 1, nil, fn v, _acc -> v end)

  # -- windows ----------------------------------------------------------------------------

  @doc false
  # The column cut to the `n` slots from `start`, a multiple of 8: every buffer a
  # sub-binary of its own, sharing its bytes, and every bitmap cut at the byte bit `start`
  # begins, so no bit moves. A text column's data, a dictionary, a union's children, a
  # zoned column's zones and a terms column's terms are kept whole, since offsets and
  # codes point into them; a list is the list from `start`.
  @spec window(Column.t(), non_neg_integer(), non_neg_integer()) :: Column.t()
  def window({:list, values}, start, n), do: {:list, Enum.slice(values, start, n)}

  def window({form, data, validity}, start, n) when form in [:int64, :float64],
    do: {form, cut(data, start, n, 8), bits(validity, start, n)}

  def window({:date, days, validity}, start, n),
    do: {:date, cut(days, start, n, 4), bits(validity, start, n)}

  def window({:bool, values, validity}, start, n),
    do: {:bool, bits(values, start, n), bits(validity, start, n)}

  def window({:integral, data, validity, integral}, start, n),
    do: {:integral, cut(data, start, n, 8), bits(validity, start, n), bits(integral, start, n)}

  def window({:union, types, offsets, ints, floats}, start, n),
    do: {:union, cut(types, start, n, 1), cut(offsets, start, n, 4), ints, floats}

  def window({form, us, validity, p}, start, n) when form in [:utc, :naive],
    do: {form, cut(us, start, n, 8), bits(validity, start, n), precisions(p, start, n)}

  def window({:zoned, us, validity, p, zones, codes}, start, n) do
    {:zoned, cut(us, start, n, 8), bits(validity, start, n), precisions(p, start, n), zones,
     cut(codes, start, n, 4)}
  end

  def window({form, offsets, data, validity}, start, n) when form in [:text, :binary],
    do: {form, cut(offsets, start, n + 1, 4), data, bits(validity, start, n)}

  def window({:dictionary, codes, validity, dictionary, booleans}, start, n) do
    booleans =
      case booleans do
        nil -> nil
        {kinds, values} -> {bits(kinds, start, n), bits(values, start, n)}
      end

    {:dictionary, cut(codes, start, n, 4), bits(validity, start, n), dictionary, booleans}
  end

  def window({:terms, codes, validity, terms}, start, n),
    do: {:terms, cut(codes, start, n, 4), bits(validity, start, n), terms}

  def window({:point, xs, ys, validity}, start, n),
    do: {:point, window(xs, start, n), window(ys, start, n), bits(validity, start, n)}

  defp cut(buffer, start, n, width), do: binary_part(buffer, start * width, n * width)

  defp bits(bitmap, start, n), do: binary_part(bitmap, start >>> 3, (n + 7) >>> 3)

  defp precisions(p, _start, _n) when is_integer(p), do: p
  defp precisions(p, start, n), do: binary_part(p, start, n)

  # -- counting ---------------------------------------------------------------------------

  @doc false
  # How many of the `count` values from slot `offset` are present: the validity bits
  # counted a byte at a time, or for a form that keeps none, its values read.
  @spec count_valid(Column.t(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def count_valid(column, offset, count) do
    case Column.validity(column) do
      nil -> fold(column, offset, count, 0, &if(&1 == nil, do: &2, else: &2 + 1))
      validity -> Bitmap.count(validity, offset, count)
    end
  end

  # -- extents ----------------------------------------------------------------------------

  @doc false
  # The least and the greatest of the present values from slot `offset`, as
  # `{least, greatest}`, each the first of its equals, by number for a `:number` column,
  # by instant (`Order.instant/1`) for a `:time` column, and by each coordinate for a
  # `:point` column, `{{least x, least y}, {greatest x, greatest y}}`; `nil` with none.
  # A number or a time is kept with its key, `{key, value}`, so runs combine
  # (`combine/3`); a point box is its corners.
  @spec extent(atom(), Column.t(), non_neg_integer(), non_neg_integer()) ::
          {{term(), term()}, {term(), term()}} | nil
  def extent(:time, {form, us, validity, p}, offset, count) when form in [:utc, :naive] do
    zone = if form == :utc, do: @utc

    case extremes(:int64, binary_part(us, offset * 8, count * 8), validity, offset) do
      nil ->
        nil

      {lo, lo_i, hi, hi_i} ->
        {{lo, time(lo, precision(p, lo_i), zone)}, {hi, time(hi, precision(p, hi_i), zone)}}
    end
  end

  def extent(:time, {:zoned, us, validity, p, zones, codes}, offset, count) do
    case extremes(:int64, binary_part(us, offset * 8, count * 8), validity, offset) do
      nil ->
        nil

      {lo, lo_i, hi, hi_i} ->
        at = fn us, i ->
          <<_::binary-size(^i * 4), c::little-32, _::binary>> = codes
          Column.datetime(us, precision(p, i), elem(zones, c))
        end

        {{lo, at.(lo, lo_i)}, {hi, at.(hi, hi_i)}}
    end
  end

  def extent(:time, {:date, days, validity}, offset, count) do
    case extremes(:int32, binary_part(days, offset * 4, count * 4), validity, offset) do
      nil -> nil
      {lo, _, hi, _} -> {{lo * @day_us, Column.date(lo)}, {hi * @day_us, Column.date(hi)}}
    end
  end

  def extent(:time, column, offset, count),
    do: fold(column, offset, count, nil, &least_greatest(&1, Order.instant(&1), &2))

  def extent(:number, {:int64, data, validity}, offset, count) do
    case extremes(:int64, binary_part(data, offset * 8, count * 8), validity, offset) do
      nil -> nil
      {lo, _, hi, _} -> {{lo, lo}, {hi, hi}}
    end
  end

  def extent(:number, {:float64, data, validity}, offset, count) do
    case extremes(:float64, binary_part(data, offset * 8, count * 8), validity, offset) do
      nil -> nil
      {lo, _, hi, _} -> {{lo, lo}, {hi, hi}}
    end
  end

  def extent(:number, column, offset, count),
    do: fold(column, offset, count, nil, &least_greatest(&1, &1, &2))

  def extent(:point, column, offset, count) do
    fold(column, offset, count, nil, fn
      nil, acc -> acc
      {x, y}, nil -> {{x, y}, {x, y}}
      point, box -> box(point, point, box)
    end)
  end

  defp least_greatest(nil, _key, acc), do: acc
  defp least_greatest(v, key, nil), do: {{key, v}, {key, v}}

  defp least_greatest(v, key, {{lo, _} = least, {hi, _} = greatest}) do
    cond do
      key < lo -> {{key, v}, greatest}
      key > hi -> {least, {key, v}}
      true -> {least, greatest}
    end
  end

  # A box widened to hold the box of corners `least` and `greatest`, each coordinate the
  # first of its equals.
  defp box(least, greatest, nil), do: {least, greatest}

  defp box({x, y}, {x2, y2}, {{lx, ly}, {gx, gy}}),
    do: {{least(x, lx), least(y, ly)}, {greatest(x2, gx), greatest(y2, gy)}}

  defp least(v, held), do: if(v < held, do: v, else: held)
  defp greatest(v, held), do: if(v > held, do: v, else: held)

  @doc false
  # Two runs' extents of a column of `type` as one, the earlier run's value kept among
  # equals.
  @spec combine(atom(), tuple() | nil, tuple() | nil) :: tuple() | nil
  def combine(_type, nil, extent), do: extent
  def combine(_type, extent, nil), do: extent
  def combine(:point, box, {least, greatest}), do: box(least, greatest, box)

  def combine(_type, {{lo, _} = least, {hi, _} = greatest}, {{lo2, _} = l2, {hi2, _} = g2}),
    do: {if(lo2 < lo, do: l2, else: least), if(hi2 > hi, do: g2, else: greatest)}

  # The least and greatest present slots of a buffer of `kind` and where each lies first:
  # `{lo, lo_i, hi, hi_i}`, or `nil` with none. Each loop matches its buffer by itself,
  # carrying the extremes as arguments, so a slot costs no term but a float's own, and
  # that only where it is a new extreme. A run with every slot present, its validity bits
  # counted a byte at a time, is read with no bit tested, a slot one call (macaw_data#343).
  defp extremes(kind, data, validity, i) do
    width = if kind == :int32, do: 4, else: 8
    count = div(byte_size(data), width)

    if count > 0 and Bitmap.count(validity, i, count) == count,
      do: present(kind, data, i),
      else: gapped(kind, data, validity, i)
  end

  defp gapped(:int64, data, validity, i), do: int64s(data, validity, i, nil, 0, nil, 0)
  defp gapped(:int32, data, validity, i), do: int32s(data, validity, i, nil, 0, nil, 0)
  defp gapped(:float64, data, validity, i), do: float64s(data, validity, i, nil, 0, nil, 0)

  defp present(:int64, <<v::signed-little-64, rest::binary>>, i),
    do: present_int64s(rest, i + 1, v, i, v, i)

  defp present(:int32, <<v::signed-little-32, rest::binary>>, i),
    do: present_int32s(rest, i + 1, v, i, v, i)

  defp present(:float64, <<v::float-little-64, rest::binary>>, i),
    do: present_float64s(rest, i + 1, v, i, v, i)

  defp present_int64s(<<v::signed-little-64, rest::binary>>, i, lo, li, hi, hi_i) do
    cond do
      v < lo -> present_int64s(rest, i + 1, v, i, hi, hi_i)
      v > hi -> present_int64s(rest, i + 1, lo, li, v, i)
      true -> present_int64s(rest, i + 1, lo, li, hi, hi_i)
    end
  end

  defp present_int64s(<<>>, _i, lo, li, hi, hi_i), do: {lo, li, hi, hi_i}

  defp present_int32s(<<v::signed-little-32, rest::binary>>, i, lo, li, hi, hi_i) do
    cond do
      v < lo -> present_int32s(rest, i + 1, v, i, hi, hi_i)
      v > hi -> present_int32s(rest, i + 1, lo, li, v, i)
      true -> present_int32s(rest, i + 1, lo, li, hi, hi_i)
    end
  end

  defp present_int32s(<<>>, _i, lo, li, hi, hi_i), do: {lo, li, hi, hi_i}

  defp present_float64s(<<v::float-little-64, rest::binary>>, i, lo, li, hi, hi_i) do
    cond do
      v < lo -> present_float64s(rest, i + 1, v, i, hi, hi_i)
      v > hi -> present_float64s(rest, i + 1, lo, li, v, i)
      true -> present_float64s(rest, i + 1, lo, li, hi, hi_i)
    end
  end

  defp present_float64s(<<>>, _i, lo, li, hi, hi_i), do: {lo, li, hi, hi_i}

  defp int64s(<<v::signed-little-64, rest::binary>>, validity, i, lo, li, hi, hi_i) do
    cond do
      bit(validity, i) == 0 -> int64s(rest, validity, i + 1, lo, li, hi, hi_i)
      lo == nil -> int64s(rest, validity, i + 1, v, i, v, i)
      v < lo -> int64s(rest, validity, i + 1, v, i, hi, hi_i)
      v > hi -> int64s(rest, validity, i + 1, lo, li, v, i)
      true -> int64s(rest, validity, i + 1, lo, li, hi, hi_i)
    end
  end

  defp int64s(<<>>, _validity, _i, nil, _li, _hi, _hi_i), do: nil
  defp int64s(<<>>, _validity, _i, lo, li, hi, hi_i), do: {lo, li, hi, hi_i}

  defp int32s(<<v::signed-little-32, rest::binary>>, validity, i, lo, li, hi, hi_i) do
    cond do
      bit(validity, i) == 0 -> int32s(rest, validity, i + 1, lo, li, hi, hi_i)
      lo == nil -> int32s(rest, validity, i + 1, v, i, v, i)
      v < lo -> int32s(rest, validity, i + 1, v, i, hi, hi_i)
      v > hi -> int32s(rest, validity, i + 1, lo, li, v, i)
      true -> int32s(rest, validity, i + 1, lo, li, hi, hi_i)
    end
  end

  defp int32s(<<>>, _validity, _i, nil, _li, _hi, _hi_i), do: nil
  defp int32s(<<>>, _validity, _i, lo, li, hi, hi_i), do: {lo, li, hi, hi_i}

  defp float64s(<<v::float-little-64, rest::binary>>, validity, i, lo, li, hi, hi_i) do
    cond do
      bit(validity, i) == 0 -> float64s(rest, validity, i + 1, lo, li, hi, hi_i)
      lo == nil -> float64s(rest, validity, i + 1, v, i, v, i)
      v < lo -> float64s(rest, validity, i + 1, v, i, hi, hi_i)
      v > hi -> float64s(rest, validity, i + 1, lo, li, v, i)
      true -> float64s(rest, validity, i + 1, lo, li, hi, hi_i)
    end
  end

  defp float64s(<<>>, _validity, _i, nil, _li, _hi, _hi_i), do: nil
  defp float64s(<<>>, _validity, _i, lo, li, hi, hi_i), do: {lo, li, hi, hi_i}
end
