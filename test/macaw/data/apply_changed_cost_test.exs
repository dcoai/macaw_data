defmodule Macaw.Data.ApplyChangedCostTest do
  @moduledoc """
  What answering the chunks a change wrote costs (macaw_data#378, spec/01 §1.1.4): the
  answer is learned where each chunk is written and resolved in the pass the apply makes
  over its chunks anyway, so beyond `Table.apply/2` it costs the chunks changed, not the
  holding's. Measured on the Elixir path, which CI's test-elixir job runs.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Table.Chunk
  alias Macaw.Data.Test.Work

  @schema Schema.new!(%{
            "t" => %{type: :number, window: true},
            "id" => %{type: :number, identity: true},
            "v" => %{type: :number}
          })

  # Reductions beyond apply/2 for one row into one chunk of the holding: measured
  # 2026-11-18 at 1 with 32 chunks and -11 with 1,000 (the pass over the chunks it already
  # made, now one lookup a chunk); comparing every chunk's id and
  # version before and after, as a holder had to, cost 642 and 19,710.
  @beyond_budget 200

  defp holding(chunks) do
    n = chunks * 10
    ts = Enum.to_list(0..(n - 1))

    Table.new!(
      [{"t", :number, ts}, {"id", :number, ts}, {"v", :number, Enum.map(ts, &rem(&1, 7))}],
      origin: %{source: "s", resolution: 1, window: "t", span: 10}
    )
  end

  defp change(t),
    do: %{
      insert: [%{"t" => t + 0.5, "id" => -1, "v" => 1}],
      retract: [],
      replace: [],
      schema: @schema,
      settled: nil,
      thinned: false
    }

  defp beyond(chunks) do
    held = holding(chunks)
    change = change(div(chunks, 2) * 10 + 3)
    assert length(Table.chunks(held)) == chunks

    {plain, _} = Work.reductions(fn -> Table.apply(held, change) end, native: :normal_schedulers)

    {answered, {_t, [], 0, changes}} =
      Work.reductions(fn -> Table.apply_changed(held, change) end, native: :normal_schedulers)

    assert [{{"s", 1, _slot}, version}] = changes.changed
    assert is_binary(version) and changes.dropped == []
    answered - plain
  end

  @tag verifies: "apply-changed-cost"
  @tag timeout: 300_000
  test "answering what a change wrote costs the chunks it wrote, not the holding's" do
    at_32 = beyond(32)
    at_1000 = beyond(1_000)
    assert at_32 < @beyond_budget and at_1000 < @beyond_budget, "#{at_32} and #{at_1000}"
    assert abs(at_1000 - at_32) < 100, "#{at_32} at 32 chunks, #{at_1000} at 1,000"
  end

  # The holder's way before: every chunk's id and version, before and after, compared.
  @tag :benchmark
  test "comparing every chunk before and after" do
    for chunks <- [32, 1_000] do
      held = holding(chunks)
      {after_, [], 0} = Table.apply(held, change(div(chunks, 2) * 10 + 3))
      ver = fn t -> for {c, _, _} <- Table.chunks(t), do: {Chunk.id(c), Chunk.version(c)} end

      {work, _} =
        Work.reductions(fn ->
          before = MapSet.new(ver.(held))
          Enum.reject(ver.(after_), &MapSet.member?(before, &1))
        end)

      IO.puts("#{chunks} chunks: #{work}")
    end
  end
end
