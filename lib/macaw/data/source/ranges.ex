defmodule Macaw.Data.Source.Ranges do
  @moduledoc """
  Lists of slot ranges, the algebra a source manager plans and holds by (spec/01 §6.4.2).

  A range is `{lo, hi}`, the slots from `lo` up to but not including `hi`, either `nil`
  for unbounded (`t:Macaw.Data.Source.Demand.range/0`). A list is **normal** when it is
  sorted, disjoint, merged where its ranges meet and holds no empty range: every function
  here answers one, and `normalize/1` makes one of any list.

      iex> alias Macaw.Data.Source.Ranges
      iex> Ranges.normalize([{5, 9}, {nil, 2}, {2, 3}, {8, 12}, {4, 4}])
      [{nil, 3}, {5, 12}]
      iex> Ranges.subtract([{0, nil}], [{3, 5}, {9, 10}])
      [{0, 3}, {5, 9}, {10, nil}]
      iex> Ranges.covers?([{0, 10}], {2, 4})
      true
  """

  alias Macaw.Data.Source.Demand

  @type range :: Demand.range()

  @doc "`ranges` sorted, disjoint, merged where they meet, empty ones dropped."
  @spec normalize([range()]) :: [range()]
  def normalize(ranges) do
    ranges
    |> Enum.reject(&empty?/1)
    |> Enum.sort_by(fn {lo, _hi} -> low(lo) end)
    |> Enum.reduce([], fn
      {lo, hi}, [{plo, phi} | done] when phi == nil or lo == nil or lo <= phi ->
        [{plo, max_high(hi, phi)} | done]

      range, done ->
        [range | done]
    end)
    |> Enum.reverse()
  end

  @doc "Every slot in `a` or `b`."
  @spec union([range()], [range()]) :: [range()]
  def union(a, b), do: normalize(a ++ b)

  @doc "The slots of `a` that are not in `b`."
  @spec subtract([range()], [range()]) :: [range()]
  def subtract(a, b), do: subtracted(normalize(a), normalize(b), [])

  @doc "The slots in both `a` and `b`."
  @spec intersect([range()], [range()]) :: [range()]
  def intersect(a, b), do: subtract(a, subtract(a, b))

  @doc "Whether every slot of `range` is in `ranges`."
  @spec covers?([range()], range()) :: boolean()
  def covers?(ranges, range), do: subtract([range], ranges) == []

  # Whether a range holds no slot.
  defp empty?({lo, hi}) when is_integer(lo) and is_integer(hi), do: hi <= lo
  defp empty?({_lo, _hi}), do: false

  # Both lists normal: each range of `a` cut by the ranges of `b` that meet it, `b` walked
  # once.
  defp subtracted([], _b, done), do: Enum.reverse(done)
  defp subtracted(a, [], done), do: Enum.reverse(done, a)

  defp subtracted([{lo, hi} | a_rest] = a, [{blo, bhi} | b_rest] = b, done) do
    cond do
      # b's range ends before a's starts: it cuts nothing further.
      bhi != nil and lo != nil and bhi <= lo ->
        subtracted(a, b_rest, done)

      # b's range starts after a's ends: a's range is whole.
      hi != nil and blo != nil and blo >= hi ->
        subtracted(a_rest, b, [{lo, hi} | done])

      true ->
        # They meet: keep a's part before b's start, carry its part after b's end.
        done = if low(lo) < low(blo), do: [{lo, blo} | done], else: done

        if bhi != nil and high(hi) > high(bhi),
          do: subtracted([{bhi, hi} | a_rest], b_rest, done),
          else: subtracted(a_rest, b, done)
    end
  end

  # Bounds compared on one axis: an open start before every slot, an open end after.
  defp low(nil), do: {0, 0}
  defp low(k), do: {1, k}
  defp high(nil), do: {2, 0}
  defp high(k), do: {1, k}

  defp max_high(nil, _b), do: nil
  defp max_high(_a, nil), do: nil
  defp max_high(a, b), do: max(a, b)
end
