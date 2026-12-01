defmodule Macaw.Data.Operations.LadderChunksCostTest do
  @moduledoc """
  `m4` and `lttb` over many small chunks cost a fixed budget a chunk (macaw_data#483,
  #486). A table appended a few rows at a time holds as many chunks until it is compacted,
  and over 2,000 one-row chunks with about 30 % of y missing, `m4` took 19.6 s with the
  kernels and 24.2 s on the Elixir path, quadrupling as the chunks doubled. Two costs grew
  with the square of the chunks: every chunk a finish gathered rows from was named by a
  key holding every part's key, digested again for each (`Step.merge/6` now digests the
  parts' keys once), and each `Ladder.combine/2` copied the views and pieces combined
  before it (it now joins the two sides, and `Ladder.merged/2` reads them once).

  Counted in reductions (`Macaw.Data.Test.Work`), on the Elixir path and with the kernels
  on normal schedulers, at 500 and 2,000 chunks: a budget a chunk, and the larger table's
  count within a fifth of four times the smaller's. Measured 2026-12-01, per chunk, before
  (main 7335937, at 500 / 1,000 chunks) and after (the same at 500 to 4,000 chunks):

  | | before | after |
  |---|---|---|
  | m4, Elixir path | 139,293 / 278,531 | 839 to 845 |
  | m4, kernels | 139,206 / 278,444 | 757 |
  | lttb, Elixir path | 156,694 / 316,424 | 919 to 922 |
  | lttb, kernels | 156,583 / 316,313 | 805 to 811 |
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Operations, Table}
  alias Macaw.Data.Operations.Step
  alias Macaw.Data.Test.{Storage, Work}

  @registry Operations.registry()
  @epoch ~U[1970-01-01 00:00:00.000000Z]
  # A chunk's budget: the most measured, about 920, and a margin.
  @per_chunk 1_200

  # `n` one-row chunks of a time column, about 30 % of y missing (#476's fuzz seed's shape).
  defp one_row_chunks(n) do
    xs = for i <- 0..(n - 1), do: DateTime.add(@epoch, i * 7_919_311, :microsecond)
    ys = for i <- 1..n, do: if(rem(i * 7, 10) < 3, do: nil, else: i * 1.0)
    [{"t", :time, xs}, {"v", :number, ys}] |> Table.new!() |> Storage.chunked(1)
  end

  defp cost(node, n, native) do
    {:ok, [checked]} = Operations.validate(@registry, [node], %{})
    module = Map.fetch!(@registry.transforms, node.op)
    table = one_row_chunks(n)
    Work.reductions(fn -> Step.run!(module, checked, table, %{}) end, native: native)
  end

  @tag verifies: "operations-ladder-merge"
  test "m4 and lttb over thousands of one-row chunks with gaps cost a budget a chunk" do
    for node <- [
          %{op: "m4", fields: ["t", "v"], width: 1},
          %{op: "lttb", fields: ["t", "v"], n: 10}
        ],
        native <- [:elixir, :normal_schedulers] do
      {small, _} = cost(node, 500, native)
      {large, out} = cost(node, 2_000, native)
      label = "#{node.op} #{native}: 500 chunks #{small}, 2,000 chunks #{large}"

      assert large <= 2_000 * @per_chunk, label
      assert large <= 4.8 * small, label
      assert Table.size(out) > 0
    end
  end
end
