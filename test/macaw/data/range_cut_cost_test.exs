defmodule Macaw.Data.RangeCutCostTest do
  @moduledoc """
  What a 100-row range replacement into an open 8,192-row chunk costs (macaw_data#379,
  spec/01 §4.2): the rows it takes out are found by bisection and cut where the columns
  lie, so it costs the cut, its rows' insertion and the chunk's hash, never every row
  read, matched and packed again. Measured on the Elixir path, which CI's test-elixir job
  runs.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Test.Work

  @schema Schema.new!(%{
            "t" => %{type: :number, window: true},
            "id" => %{type: :number, identity: true},
            "v" => %{type: :number},
            "host" => %{type: :text}
          })

  # Measured 2026-11-19 at 940,564 reductions (1,956,539 before macaw_data#379, the chunk's
  # rows read, matched and packed again); most of the rest is inserting the 100 rows, the
  # held rows after them merged with them, and the hash.
  @budget 1_300_000

  defp row(i, v), do: %{"t" => i, "id" => i, "v" => v, "host" => "host-#{i}"}

  @tag verifies: "range-cut-cost"
  @tag timeout: 300_000
  test "a 100-row replacement into an open chunk is a cut and a join" do
    n = 3 * 8_192
    rows = for i <- 0..(n - 1), do: row(i, rem(i, 13))

    columns =
      for {name, type} <- [{"t", :number}, {"id", :number}, {"v", :number}, {"host", :text}],
          do: {name, type, Enum.map(rows, & &1[name])}

    table = Table.new!(columns, origin: %{source: "s", resolution: 1, window: "t", span: 8_192})
    new = for i <- 10_000..10_099, do: row(i, 77)

    change = %{
      insert: [],
      retract: [],
      replace: [%{from: 10_000, to: 10_100, identities: nil, rows: new}],
      schema: @schema,
      settled: nil,
      thinned: false
    }

    {work, {out, [], 0}} =
      Work.reductions(fn -> Table.apply(table, change) end, native: :normal_schedulers)

    assert Table.size(out) == n
    assert work < @budget, "#{work}"
  end
end
