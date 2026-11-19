defmodule Macaw.Data.GatherRunsCostTest do
  @moduledoc """
  What 100 retractions across 30 open chunks cost (macaw_data#382, spec/01 §1.1.4): each
  chunk's text column is gathered by its runs of kept slots, never one slot at a time, so
  a chunk losing rows costs its columns cut and its hash. Measured on the Elixir path,
  which CI's test-elixir job runs.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Test.Work

  @schema Schema.new!(%{
            "t" => %{type: :number, window: true},
            "id" => %{type: :number, identity: true},
            "host" => %{type: :text}
          })

  # 100 retractions by identity and window value, about 3 into each of 30 chunks of 8,192
  # rows: measured 2026-11-19 at 2,399,940 reductions (4,156,147 before macaw_data#382, each chunk's
  # text column gathered a slot at a time).
  @budget 3_200_000

  @tag verifies: "gather-runs-cost"
  @tag timeout: 300_000
  test "100 retractions across 30 chunks gather their text by runs" do
    n = 30 * 8_192
    ids = Enum.to_list(0..(n - 1))

    table =
      Table.new!(
        [
          {"t", :number, ids},
          {"id", :number, ids},
          {"host", :text, Enum.map(ids, &"host-#{&1}")}
        ],
        origin: %{source: "s", resolution: 1, window: "t", span: 8_192}
      )

    retract = for k <- 0..99, i = div(k * n, 100) + 7, do: %{"t" => i, "id" => i}

    change = %{
      insert: [],
      retract: retract,
      replace: [],
      schema: @schema,
      settled: nil,
      thinned: false
    }

    {work, {out, [], 0}} =
      Work.reductions(fn -> Table.apply(table, change) end, native: :normal_schedulers)

    assert Table.size(out) == n - 100
    assert work < @budget, "#{work}"
  end
end
