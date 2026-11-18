defmodule Macaw.Data.PushLimitDrainCostTest do
  @moduledoc """
  What a drain costs a holding at its limit (macaw_data#381, spec/01 §1.1.1, §4): every
  drain trims the oldest rows, leaving the first chunk a view, and the next drain makes
  that view whole by cutting its columns where they lie, never by reading and packing its
  rows. Measured on the Elixir path, which CI's test-elixir job runs, and the path this
  takes either way.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Source.Push
  alias Macaw.Data.Test.Work

  @n 50_000
  @t0 ~U[2026-01-01 00:00:00Z]

  # Reductions for each of 10 successive 1-row drains into an unordered holding of 50,000
  # rows: measured 2026-11-18 at 136,155 at its limit, against 48,095 below it (956,202 at
  # the limit before macaw_data#381, the edge chunk's 8,191 rows read and packed again),
  # the rest the cut chunk's digest.
  @at_limit_budget 200_000
  @over_below_budget 120_000

  defp schema,
    do:
      Schema.new!(%{
        "t" => %{type: :time, window: false},
        "id" => %{type: :number, identity: true},
        "v" => %{type: :number},
        "host" => %{type: :text}
      })

  defp row(i), do: %{"t" => DateTime.add(@t0, i), "id" => i, "v" => i / 4, "host" => "host-#{i}"}

  defp describe(_name), do: {:error, :pushed}

  defp holding(limit) do
    ref = make_ref()
    version = Schema.version(schema())

    snapshot =
      Delivery.new!(Enum.map(0..(@n - 1), &row/1),
        schema: version,
        served: [position: 0, resolution: 1]
      )

    {:ok, push} =
      Push.receive(Push.new!(:limit, ref, limit: limit), Push.schema_message(ref, schema()))

    {:ok, push} = Push.receive(push, Push.snapshot_message(ref, snapshot))
    Push.drain(push, &describe/1)
  end

  defp received(push, i) do
    increment = Delivery.new!([row(i)], schema: Schema.version(schema()), served: [resolution: 1])
    message = Push.increment_message(push.ref, Push.position(push) + 1, increment)
    {:ok, push} = Push.receive(push, message)
    push
  end

  # Each of 10 successive drains' reductions, and the holding after them.
  defp drains(push) do
    Enum.map_reduce(0..9, push, fn k, push ->
      push = received(push, @n + k)

      {work, drained} =
        Work.reductions(fn -> Push.drain(push, &describe/1) end, native: :normal_schedulers)

      assert Push.take_errors(drained) |> elem(0) == []
      {work, drained}
    end)
  end

  @tag verifies: "push-limit-drain-cost"
  @tag timeout: 300_000
  test "a holding at its limit drains a row at about what a holding below it does" do
    {below, _push} = drains(holding(10 * @n))
    {at, capped} = drains(holding(@n))

    assert Table.size(Push.held(capped).rows) == @n
    [{_chunk, first, _count} | _] = Table.chunks(Push.held(capped).rows)
    assert first > 0

    over = for w <- at, w >= @at_limit_budget, do: w
    assert over == [], "at the limit: #{inspect(at)}"

    assert Enum.max(at) - Enum.max(below) < @over_below_budget,
           "below #{inspect(below)}, at #{inspect(at)}"
  end
end
