defmodule Macaw.Data.ChunkOnceCostTest do
  @moduledoc """
  What a drain costs that withdraws or places many rows in one chunk (macaw_data#342,
  spec/01 §1.1.4, §4.2): each chunk it touches is written once, whatever number of rows
  it withdraws from it or places in it, so the work grows with the rows changed and the
  chunk once, never with the chunk once a row.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Test.Work

  @schema Schema.new!(%{
            "id" => %{type: :number, identity: true},
            "t" => %{type: :number, window: true},
            "s" => %{type: :text},
            "v" => %{type: :number}
          })

  @n 8_192

  # One chunk of 8,192 rows: in event time, its slot spanning them all, or laid by row
  # count with its window field. A text column, so an open chunk is no int64 and float64
  # alone.
  defp held(origin) do
    ids = Enum.to_list(0..(@n - 1))

    Table.new!(
      [
        {"id", :number, ids},
        {"t", :number, ids},
        {"s", :text, Enum.map(ids, &"r#{&1}")},
        {"v", :number, Enum.map(ids, &(&1 * 0.5))}
      ],
      origin: origin
    )
  end

  defp slotted, do: held(%{source: "taps", resolution: 1, window: "t", span: 100_000})

  defp change(fields),
    do:
      Map.merge(
        %{insert: [], retract: [], replace: [], schema: @schema, settled: nil, thinned: false},
        Map.new(fields)
      )

  defp row(i), do: %{"id" => i, "t" => i, "s" => "r#{i}", "v" => i * 0.5}

  # Reductions and words of applying `change` to `table`, one chunk in and one out.
  defp applied(table, fields) do
    change = change(fields)
    fun = fn -> Table.apply(table, change) end
    {work, {out, [], 0}} = Work.reductions(fun, native: :normal_schedulers)
    {words, _out} = Work.words(fun, native: :normal_schedulers)
    assert [_one] = Table.chunks(out)
    {work, words}
  end

  defp withdrawn(k, settled) do
    retract = for i <- 0..(k - 1), do: row(i * 7)
    applied(slotted(), retract: retract, settled: settled)
  end

  defp late(k) do
    table = held(%{source: "taps", resolution: 1, window: "t", span: nil})
    insert = for i <- 0..(k - 1), do: %{row(i * 7) | "id" => @n + i}
    applied(table, insert: insert)
  end

  # Reductions and words, measured 2026-11-18, withdrawing or placing 1, 100 and 1,000 rows
  # in one 8,192-row chunk (before macaw_data#342 in parentheses):
  # - from a settled chunk: 173,430, 313,275 and 1,623,878 reductions; 144,593, 242,834
  #   and 1,086,257 words (941,480, 93,495,454 and 907,328,719; 1,316,813, 131,962,168 and
  #   1,298,826,162);
  # - from an open chunk with a text column: 137,426, 277,274 and 1,567,868; 78,875,
  #   173,355 and 1,020,118 (917,472, 90,866,835 and 859,967,627; 1,245,827, 127,015,773 and
  #   1,178,799,177);
  # - late rows into a chunk laid by row count: 1,081,507, 1,203,552 and 1,450,125;
  #   1,374,568, 1,427,909 and 1,693,993 (1,081,492, 108,541,035 and 1,142,177,868;
  #   1,374,504, 138,720,082 and 1,468,242,451).
  @thousand {2_500_000, 3_000_000}
  @one_settled 300_000
  @one_open 250_000

  defp within!({work, words}, {work_budget, words_budget}, what) do
    assert work < work_budget, "#{what}, reductions: #{work}"
    assert words < words_budget, "#{what}, words: #{words}"
  end

  @tag verifies: "chunk-once-cost"
  @tag timeout: 120_000
  test "withdrawing 1,000 rows from a settled chunk writes its delta once" do
    {one, _words} = withdrawn(1, 100_000)
    assert one < @one_settled, "one row: #{one}"
    within!(withdrawn(1_000, 100_000), @thousand, "1,000 rows")
  end

  @tag verifies: "chunk-once-cost"
  @tag timeout: 120_000
  test "withdrawing 1,000 rows from an open chunk with a text column cuts it once" do
    {one, _words} = withdrawn(1, nil)
    assert one < @one_open, "one row: #{one}"
    within!(withdrawn(1_000, nil), @thousand, "1,000 rows")
  end

  @tag verifies: "chunk-once-cost"
  @tag timeout: 120_000
  test "placing 1,000 late rows in a chunk laid by row count writes it once" do
    within!(late(100), @thousand, "100 late rows")
    within!(late(1_000), @thousand, "1,000 late rows")
  end
end
