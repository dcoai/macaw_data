defmodule Macaw.Data.SettledWriteCostTest do
  @moduledoc """
  What a write to a settled chunk costs (macaw_data#376, spec/01 §1.1.4): its delta is
  read into the chunk by gathering its base's kept runs and splicing the side rows in,
  nothing decoded, so a late row or a 100-row replacement costs about the chunk's hash and
  its columns cut, never its rows read, matched and sorted. Measured on the Elixir path,
  which CI's test-elixir job runs.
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

  # Into a settled 8,192-row chunk: measured 2026-11-18 at 134,989 reductions for one late
  # row and 223,004 for a 100-row replacement (1,215,051 and 1,359,067 before
  # macaw_data#376, every base row decoded, matched and sorted).
  @late_budget 250_000
  @replace_budget 400_000

  defp row(i, v), do: %{"t" => i, "id" => i, "v" => v, "host" => "host-#{i}"}

  defp holding do
    n = 3 * 8_192
    rows = for i <- 0..(n - 1), do: row(i, rem(i, 13))

    columns =
      for {name, type} <- [{"t", :number}, {"id", :number}, {"v", :number}, {"host", :text}],
          do: {name, type, Enum.map(rows, & &1[name])}

    Table.new!(columns, origin: %{source: "s", resolution: 1, window: "t", span: 8_192})
  end

  defp change(fields),
    do:
      Map.merge(
        %{
          insert: [],
          retract: [],
          replace: [],
          schema: @schema,
          settled: 2 * 8_192,
          thinned: false
        },
        Map.new(fields)
      )

  defp work(table, change) do
    {work, {_t, [], 0}} =
      Work.reductions(fn -> Table.apply(table, change) end, native: :normal_schedulers)

    work
  end

  @tag verifies: "settled-write-cost"
  @tag timeout: 300_000
  test "a late row and a replacement into a settled chunk cost its hash and cut, not its rows" do
    table = holding()
    late = work(table, change(insert: [%{row(4_000, 99) | "id" => -1}]))
    rows = for i <- 4_000..4_099, do: row(i, 77)

    replace =
      work(table, change(replace: [%{from: 4_000, to: 4_100, identities: nil, rows: rows}]))

    assert late < @late_budget, "late row: #{late}"
    assert replace < @replace_budget, "replacement: #{replace}"
  end
end
