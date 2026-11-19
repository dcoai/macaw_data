defmodule Macaw.Data.ManagersHoldingCostTest do
  @moduledoc """
  What the manager adds to a change (macaw_data#404, spec/01 §6.4.3): beyond the holding's
  own drain, a one-row increment costs it the same at 1,000 chunks as at 32; a subscribe's
  demand change the same; and a publish one walk of the held chunks. (The holding's own
  drain grows with its chunks, macaw_data#407.)
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Delivery, Schema}
  alias Macaw.Data.Schema.Cache
  alias Macaw.Data.Source.{Description, Manager, Push}
  alias Macaw.Data.Test.Work

  # Measured 2026-11-19: beyond the holding's drain the manager's 235 reductions at 32
  # chunks and 252 at 1,000; a subscribe 161 at both; a publish 922 and 18,362, about 18 a
  # chunk.
  @drain_beyond 1_000
  @per_chunk 25
  @publish_floor 2_000

  defp schema,
    do:
      Schema.new!(%{
        "t" => %{type: :number, window: true},
        "id" => %{type: :number, identity: true},
        "v" => %{type: :number}
      })

  defp delivery(rows, served),
    do: Delivery.new!(rows, schema: Schema.version(schema()), served: served)

  defp describe(_name), do: {:error, :pushed}

  defp snapshot(n),
    do:
      delivery(for(t <- 0..(n * 10 - 1), do: %{"t" => t, "id" => t, "v" => 1}),
        position: 0,
        resolution: 1
      )

  defp one(n), do: delivery([%{"t" => n * 10 - 1, "id" => -1, "v" => 2}], resolution: 1)

  defp manager(n) do
    ref = make_ref()
    desc = Description.new!(schema: schema(), supports: [:push, :window], chunk_span: 10)
    {:ok, m} = Manager.new(:svc, desc, resolution: 1, ref: ref)
    {:ok, m} = Manager.receive(m, Push.schema_message(ref, schema()))
    {:ok, m} = Manager.receive(m, Push.snapshot_message(ref, snapshot(n)))
    {:ok, m} = Manager.subscribe(m, :early, [0, 50], nil)
    {:ok, m} = Manager.subscribe(m, :late, [n * 10 - 40, nil], nil)
    {_pub, m} = m |> Manager.drain(&describe/1) |> Manager.take()
    {:ok, m} = Manager.receive(m, Push.increment_message(ref, 1, one(n)))
    {m, ref}
  end

  defp push(n) do
    ref = make_ref()
    {:ok, p} = Push.new(:svc, ref, chunk_span: 10, cache: Cache.put(%Cache{}, :svc, schema()))
    {:ok, p} = Push.receive(p, Push.snapshot_message(ref, snapshot(n)))
    p = Push.drain(p, &describe/1)
    {:ok, p} = Push.receive(p, Push.increment_message(ref, 1, one(n)))
    p
  end

  defp costs(n) do
    {m, _ref} = manager(n)
    {drain, drained} = Work.reductions(fn -> Manager.drain(m, &describe/1) end)
    {holding, _} = Work.reductions(fn -> Push.drain(push(n), &describe/1) end)
    {publish, {pub, _}} = Work.reductions(fn -> Manager.take(drained) end)

    {subscribe, {:ok, _}} =
      Work.reductions(fn -> Manager.subscribe(drained, :new, [100, 105], nil) end)

    assert length(pub.put) == 1 and pub.readers == [:late]
    %{beyond: drain - holding, publish: publish, subscribe: subscribe}
  end

  @tag verifies: "managers-holding-cost"
  @tag timeout: 300_000
  test "beyond its holding's drain the manager's work is the same at 1,000 chunks as at 32, and a publish walks the chunks once" do
    small = costs(32)
    large = costs(1_000)

    for c <- [small, large] do
      assert c.beyond < @drain_beyond, "beyond the holding's drain: #{c.beyond}"
    end

    assert large.subscribe <= small.subscribe + 50,
           "subscribe #{small.subscribe}, #{large.subscribe}"

    assert large.publish < @publish_floor + @per_chunk * 1_000,
           "publish at 1,000: #{large.publish}"

    assert small.publish < @publish_floor + @per_chunk * 32, "publish at 32: #{small.publish}"
  end
end
