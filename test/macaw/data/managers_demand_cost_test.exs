defmodule Macaw.Data.ManagersDemandCostTest do
  @moduledoc """
  What a subscription costs (macaw_data#401, spec/01 §6.4.1): subscribing, moving and
  unsubscribing a one-slot window touch only the segments it covers, so beside 10,000
  subscriptions each costs a small multiple of the same beside 10, logarithmic in the
  subscriptions, and less than one step a subscription would.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.Source.Subscriptions
  alias Macaw.Data.Test.Work

  # Measured 2026-11-19: beside 10 subscriptions a subscribe 172 reductions, a move 337
  # and an unsubscribe 152; beside 10,000, 299, 555 and 251.
  @ratio 3
  @linear 2_000

  # `n` subscriptions of one slot each, spread over 4·n slots, so most stand alone.
  defp subscriptions(n) do
    {:ok, subs} = Subscriptions.new(type: :number, span: 10)

    Enum.reduce(1..n, subs, fn i, subs ->
      at = :erlang.phash2(i, 4 * n) * 10
      {:ok, subs, _} = Subscriptions.subscribe(subs, {:r, i}, [at, at + 5], nil)
      subs
    end)
  end

  defp costs(n) do
    subs = subscriptions(n)
    at = 2 * n * 10 + 3

    {subscribe, {:ok, subscribed, _}} =
      Work.reductions(fn -> Subscriptions.subscribe(subs, :new, [at, at + 4], nil) end)

    {move, {:ok, moved, _}} =
      Work.reductions(fn -> Subscriptions.move(subscribed, :new, [at + 30, at + 34], nil) end)

    {unsubscribe, {:ok, _, _}} =
      Work.reductions(fn -> Subscriptions.unsubscribe(moved, :new) end)

    %{subscribe: subscribe, move: move, unsubscribe: unsubscribe}
  end

  @tag verifies: "managers-demand-cost"
  @tag timeout: 300_000
  test "subscribe, move and unsubscribe beside 10,000 subscriptions cost a small multiple of beside 10" do
    small = costs(10)
    large = costs(10_000)

    for op <- [:subscribe, :move, :unsubscribe] do
      assert large[op] < @ratio * small[op],
             "#{op}: #{large[op]} beside 10,000, #{small[op]} beside 10"

      assert large[op] < @linear, "#{op}: #{large[op]} beside 10,000"
    end
  end
end
