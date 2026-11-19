defmodule Macaw.Data.PushCoalesceCostTest do
  @moduledoc """
  What 1,000 buffered one-row increments cost in one drain (macaw_data#375, spec/01 §4.1):
  they are judged one by one and applied as one change, so the drain costs about one
  1,000-row increment and each increment's own judging, not 1,000 merges into the holding.
  Measured on the Elixir path, which CI's test-elixir job runs.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Delivery, Schema}
  alias Macaw.Data.Source.Push
  alias Macaw.Data.Test.Work

  @t0 ~U[2026-01-01 00:00:00Z]

  # Measured 2026-11-19: 1,000 one-row increments in one drain 736,703 reductions, one
  # 1,000-row increment 253,273 (3,948,632 before macaw_data#375, each increment merged by
  # itself). What the run adds is each increment read by name and judged.
  @ratio_budget 4

  defp schema,
    do:
      Schema.new!(%{
        "t" => %{type: :time, window: true},
        "id" => %{type: :number, identity: true},
        "v" => %{type: :number},
        "host" => %{type: :text}
      })

  defp row(i), do: %{"t" => DateTime.add(@t0, i), "id" => i, "v" => i / 4, "host" => "host-#{i}"}
  defp describe(_name), do: {:error, :pushed}

  defp delivery(rows),
    do: Delivery.new!(rows, schema: Schema.version(schema()), served: [resolution: 1])

  defp holding do
    ref = make_ref()

    snap =
      Delivery.new!(Enum.map(0..49_999, &row/1),
        schema: Schema.version(schema()),
        served: [position: 0, resolution: 1]
      )

    {:ok, push} = Push.receive(Push.new!(:c, ref), Push.schema_message(ref, schema()))
    {:ok, push} = Push.receive(push, Push.snapshot_message(ref, snap))
    push = Push.drain(push, &describe/1)
    {:ok, push} = Push.receive(push, Push.increment_message(ref, 1, delivery([row(50_000)])))
    Push.drain(push, &describe/1)
  end

  defp work(push) do
    {work, drained} =
      Work.reductions(fn -> Push.drain(push, &describe/1) end, native: :normal_schedulers)

    assert elem(Push.take_errors(drained), 0) == []
    work
  end

  @tag verifies: "push-run-cost"
  @tag timeout: 300_000
  test "1,000 buffered one-row increments cost about one 1,000-row increment" do
    push = holding()

    buffered =
      Enum.reduce(1..1_000, push, fn k, p ->
        {:ok, p} =
          Push.receive(p, Push.increment_message(p.ref, 1 + k, delivery([row(50_000 + k)])))

        p
      end)

    {:ok, one} =
      Push.receive(
        push,
        Push.increment_message(push.ref, 2, delivery(Enum.map(50_001..51_000, &row/1)))
      )

    many = work(buffered)
    single = work(one)
    assert many < @ratio_budget * single, "1,000 increments #{many}, one of 1,000 rows #{single}"
  end
end
