defmodule Macaw.Data.Source.Subscriptions do
  @moduledoc """
  Readers' windows of one source, as a value (dco-tek/macaw/macaw#108, spec/01 §6.4.1):
  each reader's window and budget, and the demand they make together, so a source manager
  knows all demand before it reads.

  - **The axis is the chunks' slots** (spec/01 §1.1.3). `new/1` takes the window field's
    `type:`, its chunk `span:` and the `now:` sliding windows are resolved at. Slot *k*
    holds the window values from *k* spans to *k* + 1 from the fixed origin a source's
    table is laid from, by the same arithmetic, so a chunk's slot is exactly the slot a
    window demands. A source with no span is demanded whole: every window is
    `{nil, nil}`.
  - **A window** is `nil` (everything, rows with no window value included), `[from, to]`
    of the field's type, either bound `nil` for open, or `{:last, span}`, the span up to
    `now`, moved by `at/2`.
  - **Every change answers the change in demand**, `%{needed: ranges, released: ranges}`,
    from `Macaw.Data.Source.Demand`: the slots no reader demanded before, and those no
    reader demands now.
  - **`covering/2` is the reverse index:** the readers whose window covers a chunk, given
    by its id or its slot, so an event is routed to exactly the readers it concerns.

  Errors are values: every function answers its faults by path, nothing changed.

      iex> alias Macaw.Data.Source.Subscriptions
      iex> {:ok, subs} = Subscriptions.new(type: :number, span: 10)
      iex> {:ok, subs, change} = Subscriptions.subscribe(subs, :a, [100, 110], nil)
      iex> change
      %{needed: [{10, 12}], released: []}
      iex> {:ok, subs, change} = Subscriptions.subscribe(subs, :b, [105, 125], 500)
      iex> change
      %{needed: [{12, 13}], released: []}
      iex> Subscriptions.demand(subs)
      [{10, 13}]
      iex> Enum.sort(Subscriptions.covering(subs, {:source, 1, 110}))
      [:a, :b]
  """

  alias Macaw.Data.Source.Demand
  alias Macaw.Data.Table.Origin
  alias Macaw.Data.Window

  defstruct type: nil,
            span: nil,
            unit: nil,
            now: nil,
            demand: Demand.new(),
            readers: %{},
            unplaced: MapSet.new(),
            sliding: MapSet.new()

  @typedoc "Slots from `lo` up to but not including `hi`, either `nil` for unbounded."
  @type range :: Demand.range()

  @typedoc "A reader's window: everything, a range of the window field, or a sliding span."
  @type window :: nil | [term()] | {:last, Duration.t() | number()}

  @typedoc "The change in demand one call made."
  @type change :: %{needed: [range()], released: [range()]}

  @type fault :: {list(), term()}

  @opaque t :: %__MODULE__{}

  @none %{needed: [], released: []}

  @doc """
  No subscriptions over a window field of `type:` (`:time`, `:number`, or `nil` and
  `:point`, which have no slots), its chunk `span:` (a positive `Duration` of fixed length
  over a time, a positive number over a number) and the `now:` sliding windows are
  resolved at. With no span the source is demanded whole. A value it can't use is
  `{[key], {:type, type}}`, every fault at once.
  """
  @spec new(keyword()) :: {:ok, t()} | {:error, [fault(), ...]}
  def new(opts \\ []) do
    with {:ok, opts} <- Macaw.Data.Options.known(opts, type: nil, span: nil, now: nil) do
      type = opts[:type]
      span = opts[:span]
      now = opts[:now]

      faults =
        cond do
          type not in [nil, :time, :number, :point] ->
            [{[:type], {:type, :window_type}}]

          true ->
            span_faults(type, span) ++ now_faults(type, now)
        end

      if faults == [] do
        unit = unit(type, span)

        {:ok,
         %__MODULE__{
           type: type,
           span: unit && span,
           unit: unit,
           now: now
         }}
      else
        {:error, faults}
      end
    end
  end

  defp span_faults(:time, span) when span != nil,
    do: if(Origin.span_us(span), do: [], else: [{[:span], {:type, :duration}}])

  defp span_faults(:number, span) when span != nil,
    do: if(is_number(span) and span > 0, do: [], else: [{[:span], {:type, :number}}])

  defp span_faults(_type, _span), do: []

  defp now_faults(type, now) when type in [:time, :number] and now != nil,
    do: if(Window.applies?([now, nil], type), do: [], else: [{[:now], {:type, type}}])

  defp now_faults(_type, _now), do: []

  # The size of a slot on the position axis (microseconds for a time), nil for none.
  defp unit(:time, span) when span != nil, do: Origin.span_us(span)
  defp unit(:number, span) when span != nil, do: span
  defp unit(_type, _span), do: nil

  @doc """
  `reader` subscribed to `window` with `budget`: `{:ok, subs, change}`, or its faults
  with nothing changed. A reader already subscribed is `{[:reader], :subscribed}`.
  """
  @spec subscribe(t(), term(), window(), pos_integer() | nil) ::
          {:ok, t(), change()} | {:error, [fault(), ...]}
  def subscribe(%__MODULE__{readers: readers} = subs, reader, window, budget) do
    reader_faults = if Map.has_key?(readers, reader), do: [{[:reader], :subscribed}], else: []

    with {:ok, range} <- checked(subs, reader_faults, window, budget) do
      {subs, needed} = added(subs, reader, window, budget, range)
      {:ok, subs, %{needed: needed, released: []}}
    end
  end

  @doc """
  `reader`'s window and budget moved: `{:ok, subs, change}`, the new window added before
  the old is removed, so the slots both cover are neither released nor needed. A reader
  not subscribed is `{[:reader], :unknown}`.
  """
  @spec move(t(), term(), window(), pos_integer() | nil) ::
          {:ok, t(), change()} | {:error, [fault(), ...]}
  def move(%__MODULE__{readers: readers} = subs, reader, window, budget) do
    reader_faults = if Map.has_key?(readers, reader), do: [], else: [{[:reader], :unknown}]

    with {:ok, range} <- checked(subs, reader_faults, window, budget) do
      %{range: old} = Map.fetch!(readers, reader)
      {subs, needed} = added(subs, reader, window, budget, range)
      {subs, released} = removed(subs, reader, old, range)
      {:ok, subs, %{needed: needed, released: released}}
    end
  end

  @doc """
  `reader` unsubscribed: `{:ok, subs, change}`, the slots no reader demands now released.
  A reader not subscribed changes nothing.
  """
  @spec unsubscribe(t(), term()) :: {:ok, t(), change()}
  def unsubscribe(%__MODULE__{readers: readers} = subs, reader) do
    case Map.fetch(readers, reader) do
      {:ok, %{range: range}} ->
        {subs, released} = removed(subs, reader, range)

        subs = %{
          subs
          | readers: Map.delete(subs.readers, reader),
            unplaced: MapSet.delete(subs.unplaced, reader),
            sliding: MapSet.delete(subs.sliding, reader)
        }

        {:ok, subs, %{needed: [], released: released}}

      :error ->
        {:ok, subs, @none}
    end
  end

  @doc """
  Every sliding window moved to `now`: `{:ok, subs, change}`, every new range added
  before any old one is removed, so a slot one window leaves and another reaches is
  neither released nor needed. A `now` not of the window field's type is
  `{[:now], {:type, type}}`.
  """
  @spec at(t(), term()) :: {:ok, t(), change()} | {:error, [fault(), ...]}
  def at(%__MODULE__{type: type} = subs, now) do
    case now_faults(type, now) do
      [] ->
        subs = %{subs | now: now}

        moved =
          for reader <- Enum.sort(subs.sliding),
              %{window: window, range: old} = Map.fetch!(subs.readers, reader),
              new = slots(subs, window),
              new != old,
              do: {reader, old, new}

        {subs, needed} =
          Enum.reduce(moved, {subs, []}, fn {reader, _old, new}, {subs, needed} ->
            {demand, more} = Demand.add(subs.demand, reader, new)
            readers = Map.update!(subs.readers, reader, &%{&1 | range: new})
            {%{subs | demand: demand, readers: readers}, needed ++ more}
          end)

        {subs, released} =
          Enum.reduce(moved, {subs, []}, fn {reader, old, new}, {subs, released} ->
            {subs, more} = removed(subs, reader, old, new)
            {subs, released ++ more}
          end)

        {:ok, subs, %{needed: merged(needed), released: merged(released)}}

      faults ->
        {:error, faults}
    end
  end

  @doc "The demand: every window's slots, sorted, disjoint, merged where they meet."
  @spec demand(t()) :: [range()]
  def demand(%__MODULE__{demand: demand}), do: Demand.ranges(demand)

  @doc "The window `reader` subscribed, `nil` for one not subscribed (or for everything)."
  @spec window(t(), term()) :: window()
  def window(%__MODULE__{readers: readers}, reader), do: get_in(readers, [reader, :window])

  @doc "The budget `reader` subscribed with, `nil` for one not subscribed or none."
  @spec budget(t(), term()) :: pos_integer() | nil
  def budget(%__MODULE__{readers: readers}, reader), do: get_in(readers, [reader, :budget])

  @doc "The slots `reader`'s window demands now, `nil` for one not subscribed."
  @spec range(t(), term()) :: range() | nil
  def range(%__MODULE__{readers: readers}, reader), do: get_in(readers, [reader, :range])

  @doc "Every reader subscribed, in no set order."
  @spec readers(t()) :: [term()]
  def readers(%__MODULE__{readers: readers}), do: Map.keys(readers)

  @doc """
  The readers whose window covers a chunk, given as its id `{source, resolution, slot}`
  or its slot, in no set order: of a source demanded whole, every reader; of the slot
  `nil`, rows with no window value, the readers whose window is `nil`.
  """
  @spec covering(t(), term()) :: [term()]
  def covering(%__MODULE__{unit: nil, readers: readers}, _chunk), do: Map.keys(readers)
  def covering(%__MODULE__{} = subs, {_source, _resolution, slot}), do: covering(subs, slot)
  def covering(%__MODULE__{unplaced: unplaced}, nil), do: MapSet.to_list(unplaced)

  def covering(%__MODULE__{demand: demand} = subs, slot) do
    case slot_index(subs, slot) do
      nil -> []
      k -> Demand.readers_at(demand, k)
    end
  end

  @doc "How many readers cover a chunk: its reference count."
  @spec count(t(), term()) :: non_neg_integer()
  def count(%__MODULE__{} = subs, chunk), do: length(covering(subs, chunk))

  @doc "Whether any reader covers a chunk: pinned while one does."
  @spec pinned?(t(), term()) :: boolean()
  def pinned?(%__MODULE__{} = subs, chunk), do: covering(subs, chunk) != []

  @doc """
  The slot a chunk's slot term starts (`{source, resolution, slot}`'s third element), as
  a slot number on this axis; `nil` for a source demanded whole, the slot `nil`, or a
  term of no kind the axis takes.
  """
  @spec slot_index(t(), term()) :: integer() | nil
  def slot_index(%__MODULE__{unit: nil}, _slot), do: nil
  def slot_index(%__MODULE__{}, nil), do: nil

  def slot_index(%__MODULE__{unit: unit, type: type}, slot) do
    case Origin.position(slot) do
      p when type == :time and is_integer(p) and not is_number(slot) -> Integer.floor_div(p, unit)
      p when type == :number and is_integer(p) and is_integer(unit) -> Integer.floor_div(p, unit)
      p when type == :number and is_number(p) -> round(p / unit)
      _other -> nil
    end
  end

  @doc """
  Where a slot starts on the window field, as a value a request's window takes: a UTC
  `DateTime` over a time, a number over a number; `nil` for an unbounded end.
  """
  @spec start(t(), integer() | nil) :: term()
  def start(%__MODULE__{}, nil), do: nil

  def start(%__MODULE__{type: :time, unit: unit}, k),
    do: DateTime.from_unix!(k * unit, :microsecond)

  def start(%__MODULE__{type: :number, unit: unit}, k), do: k * unit

  @doc false
  # The slots a window touches (`:outer`, what it demands) or lies wholly over (`:inner`,
  # what a delivery served for it holds whole), for a source manager (spec/01 §6.4.3): a
  # slot k holds [k·span, (k + 1)·span), so the inner slots start at or after the window's
  # start and end at or before its end. A source demanded whole is `{nil, nil}` either way.
  @spec slots_of(t(), window(), :outer | :inner | :range) :: range()
  def slots_of(%__MODULE__{} = subs, window, :outer), do: slots(subs, window)
  def slots_of(%__MODULE__{unit: nil}, _window, :inner), do: {nil, nil}
  def slots_of(%__MODULE__{}, nil, :inner), do: {nil, nil}

  def slots_of(%__MODULE__{} = subs, [from, to], :inner) do
    lo = from && ceiling(subs, position(from))
    hi = to && index(subs, position(to))
    {lo, hi}
  end

  # The slots a half-open range [from, to) of the window field touches, as a change
  # notice names one (spec/01 §5.1): from the slot `from` lies in up to the first slot at
  # or after `to`.
  def slots_of(%__MODULE__{unit: nil}, _range, :range), do: {nil, nil}

  def slots_of(%__MODULE__{} = subs, [from, to], :range) do
    lo = from && index(subs, position(from))
    hi = to && ceiling(subs, position(to))
    {lo, hi}
  end

  @doc false
  # Whether the source is demanded whole: its chunks have no span.
  @spec whole?(t()) :: boolean()
  def whole?(%__MODULE__{unit: unit}), do: unit == nil

  # The first slot starting at or after a position.
  defp ceiling(%{unit: unit} = subs, p) do
    k = index(subs, p)
    if k * unit == p, do: k, else: k + 1
  end

  # -- windows -------------------------------------------------------------------------------

  defp checked(subs, reader_faults, window, budget) do
    case reader_faults ++ window_faults(subs, window) ++ budget_faults(budget) do
      [] -> {:ok, slots(subs, window)}
      faults -> {:error, faults}
    end
  end

  defp budget_faults(nil), do: []
  defp budget_faults(b) when is_integer(b) and b > 0, do: []
  defp budget_faults(_b), do: [{[:budget], {:type, :pos_integer}}]

  defp window_faults(_subs, nil), do: []
  defp window_faults(%{type: type}, [_from, _to]) when type not in [:time, :number], do: []

  defp window_faults(%{type: type}, [from, to] = window) do
    cond do
      not Window.applies?(window, type) ->
        [{[:window], {:type, type}}]

      from != nil and to != nil and Window.compare(from, to) == :gt ->
        [{[:window], {:window, :inverted}}]

      true ->
        []
    end
  end

  defp window_faults(%{type: type}, {:last, _span}) when type not in [:time, :number], do: []

  defp window_faults(%{type: type, now: now}, {:last, span}) do
    cond do
      sliding_span(type, span) == nil -> [{[:window], {:type, :span}}]
      now == nil -> [{[:window], :no_now}]
      true -> []
    end
  end

  defp window_faults(_subs, _window), do: [{[:window], {:type, :window}}]

  defp sliding_span(:time, span), do: Origin.span_us(span)
  defp sliding_span(:number, span) when is_number(span) and span > 0, do: span
  defp sliding_span(_type, _span), do: nil

  # The slots a window demands now.
  defp slots(%{unit: nil}, _window), do: {nil, nil}
  defp slots(_subs, nil), do: {nil, nil}

  defp slots(subs, [from, to]),
    do: {from && index(subs, position(from)), to && index(subs, position(to)) + 1}

  defp slots(%{type: type, now: now} = subs, {:last, span}) do
    at = position(now)
    {index(subs, at - sliding_span(type, span)), index(subs, at) + 1}
  end

  defp position(value), do: Window.position(value)

  # The slot a position lies in, as `Table`'s origin slots a window value
  # (`Origin.slot_of/2`): the floor of the position over the span.
  defp index(%{unit: unit}, p) when is_integer(p) and is_integer(unit),
    do: Integer.floor_div(p, unit)

  defp index(%{unit: unit}, p), do: trunc(Float.floor(p / unit))

  defp added(subs, reader, window, budget, range) do
    {demand, needed} = Demand.add(subs.demand, reader, range)

    subs = %{
      subs
      | demand: demand,
        readers: Map.put(subs.readers, reader, %{window: window, budget: budget, range: range}),
        unplaced: mark(subs.unplaced, reader, window == nil),
        sliding: mark(subs.sliding, reader, match?({:last, _}, window) and subs.unit != nil)
    }

    {subs, needed}
  end

  defp removed(subs, reader, range) do
    {demand, released} = Demand.remove(subs.demand, reader, range)
    {%{subs | demand: demand}, released}
  end

  # The old range removed but for the part the new one, already added, still covers.
  defp removed(subs, reader, old, new) do
    Enum.reduce(minus(old, new), {subs, []}, fn piece, {subs, released} ->
      {subs, more} = removed(subs, reader, piece)
      {subs, released ++ more}
    end)
  end

  # The parts of `{lo, hi}` outside `{nlo, nhi}`: at most one before it and one after.
  defp minus({lo, hi}, {nlo, nhi}) do
    before = if nlo != nil and below?(lo, nlo), do: [{lo, at_most(hi, nlo)}], else: []
    after_ = if nhi != nil and above?(hi, nhi), do: [{at_least(lo, nhi), hi}], else: []
    Enum.filter(before ++ after_, &nonempty?/1)
  end

  defp below?(nil, _k), do: true
  defp below?(lo, k), do: lo < k
  defp above?(nil, _k), do: true
  defp above?(hi, k), do: hi > k
  defp at_most(nil, k), do: k
  defp at_most(hi, k), do: min(hi, k)
  defp at_least(nil, k), do: k
  defp at_least(lo, k), do: max(lo, k)
  defp nonempty?({lo, hi}), do: lo == nil or hi == nil or lo < hi

  defp mark(set, reader, true), do: MapSet.put(set, reader)
  defp mark(set, reader, false), do: MapSet.delete(set, reader)

  # Ranges from several changes, sorted and merged where they meet.
  defp merged(ranges) do
    ranges
    |> Enum.sort_by(fn {lo, _hi} -> if lo == nil, do: {0, 0}, else: {1, lo} end)
    |> Enum.reduce([], fn
      {lo, hi}, [{plo, phi} | done] when phi != nil and lo != nil and lo <= phi ->
        [{plo, if(hi == nil or hi > phi, do: hi, else: phi)} | done]

      range, done ->
        [range | done]
    end)
    |> Enum.reverse()
  end
end
