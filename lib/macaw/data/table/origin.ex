defmodule Macaw.Data.Table.Origin do
  @moduledoc false
  # Where a source's table comes from, and so where its chunks sit (spec/01 §1.1.3): the
  # source, the resolution its relation is held at, its window field and its chunk span.
  # A chunk's logical id is `{source, resolution, slot}`, the source and resolution data
  # (a combined chunk's id is the kernel's digest of its inputs' ids), the slot the start
  # of the span its rows lie in (event time), or the position among the source's rows
  # where its run of `Table.chunk_rows/0` rows starts (row count). Nothing here reads a clock or depends on
  # the data seen before: the same rows have the same slots on every node, every time.

  @keys [:source, :resolution, :window, :span, :offset]
  @naive_epoch ~N[1970-01-01 00:00:00.000000]
  @day_us 86_400_000_000
  @largest_float 1.7976931348623157e308
  @float_precision 9_007_199_254_740_992
  @earliest_us -377_705_116_800_000_000
  # Number slots below these (2^50 over the span, spans below 2^40) lie in their rows'
  # order, far from where a float's rounding can put one out of it (`ordered_slot?/2`).
  @exact_slot 1_125_899_906_842_624
  @exact_span 1_099_511_627_776

  @typedoc "An origin, normalized: the offset is the table's, not the origin's."
  @type t :: %{source: term(), resolution: term(), window: term() | nil, span: term() | nil}

  # A given origin checked against a table's checked columns, `{name, type, values}`:
  # `{:ok, origin, offset}`, or its faults by path.
  @doc false
  @spec check(term(), [{term(), atom(), list()}]) ::
          {:ok, t() | nil, non_neg_integer()} | {:error, [{list(), term()}, ...]}
  def check(nil, _columns), do: {:ok, nil, 0}

  def check(%{} = given, columns) when not is_struct(given) do
    types = Map.new(columns, fn {name, type, _values} -> {name, type} end)
    window = Map.get(given, :window)
    span = Map.get(given, :span)
    offset = Map.get(given, :offset, 0)

    faults =
      for(key <- Map.keys(given), key not in @keys, do: {[:origin, key], :unknown_key}) ++
        for(
          key <- [:source, :resolution],
          not Map.has_key?(given, key),
          do: {[:origin, key], :required}
        ) ++
        for(
          key <- [:source, :resolution],
          Map.has_key?(given, key),
          not Macaw.Data.Table.Digest.data?(given[key]),
          do: {[:origin, key], :not_data}
        ) ++
        window_faults(window, types) ++
        span_faults(span, window, types) ++
        if(is_integer(offset) and offset >= 0,
          do: [],
          else: [{[:origin, :offset], {:type, :non_neg_integer}}]
        )

    case faults do
      [] ->
        {:ok, %{source: given.source, resolution: given.resolution, window: window, span: span},
         offset}

      _ ->
        {:error, Enum.sort(faults)}
    end
  end

  def check(_given, _columns), do: {:error, [{[:origin], {:type, :map}}]}

  defp window_faults(nil, _types), do: []

  defp window_faults(window, types) do
    case types do
      %{^window => type} when type in [:time, :number] -> []
      %{^window => type} -> [{[:origin, :window], {:type, type}}]
      _ -> [{[:origin, :window], :unknown}]
    end
  end

  defp span_faults(nil, _window, _types), do: []
  defp span_faults(span, nil, _types), do: span_faults(span, nil)

  defp span_faults(span, window, types) when is_map_key(types, window),
    do: span_faults(span, types[window])

  defp span_faults(_span, _unknown, _types), do: []

  defp span_faults(_span, nil), do: [{[:origin, :span], :no_window_field}]

  defp span_faults(span, :time),
    do: if(span_us(span), do: [], else: [{[:origin, :span], {:type, :duration}}])

  defp span_faults(span, :number),
    do: if(is_number(span) and span > 0, do: [], else: [{[:origin, :span], {:type, :number}}])

  defp span_faults(_span, _other), do: []

  @doc false
  # A span over time in microseconds: a positive `Duration` of fixed length (no years or
  # months); `nil` for anything else.
  @spec span_us(term()) :: pos_integer() | nil
  def span_us(%Duration{year: 0, month: 0} = d) do
    if duration?(d) do
      {us, _precision} = d.microsecond

      total =
        (((d.week * 7 + d.day) * 24 + d.hour) * 60 + d.minute) * 60_000_000 +
          d.second * 1_000_000 + us

      if total > 0, do: total
    end
  end

  def span_us(_other), do: nil

  @doc false
  # Whether a `Duration` is one its functions can read: integers in every unit, as
  # `Duration.new!/1` makes. The struct alone can hold anything.
  @spec duration?(term()) :: boolean()
  def duration?(%Duration{microsecond: {us, precision}} = d)
      when is_integer(us) and precision in 0..6 do
    Enum.all?([d.year, d.month, d.week, d.day, d.hour, d.minute, d.second], &is_integer/1)
  end

  def duration?(_other), do: false

  # -- layout -----------------------------------------------------------------------------

  # The table's chunks as `[{count, id}]`, in order, for `size` rows from `offset` among
  # the source's: `id` nil where the chunk's id is its content digest. `:invalid` when a
  # window value is of no kind a window takes, or not of its span's (a number under a
  # `Duration`, a time under a number): the column's own fault reports it. `{:error,
  # faults}` when the rows are not in the window field's order, in event time; by row
  # count, `Table.new/2` checks the order on the packed column (`unsorted/1`).
  @doc false
  @spec layout(
          t() | nil,
          non_neg_integer(),
          [{term(), atom(), list()}],
          non_neg_integer(),
          pos_integer()
        ) ::
          {:ok, [{pos_integer(), term()}]} | :invalid | {:error, [{list(), term()}, ...]}
  def layout(nil, _offset, _columns, size, rows), do: {:ok, counts(size, rows, nil)}

  def layout(%{window: window, span: span} = origin, _offset, columns, _size, _rows)
      when window != nil and span != nil do
    {_, _, values} = List.keyfind(columns, window, 0)
    positions = Enum.map(values, &spanned(&1, span))

    cond do
      :invalid in positions ->
        :invalid

      i = unsorted(positions, :start, 0) ->
        {:error, [{[:origin, :window], {:unsorted, i}}]}

      true ->
        {:ok,
         values
         |> Enum.map(&slot(&1, span))
         |> Enum.chunk_by(& &1)
         |> Enum.map(fn [slot | _] = run ->
           {length(run), {origin.source, origin.resolution, slot}}
         end)}
    end
  end

  def layout(origin, offset, _columns, size, rows), do: by_count(origin, offset, size, rows)

  defp by_count(origin, offset, size, rows) do
    first = min(size, rows - rem(offset, rows))
    start = offset - rem(offset, rows)

    [first | counts(size - first, rows, nil) |> Enum.map(&elem(&1, 0))]
    |> Enum.reject(&(&1 == 0))
    |> Enum.with_index()
    |> Enum.map(fn {count, k} ->
      slot = if k == 0, do: start, else: start + k * rows
      {count, {origin.source, origin.resolution, slot}}
    end)
    |> then(&{:ok, &1})
  end

  defp counts(size, rows, id) do
    full = for _ <- 1..div(size, rows)//1, do: {rows, id}
    if rem(size, rows) == 0, do: full, else: full ++ [{rem(size, rows), id}]
  end

  @doc false
  # Whether `later` may follow `earlier` in a window field's order, `nil` last.
  @spec ordered?(term(), term()) :: boolean()
  def ordered?(earlier, later), do: not after?(at(earlier), at(later))

  @doc false
  # The window field an origin names, whose order the table's rows are in and are sorted
  # by (macaw_data#239), in event time or by row count; `nil` for none.
  @spec ordered_by(t() | nil) :: term() | nil
  def ordered_by(%{window: window}), do: window
  def ordered_by(nil), do: nil

  @doc false
  # Whether the origin lays chunks in event time: a window field and a span.
  @spec windowed?(t() | nil) :: boolean()
  def windowed?(%{window: window, span: span}) when window != nil and span != nil, do: true
  def windowed?(_origin), do: false

  @doc false
  # Whether the chunks of a table in event time lie in their slots' order about `slot`
  # (macaw_data#407), so the chunk of a slot, and the place for a new one, are found by
  # bisecting the chunks by slot: a slot no chunk out of that order can be on either side
  # of. Rows are held in their positions' order (spec/01 §1.5), and a time's slot is the
  # start of its span in exact microseconds, so time slots ascend with the rows. A number's
  # does too while it is exact: past a float's precision over the span a value is its own
  # slot's start (`slot/2`), and near it an integer's exact slot and a float's rounded one
  # may come out of order, by less than a span, the same slot then laid in two chunks
  # apart. Those lie past 2^52 over the span, far from any slot this answers true for, so
  # a chunk out of order there is on the same side of this slot as its neighbors. `nil`,
  # every value missing, is last.
  @spec ordered_slot?(t(), term()) :: boolean()
  def ordered_slot?(_origin, nil), do: true
  def ordered_slot?(_origin, %DateTime{}), do: true
  def ordered_slot?(_origin, %NaiveDateTime{}), do: true

  def ordered_slot?(%{span: span}, slot) when is_number(span) and is_number(slot),
    do: span < @exact_span and abs(slot) < min(span, 1) * @exact_slot

  def ordered_slot?(_origin, _slot), do: false

  @doc false
  # The slot a window value lies in, under an origin in event time; `:invalid`, which no
  # chunk's slot is, for a value its span can't slot.
  @spec slot_of(t(), term()) :: term()
  def slot_of(%{span: span}, value) do
    if spanned(value, span) == :invalid, do: :invalid, else: slot(value, span)
  end

  @doc false
  # A window value's slot as a key, with its position (`position/1`), from one reading of
  # its instant (macaw_data#215). Two values share a key exactly when `slot_of/2` answers
  # them the same term, so rows keyed alike lie in one slot, whose term is `slot_of/2` of
  # any one of them, built once. A time's key keeps the kind of its slot, `{:utc, us}` for
  # a `DateTime` and `{:naive, us}` for a naive time or a date, at the start the term
  # holds (a `DateTime`'s clamped to the earliest it can hold); a number's is its slot
  # itself; `nil` and `:invalid` are themselves.
  @spec slot_key(t(), term()) :: {term(), number() | nil | :invalid}
  def slot_key(%{span: span} = origin, value) do
    p = at(value)

    cond do
      p == :invalid or mismatched?(value, span) -> {:invalid, p}
      is_number(value) -> {slot(value, span), p}
      true -> time_key(origin, time_kind(value), p)
    end
  end

  @doc false
  # `slot_key/2` of a time of kind `kind` (`DateTime`, `NaiveDateTime` or `Date`), or of
  # none, from its position alone, as a packed time column holds it
  # (`Column.instants/2`): no time is read or built.
  @spec time_key(t(), module(), integer() | nil) :: {term(), integer() | nil | :invalid}
  def time_key(_origin, _kind, nil), do: {nil, nil}
  def time_key(%{span: span}, _kind, p) when is_number(span), do: {:invalid, p}

  def time_key(%{span: span}, DateTime, p),
    do: {{:utc, max(start_us(p, span), @earliest_us)}, p}

  def time_key(%{span: span}, _naive_or_date, p), do: {{:naive, start_us(p, span)}, p}

  defp time_kind(%module{}), do: module
  defp time_kind(nil), do: nil

  # A number under a span that is no number, or a value that is no number under one.
  defp mismatched?(value, span) when is_number(value), do: not is_number(span)
  defp mismatched?(value, span), do: is_number(span) and value != nil

  @doc false
  # Whether a slot's span lies wholly before `until`: its end at or before it
  # (spec/01 §1.1.4). The slot `nil`, and no `until`, never.
  @spec settled?(t(), term(), term()) :: boolean()
  def settled?(_origin, nil, _until), do: false
  def settled?(_origin, _slot, nil), do: false

  def settled?(%{span: span}, slot, until) do
    case {at(slot), at(until)} do
      {start, limit} when is_number(start) and is_number(limit) ->
        start + span_size(span) <= limit

      _incomparable ->
        false
    end
  end

  defp span_size(span) when is_number(span), do: span
  defp span_size(span), do: span_us(span)

  @doc false
  # Where a window value lies, for ordering: microseconds from 1970-01-01 for a time, the
  # number itself, `nil` for none, `:invalid` for no kind a window takes.
  @spec position(term()) :: number() | nil | :invalid
  def position(value), do: at(value)

  # A window value's position, `:invalid` where its span can't slot it.
  defp spanned(value, span) when is_number(value) and not is_number(span), do: :invalid

  defp spanned(value, span) when is_number(span) and not is_number(value) and value != nil,
    do: :invalid

  defp spanned(value, _span), do: at(value)

  @doc false
  # The first index whose position comes before the one before it, `nil` last; `nil` when
  # the positions are in order.
  @spec unsorted([number() | nil]) :: non_neg_integer() | nil
  def unsorted(positions), do: unsorted(positions, :start, 0)

  defp unsorted([], _previous, _i), do: nil

  defp unsorted([p | rest], previous, i),
    do: if(after?(previous, p), do: i, else: unsorted(rest, p, i + 1))

  defp after?(:start, _p), do: false
  defp after?(_previous, nil), do: false
  defp after?(nil, _p), do: true
  defp after?(previous, p), do: previous > p

  # Where a window value lies: microseconds from 1970-01-01 for a time (a DateTime's UTC
  # instant, a naive time's wall clock, a date's midnight), the number itself, `nil` for
  # none.
  defp at(nil), do: nil
  defp at(v) when is_number(v), do: v
  defp at(%DateTime{} = t), do: DateTime.to_unix(t, :microsecond)
  defp at(%NaiveDateTime{} = t), do: NaiveDateTime.diff(t, @naive_epoch, :microsecond)
  defp at(%Date{} = d), do: Date.diff(d, ~D[1970-01-01]) * @day_us
  defp at(_other), do: :invalid

  # The start of the span a window value lies in: a UTC DateTime for a DateTime, a
  # NaiveDateTime for a naive time or a date, a number for a number; `nil` for none.
  defp slot(nil, _span), do: nil

  defp slot(v, span) when is_integer(v) and is_integer(span),
    do: Integer.floor_div(v, span) * span

  # A span past what a float holds, over a float: the value lies in the span from zero, or
  # the one before it.
  defp slot(v, span) when is_float(v) and is_integer(span) and span >= @largest_float,
    do: if(v < 0, do: -span, else: 0)

  defp slot(v, span) when is_number(v) do
    # Past a float's precision over the span, the value is its own span's start.
    if abs(v) >= @largest_float or abs(v) / @float_precision >= span,
      do: v,
      else: trunc(Float.floor(v / span)) * span
  end

  # The earliest instant a `DateTime` holds, for a span reaching back past it.
  defp slot(%DateTime{} = t, span),
    do: DateTime.from_unix!(max(start_us(at(t), span), @earliest_us), :microsecond)

  defp slot(t, span),
    do: NaiveDateTime.add(@naive_epoch, start_us(at(t), span), :microsecond)

  defp start_us(us, span) do
    span_us = span_us(span)
    Integer.floor_div(us, span_us) * span_us
  end
end
