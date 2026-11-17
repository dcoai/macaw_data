defmodule Macaw.Data.MonitorDueTest do
  @moduledoc """
  `Macaw.Data.Monitor.due/1` (spec/01 §6.3, macaw_data#321): when the monitor's next tick
  is due, read from the fields its loop reads. For generated monitors (pulled and pushing
  sources, failures and recoveries, pushes, refetches, budgets, requests the schema
  refuses and staleness) driven along generated clocks, a tick before the answer does
  nothing and a tick at it does something; an idle monitor's tick does nothing at any
  time. "Something" is a call to a source, or a change to what the monitor answers: its
  statuses, deliveries, errors, holdings or its next due tick.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Monitor, Schema}
  alias Macaw.Data.Test.Scripted

  @v1 Schema.new!(%{t: %{type: :number, window: true}, v: %{type: :number}})
  @now ~U[2026-11-01 00:00:00Z]

  defp rows(from, n), do: for(t <- from..(from + n - 1)//1, do: %{t: t, v: rem(t * 7, 11)})

  # -- generators -------------------------------------------------------------------------

  defp op do
    frequency([
      {6, map(integer(0..1_500), &{:tick, &1})},
      {2, map(tuple({member_of([:a, :b]), boolean()}), fn {s, on} -> {:fail, s, on} end)},
      {2, map(integer(1..4), &{:push, &1})},
      {1, constant(:refetch)},
      {1, map(member_of([3, 10, 40]), &{:budget, &1})},
      {1, constant(:refused)},
      {1, constant(:asked)}
    ])
  end

  defp case_gen do
    gen all(
          every <- integer(50..500),
          backoff <- integer(1..4),
          stale_after <- one_of([constant(nil), integer(100..2_000)]),
          a <- member_of([:pull, :push]),
          b <- member_of([nil, :pull, :push]),
          down <- member_of([[], [:a], [:b]]),
          ops <- list_of(op(), min_length: 1, max_length: 12)
        ) do
      %{
        opts: [
          every: every,
          backoff_max: every * Integer.pow(2, backoff),
          stale_after: stale_after
        ],
        kinds: Enum.reject([a: a, b: b], &(elem(&1, 1) == nil)),
        down: down,
        ops: ops
      }
    end
  end

  # -- the monitor, and what a tick does ----------------------------------------------------

  defp supports(:pull), do: [:window]
  defp supports(:push), do: [:window, :push]

  # One reader to each source, so every request move takes its pool with it.
  defp start(%{opts: opts, kinds: kinds, down: down}) do
    agents =
      Map.new(kinds, fn {name, kind} ->
        {source, agent} = Scripted.new(schema: @v1, supports: supports(kind), rows: rows(0, 20))
        if name in down, do: Scripted.set(agent, error: :down)
        {name, {source, agent, kind}}
      end)

    sources = Map.new(agents, fn {name, {source, _agent, _kind}} -> {name, source} end)
    readers = Map.new(agents, fn {name, _} -> {name, [source: name, ask: [budget: 10]]} end)
    {Monitor.new!(sources, readers, opts), agents}
  end

  defp observed(monitor) do
    {Monitor.status(monitor), Monitor.deliveries(monitor), Monitor.errors(monitor),
     Monitor.held(monitor), Monitor.due(monitor)}
  end

  # Whether a tick at `now` would do something: a call to a source, or a change to what
  # the monitor answers. The sources' state and the owner's mailbox are put back after.
  defp worked?(monitor, now, agents) do
    saved = for {_name, {_source, agent, _kind}} <- agents, do: {agent, Agent.get(agent, & &1)}
    before = observed(monitor)
    ticked = Monitor.tick!(monitor, now: now, at: @now)
    changed? = observed(ticked) != before

    called? =
      Enum.any?(saved, fn {agent, state} -> Agent.get(agent, & &1.calls) != state.calls end)

    Enum.each(saved, fn {agent, state} -> Agent.update(agent, fn _ -> state end) end)
    flush()
    changed? or called?
  end

  defp flush do
    receive do
      {:macaw_source, _ref, _message} -> flush()
    after
      0 -> :ok
    end
  end

  # The answer agrees with the loop: nothing before it, something at it; nothing ever
  # for an idle monitor. `now` is the owner's clock, never moved back.
  defp agrees(monitor, now, agents) do
    case Monitor.due(monitor) do
      :idle ->
        refute worked?(monitor, now + 1_000_000, agents), "idle, yet a tick does work"

      {:at, at} when at > now ->
        refute worked?(monitor, at - 1, agents), "due at #{at}, yet a tick at #{at - 1} works"
        assert worked?(monitor, at, agents), "due at #{at}, yet a tick then does nothing"

      {:at, at} ->
        assert worked?(monitor, now, agents), "due at once (#{at}), yet a tick does nothing"
    end
  end

  defp step(op, {monitor, now, agents}) do
    case op do
      {:tick, dt} ->
        monitor = Monitor.tick!(monitor, now: now + dt, at: @now)
        {Scripted.drain(monitor), now + dt, agents}

      {:fail, name, on} ->
        with {:ok, {_source, agent, _kind}} <- Map.fetch(agents, name),
             do: Scripted.set(agent, error: if(on, do: :down))

        {monitor, now, agents}

      {:push, n} ->
        {_source, agent, kind} = agents.a

        if kind == :push and Scripted.ref(agent) != nil do
          delivery = Delivery.new!(rows(100 + now, n), schema: Schema.version(@v1))
          :ok = Scripted.push(agent, self(), delivery)
          {Scripted.drain(monitor), now, agents}
        else
          {monitor, now, agents}
        end

      :refetch ->
        {Monitor.refetch(monitor), now, agents}

      {:budget, budget} ->
        {:ok, monitor} = Monitor.budget(monitor, %{a: budget})
        {monitor, now, agents}

      # A request the schema cannot answer (`latest` with no identity), and one it can.
      :refused ->
        {:ok, monitor} = Monitor.ask(monitor, %{a: [budget: 10, latest: true]})
        {monitor, now, agents}

      :asked ->
        {:ok, monitor} = Monitor.ask(monitor, %{a: [budget: 10]})
        {monitor, now, agents}
    end
  end

  @tag verifies: "monitor-due"
  property "due/1 agrees with when the loop next ticks, over generated monitors and clocks" do
    check all(c <- case_gen(), max_runs: 150) do
      {monitor, agents} = start(c)
      agrees(monitor, 0, agents)

      Enum.reduce(c.ops, {monitor, 0, agents}, fn op, acc ->
        {monitor, now, agents} = step(op, acc)
        agrees(monitor, now, agents)
        {monitor, now, agents}
      end)
    end
  end

  # macaw_data#339 (seed 597528): a refused request lets go of the holding, so the next
  # push waits behind a gap in a fresh merge; the fetch that would fill it fails, and the
  # increment held back is no drain's to apply. due/1 answered at once, yet a tick did
  # nothing: the pool is due at its fetch's retry.
  @tag verifies: "monitor-due"
  test "an increment held back on a gap is due at the fetch's retry, not at once" do
    c = %{
      opts: [every: 50, backoff_max: 100, stale_after: nil],
      kinds: [a: :push],
      down: [],
      ops:
        [{:tick, 0}, {:push, 1}, :refused, {:fail, :a, true}, {:tick, 0}, :asked] ++
          [{:push, 1}, {:tick, 89}]
    }

    {monitor, agents} = start(c)
    agrees(monitor, 0, agents)

    {monitor, now, _agents} =
      Enum.reduce(c.ops, {monitor, 0, agents}, fn op, acc ->
        {monitor, now, agents} = step(op, acc)
        agrees(monitor, now, agents)
        {monitor, now, agents}
      end)

    # The fetch failed once at 89: retried `every:` later.
    assert Monitor.due(monitor) == {:at, now + 50}
  end

  @tag verifies: "monitor-due"
  test "a pulled pool is due at its poll, a failed source at its retry, a pushing pool idle" do
    {pull, _} = Scripted.new(schema: @v1, rows: rows(0, 5))
    monitor = Monitor.new!(%{a: pull}, %{a: [source: :a, ask: []]}, every: 300)
    assert {:at, at} = Monitor.due(monitor)
    # Due at once: a tick even at that millisecond fetches.
    assert Monitor.due(Monitor.tick!(monitor, now: at, at: @now)) == {:at, at + 300}
    assert Monitor.due(Monitor.tick!(monitor, now: 1_000, at: @now)) == {:at, 1_300}

    {down, agent} = Scripted.new(schema: @v1, rows: rows(0, 5), error: :down)
    monitor = Monitor.new!(%{a: down}, %{a: [source: :a, ask: []]}, every: 300)
    monitor = Monitor.tick!(monitor, now: 1_000, at: @now)
    assert Monitor.due(monitor) == {:at, 1_300}
    assert Monitor.due(Monitor.tick!(monitor, now: 1_300, at: @now)) == {:at, 1_900}
    Scripted.set(agent, error: nil)

    {push, _} = Scripted.new(schema: @v1, supports: [:window, :push], rows: rows(0, 5))
    monitor = Monitor.new!(%{a: push}, %{a: [source: :a, ask: []]}, stale_after: 5_000)
    monitor = monitor |> Monitor.tick!(now: 1_000, at: @now) |> Scripted.drain()
    assert Monitor.due(monitor) == {:at, 6_001}
    monitor = Monitor.new!(%{a: push}, %{a: [source: :a, ask: []]})
    monitor = monitor |> Monitor.tick!(now: 1_000, at: @now) |> Scripted.drain()
    assert Monitor.due(monitor) == :idle
  end
end
