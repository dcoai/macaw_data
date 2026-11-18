defmodule Macaw.Data.PushRetractCostTest do
  @moduledoc """
  What one changed row costs a drain (spec/01 §4, macaw_data#324): the row retracted by
  its identity and inserted with its new value, as macaw_live's data move sends it. The
  retraction is found through the holding's identity index and the rows its identity
  columns hold it at, so the drain costs the change and the chunks it rewrites, never a
  scan of the rows held.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Source.Push
  alias Macaw.Data.Test.Work

  # One changed row of macaw_live's reference board (identity `id`, three number columns),
  # its chunk in the middle of the holding. Measured 32,548 at 2,500 rows and 84,044 at
  # 250,000 (464,533 and 19,153,331 by the scan before macaw_data#324, about 76 reductions
  # a held row). The difference is the two chunks the change rewrites, one 2,500-row chunk
  # twice against a full chunk and the 4,240-row last one: each is hashed again, which
  # costs its rows (spec/01 §1.1.2).
  @board_budget 40_000
  @large_budget 100_000
  # Holdings whose chunks hold the same rows, 28,816 rows and 250,000, differ only in how
  # many chunks there are: measured 83,394 and 84,044.
  @size_budget 2_000

  @schema Schema.new!(%{
            "id" => %{type: :number, identity: true},
            "x" => %{type: :number},
            "y" => %{type: :number},
            "v" => %{type: :number}
          })

  @types %{"id" => :number, "x" => :number, "y" => :number, "v" => :number}

  defp describe(_name), do: {:error, :pushed}

  # A board of `n` items held, one item already moved, and an increment moving item `id`
  # received, not drained. The first drain that retracts builds the holding's index, once
  # (macaw_data#373), so the one counted is a later one.
  defp board(n, id) do
    ids = Enum.to_list(0..(n - 1))

    table =
      Table.new!([
        {"id", :number, ids},
        {"x", :number, Enum.map(ids, &rem(&1, 50))},
        {"y", :number, Enum.map(ids, &div(&1, 50))},
        {"v", :number, List.duplicate(0, n)}
      ])

    snapshot =
      Delivery.new!(table, types: @types, schema: Schema.version(@schema), served: [position: 1])

    ref = make_ref()
    # A limit past every board, so no row is dropped for it.
    push = Push.new!(:board, ref, limit: 1_000_000)
    {:ok, push} = Push.receive(push, Push.schema_message(ref, @schema))
    push = push |> Push.snapshot(snapshot) |> Push.drain(&describe/1)
    {:ok, push} = Push.receive(push, Push.increment_message(ref, 2, moved(0)))
    push = Push.drain(push, &describe/1)
    {:ok, push} = Push.receive(push, Push.increment_message(ref, 3, moved(id)))
    push
  end

  defp moved(id),
    do:
      Delivery.new!([%{"id" => id, "x" => rem(id, 50), "y" => div(id, 50), "v" => 7}],
        types: @types,
        schema: Schema.version(@schema),
        retracted: [%{"id" => id}]
      )

  defp drain_work(push) do
    {work, drained} =
      Work.reductions(fn -> Push.drain(push, &describe/1) end, native: :normal_schedulers)

    assert {[], drained} = Push.take_errors(drained)
    assert Push.drained(drained) == 1
    work
  end

  @tag verifies: "push-retract-cost"
  @tag timeout: 300_000
  test "one changed row costs the same at 2,500 and 250,000 rows but for the chunks it rewrites" do
    small = drain_work(board(2_500, 1_250))
    same_fill = drain_work(board(28_816, 14_000))
    large = drain_work(board(250_000, 125_000))

    assert small < @board_budget, "one changed row of 2,500: #{small}"
    assert large < @large_budget, "one changed row of 250,000: #{large}"

    assert abs(large - same_fill) < @size_budget,
           "the same chunks at 28,816 and 250,000 rows: #{same_fill} and #{large}"
  end
end
