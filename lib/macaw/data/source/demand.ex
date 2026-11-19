defmodule Macaw.Data.Source.Demand do
  @moduledoc """
  The union of a source's subscribed windows, as a value (dco-tek/macaw/macaw#108, spec/01
  §6.4.1): sorted, disjoint ranges of chunk slots, each with the set of readers covering
  it, whose size is its reference count.

  A range is `{lo, hi}`: the slots from `lo` up to but not including `hi`, integers, either
  `nil` for unbounded. The segments are held in a balanced tree keyed by their start, so
  `add/3` and `remove/3` find the segments a range touches in O(log n), split only those
  at the range's ends, change their readers, and join neighbors left with the same
  readers. Each answers only the change in demand: the slots no reader covered before, or
  covers now. Nothing sorts or merges every window.

      iex> alias Macaw.Data.Source.Demand
      iex> {d, needed} = Demand.add(Demand.new(), :a, {0, 10})
      iex> needed
      [{0, 10}]
      iex> {d, needed} = Demand.add(d, :b, {5, 15})
      iex> needed
      [{10, 15}]
      iex> Demand.ranges(d)
      [{0, 15}]
      iex> {_d, released} = Demand.remove(d, :a, {0, 10})
      iex> released
      [{0, 5}]
  """

  defstruct tree: :gb_trees.empty()

  @typedoc "Slots from `lo` up to but not including `hi`, either `nil` for unbounded."
  @type range :: {integer() | nil, integer() | nil}

  @opaque t :: %__MODULE__{tree: :gb_trees.tree()}

  # Bounds are held encoded so the tree's term order is the axis's: an open start before
  # every slot, an open end after every one.
  @neg {0, 0}
  @pos {2, 0}

  @doc "No demand."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  `reader` covering `range` too: `{demand, needed}`, the ranges no reader covered before,
  in order. A reader added twice over the same slots is held once.
  """
  @spec add(t(), term(), range()) :: {t(), [range()]}
  def add(%__MODULE__{tree: tree} = demand, reader, {lo, hi}) do
    {lo, hi} = {low(lo), high(hi)}

    if lo < hi do
      {tree, needed, cursor} =
        tree
        |> overlapping(lo, hi)
        |> Enum.reduce({tree, [], lo}, fn {s_lo, s_hi, set}, {tree, needed, cursor} ->
          {tree, needed} = gap(tree, needed, cursor, s_lo, reader)
          tree = split(tree, s_lo, s_hi, set, lo, hi, MapSet.put(set, reader))
          {tree, needed, min(s_hi, hi)}
        end)

      {tree, needed} = gap(tree, needed, cursor, hi, reader)
      {%{demand | tree: joined(tree, lo, hi)}, decode(Enum.reverse(needed))}
    else
      {demand, []}
    end
  end

  @doc """
  `reader` no longer covering `range`: `{demand, released}`, the ranges no reader covers
  now, merged where they meet, in order.
  """
  @spec remove(t(), term(), range()) :: {t(), [range()]}
  def remove(%__MODULE__{tree: tree} = demand, reader, {lo, hi}) do
    {lo, hi} = {low(lo), high(hi)}

    if lo < hi do
      {tree, released} =
        tree
        |> overlapping(lo, hi)
        |> Enum.reduce({tree, []}, fn {s_lo, s_hi, set}, {tree, released} ->
          left = MapSet.delete(set, reader)
          tree = split(tree, s_lo, s_hi, set, lo, hi, left)

          if MapSet.size(left) == 0,
            do: {tree, [{max(s_lo, lo), min(s_hi, hi)} | released]},
            else: {tree, released}
        end)

      {%{demand | tree: joined(tree, lo, hi)}, released |> Enum.reverse() |> merged() |> decode()}
    else
      {demand, []}
    end
  end

  @doc "The demanded ranges: sorted, disjoint, merged where they meet."
  @spec ranges(t()) :: [range()]
  def ranges(%__MODULE__{tree: tree}) do
    tree
    |> :gb_trees.to_list()
    |> Enum.map(fn {lo, {hi, _set}} -> {lo, hi} end)
    |> merged()
    |> decode()
  end

  @doc "The readers covering slot `slot`, in no set order."
  @spec readers_at(t(), integer()) :: [term()]
  def readers_at(%__MODULE__{tree: tree}, slot) when is_integer(slot) do
    key = {1, slot}

    found =
      case :gb_trees.lookup(key, tree) do
        {:value, {_hi, set}} -> set
        :none -> preceding(tree, key)
      end

    if found, do: MapSet.to_list(found), else: []
  end

  @doc "How many segments the demand holds: at most twice the readers' ranges."
  @spec segments(t()) :: non_neg_integer()
  def segments(%__MODULE__{tree: tree}), do: :gb_trees.size(tree)

  # The readers of the segment before `key` that reaches past it, or nil.
  defp preceding(tree, key) do
    case :gb_trees.smaller(key, tree) do
      {_lo, {hi, set}} when hi > key -> set
      _none -> nil
    end
  end

  defp low(nil), do: @neg
  defp low(slot) when is_integer(slot), do: {1, slot}
  defp high(nil), do: @pos
  defp high(slot) when is_integer(slot), do: {1, slot}

  defp decode(ranges), do: Enum.map(ranges, fn {lo, hi} -> {slot(lo), slot(hi)} end)
  defp slot({1, slot}), do: slot
  defp slot(_open), do: nil

  # The segments meeting [lo, hi), in order: the one reaching into it from before, then
  # those starting in it.
  defp overlapping(tree, lo, hi) do
    before =
      case :gb_trees.smaller(lo, tree) do
        {s_lo, {s_hi, set}} when s_hi > lo -> [{s_lo, s_hi, set}]
        _none -> []
      end

    before ++ from(:gb_trees.next(:gb_trees.iterator_from(lo, tree)), hi)
  end

  defp from(:none, _hi), do: []
  defp from({s_lo, _value, _iter}, hi) when s_lo >= hi, do: []

  defp from({s_lo, {s_hi, set}, iter}, hi),
    do: [{s_lo, s_hi, set} | from(:gb_trees.next(iter), hi)]

  # A gap [from, to) newly covered by `reader` alone.
  defp gap(tree, needed, from, to, reader) when from < to,
    do: {:gb_trees.insert(from, {to, MapSet.new([reader])}, tree), [{from, to} | needed]}

  defp gap(tree, needed, _from, _to, _reader), do: {tree, needed}

  # The segment [s_lo, s_hi) of readers `set` cut at the range's ends: its part inside
  # the range holds `inside`, dropped when empty, and its parts outside keep `set`.
  defp split(tree, s_lo, s_hi, set, lo, hi, inside) do
    tree = :gb_trees.delete(s_lo, tree)
    tree = if s_lo < lo, do: :gb_trees.insert(s_lo, {lo, set}, tree), else: tree
    tree = if s_hi > hi, do: :gb_trees.insert(hi, {s_hi, set}, tree), else: tree
    i_lo = max(s_lo, lo)

    if MapSet.size(inside) > 0,
      do: :gb_trees.insert(i_lo, {min(s_hi, hi), inside}, tree),
      else: tree
  end

  # Neighbors that meet and hold the same readers joined, over the segments from the one
  # before `lo` to the one starting at `hi`: the only ones a change at [lo, hi) can leave
  # so.
  defp joined(tree, lo, hi) do
    start =
      case :gb_trees.smaller(lo, tree) do
        {s_lo, _value} -> s_lo
        :none -> lo
      end

    segments = from(:gb_trees.next(:gb_trees.iterator_from(start, tree)), next_key(tree, hi))
    join(tree, segments)
  end

  # The first key after `hi`, so the segment starting at `hi` is walked too.
  defp next_key(tree, hi) do
    case :gb_trees.larger(hi, tree) do
      {key, _value} -> key
      :none -> {3, 0}
    end
  end

  defp join(tree, [{lo, hi, set}, {hi, hi2, set} | rest]) do
    tree = :gb_trees.delete(hi, tree)
    tree = :gb_trees.update(lo, {hi2, set}, tree)
    join(tree, [{lo, hi2, set} | rest])
  end

  defp join(tree, [_segment | rest]), do: join(tree, rest)
  defp join(tree, []), do: tree

  defp merged([]), do: []

  defp merged([first | rest]) do
    rest
    |> Enum.reduce([first], fn
      {hi, next_hi}, [{lo, hi} | done] -> [{lo, next_hi} | done]
      range, done -> [range | done]
    end)
    |> Enum.reverse()
  end
end
