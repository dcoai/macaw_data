defmodule Macaw.Data.LinearAccumulationCostTest do
  @moduledoc """
  What a burst of faults and a batch of entities cost (macaw_data#344, spec/01 §4,
  spec/02 §1.3): each fault a drain records, in one increment or across many, and each
  entity's answer a `per` batch joins, is added once, so the work and the words grow with
  their number, never with its square. What is recorded is unchanged: the same faults, in
  the same order, and the same joined rows.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Delivery, Derived, Schema}
  alias Macaw.Data.Source.Push
  alias Macaw.Data.Test.Work

  # How much more a fault or an entity may cost at 4,000 than at 500, in reductions and in
  # words. Measured 2026-11-18, at 500 and 4,000:
  # - one increment retracting n identities never held: 87 and 86 reductions a fault, 121
  #   and 120 words (91 and 119, 575 and 4,074 before macaw_data#344);
  # - n increments, each retracting one: 623 and 623 reductions, 747 and 747 words (640
  #   and 888, 1,136 and 4,637 before);
  # - a `per` batch of n entities of one row each: 94 and 92 reductions an entity, 150 and
  #   159 words (96 and 123, 643 and 4,152 before).
  @growth 1.15

  @schema Schema.new!(%{"id" => %{type: :number, identity: true}, "v" => %{type: :number}})
  @types %{"id" => :number, "v" => :number}

  defp describe(_name), do: {:error, :pushed}

  defp retracting(ids),
    do:
      Delivery.new!([],
        types: @types,
        schema: Schema.version(@schema),
        retracted: Enum.map(ids, &%{"id" => &1, "v" => 0})
      )

  # A holding of ten rows, and an increment for each list of identities in `retractions`
  # received, not drained: each retracting those identities, none of them held.
  defp received(retractions) do
    ref = make_ref()
    rows = for id <- 0..9, do: %{"id" => id, "v" => id}

    snapshot =
      Delivery.new!(rows, types: @types, schema: Schema.version(@schema), served: [position: 0])

    {:ok, push} = Push.receive(Push.new!(:board, ref), Push.schema_message(ref, @schema))
    push = push |> Push.snapshot(snapshot) |> Push.drain(&describe/1)

    retractions
    |> Enum.with_index(1)
    |> Enum.reduce(push, fn {ids, seq}, push ->
      message = Push.increment_message(ref, seq, retracting(ids))
      {:ok, push} = Push.receive(push, message)
      push
    end)
  end

  defp unheld(ids), do: Enum.map(ids, &{:retract, :not_held, %{"id" => &1, "v" => 0}})

  # The reductions and words of the drain, each a fault, its errors the ones expected, in
  # order: past the 1,000 a push holds, the newest 1,000 after how many were dropped
  # (macaw_data#364).
  defp per_fault(retractions) do
    push = received(retractions)
    drain = fn -> Push.drain(push, &describe/1) end
    {work, drained} = Work.reductions(drain, native: :normal_schedulers)
    {words, _drained} = Work.words(drain, native: :normal_schedulers)

    faults = retractions |> Enum.concat() |> unheld()
    assert {errors, _push} = Push.take_errors(drained)
    assert errors == held(faults)
    {work / length(faults), words / length(faults)}
  end

  defp held(faults) when length(faults) <= 1_000, do: faults
  defp held(faults), do: [{:dropped, length(faults) - 1_000} | Enum.take(faults, -1_000)]

  defp linear!({few_work, few_words}, {work, words}, what) do
    assert work < few_work * @growth, "#{what}, reductions: #{few_work} to #{work}"
    assert words < few_words * @growth, "#{what}, words: #{few_words} to #{words}"
  end

  @tag verifies: "push-fault-cost"
  test "a drain's faults cost the same each, in one increment or in many" do
    one = fn n -> per_fault([Enum.to_list(100..(99 + n))]) end
    many = fn n -> per_fault(for id <- 100..(99 + n), do: [id]) end

    linear!(one.(500), one.(4_000), "one increment, a fault")
    linear!(many.(500), many.(4_000), "an increment each, a fault")
  end

  @tag verifies: "push-fault-cost"
  test "errors held untaken come first, then each drain's in order" do
    push = Push.drain(received([[100, 101], [102]]), &describe/1)
    {:ok, push} = Push.receive(push, Push.increment_message(push.ref, 3, retracting([103])))
    {:ok, push} = Push.receive(push, Push.increment_message(push.ref, 5, retracting([104])))
    push = Push.drain(push, &describe/1)

    assert {errors, _push} = Push.take_errors(push)
    assert errors == unheld([100, 101, 102, 103]) ++ [{:gap, 4, 4}]
  end

  # -- a per batch (spec/02 §1.3) ---------------------------------------------------------

  @hosts Schema.new!(%{host: %{type: :category, identity: true}, cpu: %{type: :number}})

  defp per_source do
    Derived.new!(
      id: :peak,
      from: [hosts: nil],
      per: :identity,
      schema: %{host: %{type: :category, identity: true}, peak: %{type: :number}},
      function: :peak
    )
  end

  # The reductions and words of a batch of `n` entities, each an entity, its rows joined
  # in the entities' order.
  defp per_entity(n) do
    rows = for i <- 1..n, do: %{host: "h#{i}", cpu: i}
    inputs = [%{name: "hosts", rows: rows, schema: @hosts}]
    batch = fn -> Derived.per(per_source(), inputs, fn [row] -> %{peak: row.cpu} end) end
    {work, {:ok, joined}} = Work.reductions(batch)
    {words, _joined} = Work.words(batch)

    assert joined == for(i <- 1..n, do: %{"host" => "h#{i}", "peak" => i})
    {work / n, words / n}
  end

  @tag verifies: "derived-per-cost"
  test "a per batch joins its entities' answers at the same cost each" do
    linear!(per_entity(500), per_entity(4_000), "an entity")
  end
end
