defmodule Macaw.Data.OpenDigestCostTest do
  @moduledoc """
  What a one-row increment costs as the open chunk fills (macaw_data#377, spec/01
  §1.1.4): the holder keeps the open chunk's digest contexts and a text column's held
  offsets are kept as they lie, so the increment hashes and joins its own row, and its
  cost does not grow with the rows the open chunk holds. Measured on the Elixir path,
  which CI's test-elixir job runs.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Source.Push
  alias Macaw.Data.Test.Work

  # A 1-row drain with 2,000, 4,000, 6,000 and 8,000 rows in the open chunk: measured
  # 2026-11-18 at 2,578, 2,876, 3,172 and 3,470 reductions (24,344, 34,986, 62,193 and
  # 85,397 before macaw_data#377, its digest hashing every held row and its text column's
  # offsets moved).
  @budget 10_000
  @growth_budget 2_000

  defp schema,
    do:
      Schema.new!(%{
        "t" => %{type: :number, window: true},
        "id" => %{type: :number, identity: true},
        "v" => %{type: :number},
        "host" => %{type: :text}
      })

  defp row(i), do: %{"t" => i, "id" => i, "v" => i / 4, "host" => "host-#{i}"}
  defp describe(_name), do: {:error, :pushed}

  defp received(push, rows) do
    d = Delivery.new!(rows, schema: Schema.version(schema()), served: [resolution: 1])
    {:ok, push} = Push.receive(push, Push.increment_message(push.ref, Push.position(push) + 1, d))
    push
  end

  # The holding with `fill` rows in its open chunk, after one 1-row drain.
  defp holding(fill) do
    n = 2 * 8_192 + fill - 1
    ref = make_ref()
    v = Schema.version(schema())

    snap =
      Delivery.new!(Enum.map(0..(n - 1), &row/1), schema: v, served: [position: 0, resolution: 1])

    {:ok, push} =
      Push.receive(Push.new!(:open, ref, chunk_span: 8_192), Push.schema_message(ref, schema()))

    {:ok, push} = Push.receive(push, Push.snapshot_message(ref, snap))
    push = push |> Push.drain(&describe/1) |> received([row(n)]) |> Push.drain(&describe/1)

    {_chunk, _first, open} =
      push |> Push.held() |> Map.fetch!(:rows) |> Table.chunks() |> List.last()

    assert open == fill
    {push, n + 1}
  end

  defp drain_work({push, next}) do
    push = received(push, [row(next)])

    {work, drained} =
      Work.reductions(fn -> Push.drain(push, &describe/1) end, native: :normal_schedulers)

    assert elem(Push.take_errors(drained), 0) == []
    work
  end

  @tag verifies: "open-digest-cost"
  @tag timeout: 300_000
  test "a one-row increment costs about the same at every fill of the open chunk" do
    works = for fill <- [2_000, 4_000, 6_000, 8_000], do: drain_work(holding(fill))
    assert Enum.all?(works, &(&1 < @budget)), "#{inspect(works)}"
    assert Enum.max(works) - Enum.min(works) < @growth_budget, "#{inspect(works)}"
  end
end
