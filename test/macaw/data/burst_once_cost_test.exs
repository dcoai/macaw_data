defmodule Macaw.Data.BurstOnceCostTest do
  @moduledoc """
  What a 10,000-row burst costs (macaw_data#380, spec/01 §1.1.4): it is packed once, a
  canonical run at a time, each row's position read from the packed window column and each
  slot's rows cut from the packed runs, so no row is packed twice and no slot is computed
  from a row's term. Measured on the Elixir path, which CI's test-elixir job runs.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Test.Work

  @t0 ~U[2026-01-01 00:00:00Z]

  # A 10,000-row burst after 20,000 held rows: measured 2026-11-18 at 1,984,260 reductions
  # in event time and 1,528,037 by row count (2,868,288 and 2,144,176 before macaw_data#380,
  # every slot's rows packed again and each row's slot computed from its term).
  @windowed_budget 2_400_000
  @counted_budget 1_850_000

  defp schema(window?),
    do:
      Schema.new!(%{
        "t" => %{type: :time, window: window?},
        "id" => %{type: :number, identity: true},
        "v" => %{type: :number},
        "host" => %{type: :text}
      })

  defp row(i), do: %{"t" => DateTime.add(@t0, i), "id" => i, "v" => i / 4, "host" => "host-#{i}"}

  defp cost(origin, window?) do
    held = for i <- 0..19_999, do: row(i)

    columns =
      for {n, ty} <- [{"t", :time}, {"id", :number}, {"v", :number}, {"host", :text}],
          do: {n, ty, Enum.map(held, & &1[n])}

    table = Table.new!(columns, origin: origin)

    change = %{
      insert: Enum.map(20_000..29_999, &row/1),
      retract: [],
      replace: [],
      schema: schema(window?),
      settled: nil,
      thinned: false
    }

    {work, {_t, [], 0}} =
      Work.reductions(fn -> Table.apply(table, change) end, native: :normal_schedulers)

    work
  end

  @tag verifies: "burst-once-cost"
  @tag timeout: 300_000
  test "a 10,000-row burst is packed once" do
    windowed =
      cost(%{source: "s", resolution: 1, window: "t", span: Duration.new!(second: 8_192)}, true)

    counted = cost(%{source: "s", resolution: 1}, false)
    assert windowed < @windowed_budget, "in event time: #{windowed}"
    assert counted < @counted_budget, "by row count: #{counted}"
  end
end
