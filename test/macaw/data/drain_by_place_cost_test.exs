defmodule Macaw.Data.DrainByPlaceCostTest do
  @moduledoc """
  What a drain costs as its holding grows (macaw_data#366, spec/01 §1.1.4): 1,000
  retractions, and 1,000 late rows, all into a holding's first 10 chunks, cost the same
  at 10 chunks and at many but for the chunks the drain lays once, since each chunk is
  found by its place, never by walking the chunk list for each row. Measured on the
  Elixir path, which CI's test-elixir job runs without the kernels.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Table.Identity
  alias Macaw.Data.Test.Work

  @schema Schema.new!(%{
            "id" => %{type: :number, identity: true},
            "t" => %{type: :number, window: true},
            "v" => %{type: :number}
          })

  defp change(fields),
    do:
      Map.merge(
        %{insert: [], retract: [], replace: [], schema: @schema, settled: nil, thinned: false},
        Map.new(fields)
      )

  # `n` chunks: in slots of one, 200 rows a slot; by row count, 8,192 rows a chunk.
  defp held(n, span) do
    rows = if span, do: n * 200, else: n * 8_192
    ids = Enum.to_list(0..(rows - 1))
    ts = if span, do: Enum.map(ids, &div(&1, 200)), else: ids

    Table.new!(
      [{"id", :number, ids}, {"t", :number, ts}, {"v", :number, Enum.map(ids, &rem(&1, 7))}],
      origin: %{source: "s", resolution: 1, window: "t", span: span}
    )
  end

  defp work(fun) do
    {work, _out} = Work.reductions(fun, native: :normal_schedulers)
    work
  end

  defp in_slots(n) do
    table = held(n, 1)
    retract = for i <- 0..999, do: %{"id" => i * 2, "t" => div(i * 2, 200)}
    late = for i <- 0..999, do: %{"id" => 10_000_000 + i, "t" => rem(i, 10), "v" => 1}

    {work(fn -> Table.apply(table, change(retract: retract)) end),
     work(fn -> Table.apply(table, change(insert: late)) end)}
  end

  defp by_count(n) do
    table = held(n, nil)
    retract = for i <- 0..999, do: %{"id" => i * 80}
    index = Identity.build(table, ["id"])
    late = for i <- 0..999, do: %{"id" => 10_000_000 + i, "t" => i * 80 + 0.5, "v" => 1}

    {work(fn -> Table.apply_indexed(table, change(retract: retract), index) end),
     work(fn -> Table.apply(table, change(insert: late)) end)}
  end

  # Measured 2026-11-18 on the Elixir path, reductions at few chunks and at many:
  # - in slots, 10 and 1,000 chunks: 1,000 retractions 538,837 and 590,594 (643,242 and
  #   9,591,066 before macaw_data#366, every chunk walked a retraction); 1,000 late rows
  #   196,000 and 245,195 (196,191 and 225,277);
  # - by row count, 10 and 100 chunks: 1,000 retractions through the index 1,693,591 and
  #   1,695,841 (1,821,643 and 2,811,973); 1,000 late rows 10,312,709 and 10,323,358
  #   (10,333,914 and 10,339,907), the chunks they go into placed and hashed.
  # What grows with the chunks is laying them once: about 50 reductions a chunk. With the
  # index packed off the heap (macaw_data#373) the retractions by row count cost 1,909,602
  # and 1,939,859: each lookup bisects ten times the keys at 100 chunks, a few more steps.
  @slots_growth 100_000
  @count_growth 50_000

  @tag verifies: "drain-by-place-cost"
  @tag timeout: 600_000
  test "1,000 retractions and 1,000 late rows cost the same at few chunks and many" do
    {retract_few, late_few} = in_slots(10)
    {retract_many, late_many} = in_slots(1_000)
    assert retract_many - retract_few < @slots_growth, "slots: #{retract_few} to #{retract_many}"
    assert late_many - late_few < @slots_growth, "slots, late: #{late_few} to #{late_many}"

    {retract_few, late_few} = by_count(10)
    {retract_many, late_many} = by_count(100)

    assert retract_many - retract_few < @count_growth,
           "row count: #{retract_few} to #{retract_many}"

    assert late_many - late_few < @count_growth, "row count, late: #{late_few} to #{late_many}"
  end
end
