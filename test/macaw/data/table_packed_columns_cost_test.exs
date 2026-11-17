defmodule Macaw.Data.TablePackedColumnsCostTest do
  @moduledoc """
  What the packed-column readers allocate and spend (spec/01 §1.1.6, macaw_data#318),
  counted in words of heap and in reductions (`Macaw.Data.Test.Work`): a fold builds no
  list, so over 100,000 values it allocates a few words a chunk beyond each value's own
  term, where reading `column/2` allocates words a row.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.Table
  alias Macaw.Data.Test.Work

  @n 100_000

  # Words for `fold_column/4` over 100,000 int64 values counting them, the accumulator a
  # small integer: measured 1,000, about 77 a chunk of the 13, none a row. Reading
  # `column/2` and reducing it measured 403,602.
  @int_words 2_000
  # The same over float64 values: a float read from its buffer is a term of two words on
  # the heap, so the fold allocates those and the same few a chunk: measured 201,303 (with
  # every seventh value missing 201,615), against 604,176 through `column/2` (1,130,302).
  @float_words 2 * @n + 2_000
  # Reductions for those folds: measured 312,775 (612,824 with gaps, a validity bit read a
  # slot), against 501,878 through `column/2` (726,891).
  @fold_reductions 4 * @n
  @gaps_reductions 7 * @n
  # `extent/2` and `count_valid/2` over int64: measured 1,267 and 267 words; a float
  # extent allocates a new extreme's float only, 201,282 over ascending values.
  @extent_words 2_000
  @count_words 1_000
  # `count_valid/2`'s reductions: measured 12,788, a bitmap's bytes, not its bits.
  @count_reductions 20_000

  defp words(f), do: elem(Work.words(f), 0)
  defp red(f), do: elem(Work.reductions(f), 0)

  defp count(_v, k), do: k + 1

  @tag verifies: "table-packed-cost"
  test "fold_column over 100,000 values allocates words a chunk beyond each value's term" do
    ints = Table.new!([{"v", :number, Enum.to_list(1..@n)}])
    floats = Table.new!([{"v", :number, Enum.map(1..@n, &(&1 * 0.5))}])

    gaps =
      Table.new!([{"v", :number, Enum.map(1..@n, &if(rem(&1, 7) == 0, do: nil, else: &1 * 0.5))}])

    assert {words, @n} = Work.words(fn -> Table.fold_column(ints, "v", 0, &count/2) end)
    assert words <= @int_words, "int64 fold: #{words} words"

    for table <- [floats, gaps] do
      words = words(fn -> Table.fold_column(table, "v", 0, &count/2) end)
      assert words <= @float_words, "float64 fold: #{words} words"
    end

    through_column = words(fn -> Enum.reduce(Table.column(ints, "v"), 0, &count/2) end)
    assert through_column > 100 * @int_words

    assert red(fn -> Table.fold_column(floats, "v", 0, &count/2) end) <= @fold_reductions
    assert red(fn -> Table.fold_column(gaps, "v", 0, &count/2) end) <= @gaps_reductions

    assert words(fn -> Table.extent(ints, "v") end) <= @extent_words
    assert words(fn -> Table.count_valid(gaps, "v") end) <= @count_words
    assert red(fn -> Table.count_valid(gaps, "v") end) <= @count_reductions
  end

  @tag verifies: "table-packed-cost"
  test "a fold's words grow with the chunks, never with the rows" do
    fold = fn n ->
      table = Table.new!([{"v", :number, Enum.to_list(1..n)}])
      words(fn -> Table.fold_column(table, "v", 0, &count/2) end)
    end

    # Two tables of the same 13 chunks, the second's last one full, 8,191 rows more: a
    # chunk of one row against a full one, its buffers on the heap or off it, measured 68
    # words apart.
    assert abs(fold.(12 * 8_192 + 1) - fold.(13 * 8_192)) <= 128
  end
end
