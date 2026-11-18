defmodule Macaw.Data.Derived.EnginePulseAnswerTest do
  @moduledoc """
  A pulse answers what it ran and which outputs it changed, and a push costs what it names
  (spec/02 §8.2, macaw_data#365): `Engine.pulse/2`'s `ran` and `changed` are exactly what
  comparing `Engine.runs/1` and `Engine.outputs/1` before and after the pulse tells, and a
  push of one changed delivery costs the same on an engine reading 10 sources as on one
  reading 10,000.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false
  use ExUnitProperties

  @moduletag :capture_log

  alias Macaw.Data.{Delivery, Derived, Schema}
  alias Macaw.Data.Derived.{Engine, Functions}
  alias Macaw.Data.Test.Work

  defmodule Steps do
    use Macaw.Data.Derived.Functions

    # The sum of the inputs' `n` modulo 3, so an answer often does not change; a sum of 7
    # or more is a fault, so a source runs and changes nothing.
    defsource step(inputs) do
      sum =
        inputs |> Map.values() |> List.flatten() |> Enum.map(&(&1[:n] || &1["n"])) |> Enum.sum()

      if sum >= 7, do: raise(ArgumentError, "seven"), else: [%{n: rem(sum, 3)}]
    end

    defsource(one(_inputs), do: [%{n: 1}])
  end

  @n Schema.new!(%{n: %{type: :number}})
  @registry Functions.registry!([Steps])

  defp out, do: %{n: %{type: :number}}

  # -- the answer --------------------------------------------------------------------------

  # An engine of `k` derived sources, `d<i>` reading `t<i>` and some of `d0..d<i-1>`, then
  # pulses, each a push of some `t`s' values, keyed by atom or string.
  defp engine_and_pulses do
    gen all(
          k <- integer(1..8),
          reads <- fixed_list(for i <- 0..(k - 1), do: list_of(integer(0..max(i - 1, 0)))),
          pulses <-
            list_of(
              map(list_of(tuple({integer(0..(k - 1)), integer(0..3), boolean()})), fn values ->
                Map.new(values, fn {i, v, atom?} -> {i, {v, atom?}} end)
              end),
              min_length: 1,
              max_length: 6
            )
        ) do
      derived =
        for {inputs, i} <- Enum.with_index(reads), into: %{} do
          from =
            [{{:source, "t#{i}"}, nil}] ++
              for j <- Enum.uniq(inputs), j < i, do: {"d#{j}", nil}

          {["d#{i}"], Derived.new!(id: "d#{i}", from: from, schema: out(), function: :step)}
        end

      {:ok, engine} =
        Engine.new(derived,
          sources: for(i <- 0..(k - 1), do: "t#{i}"),
          functions: @registry,
          debounce: 0
        )

      {engine, pulses}
    end
  end

  defp key(i, true), do: String.to_atom("t#{i}")
  defp key(i, false), do: "t#{i}"

  defp pushed(engine, values, now) do
    deliveries =
      Map.new(values, fn {i, {v, atom?}} -> {key(i, atom?), Delivery.new!([%{n: v}])} end)

    schemas = Map.new(values, fn {i, {_v, atom?}} -> {key(i, atom?), @n} end)
    Engine.push(engine, deliveries, schemas, now)
  end

  # Ranks then paths: the order a pulse runs its sources in.
  defp in_rank_order(engine, paths), do: Enum.sort_by(paths, &{Map.fetch!(engine.ranks, &1), &1})

  @tag verifies: ["derived-engine-pulse-answer", "derived-engine-run"]
  property "a pulse answers the sources it ran and the outputs it changed, as before and after tell" do
    check all({engine, pulses} <- engine_and_pulses(), max_runs: 200) do
      Enum.reduce(Enum.with_index(pulses), engine, fn {values, now}, engine ->
        engine = pushed(engine, values, now)
        runs = Engine.runs(engine)
        outputs = Engine.outputs(engine)

        {pulsed, %{ran: ran, changed: changed}} = Engine.pulse(engine, now)

        ran_by_counts =
          for {path, n} <- Engine.runs(pulsed), n > Map.fetch!(runs, path), do: path

        changed_by_outputs =
          for {path, out} <- Engine.outputs(pulsed), Map.get(outputs, path) !== out, do: path

        assert ran == in_rank_order(engine, ran_by_counts)
        assert changed == in_rank_order(engine, changed_by_outputs)
        assert Enum.all?(changed, &(&1 in ran))
        assert Engine.run(engine, now) == pulsed
        pulsed
      end)
    end
  end

  @tag verifies: "derived-engine-pulse-answer"
  test "no pulse due answers nothing ran, and a source the push does not name keeps its delivery" do
    a = Derived.new!(id: :a, from: [{{:source, "a"}, nil}], schema: out(), function: :step)
    b = Derived.new!(id: :b, from: [{{:source, "b"}, nil}], schema: out(), function: :step)

    {:ok, engine} =
      Engine.new(%{["a"] => a, ["b"] => b},
        sources: ["a", "b"],
        functions: @registry,
        debounce: 0
      )

    assert {^engine, %{ran: [], changed: []}} = Engine.pulse(engine, 0)

    rows = fn v -> Delivery.new!([%{n: v}]) end

    {engine, answer} =
      engine
      |> Engine.push(%{a: rows.(1), b: rows.(2)}, %{a: @n, b: @n}, 0)
      |> Engine.pulse(0)

    assert answer == %{ran: [["a"], ["b"]], changed: [["a"], ["b"]]}

    # `b` is not named: it keeps its delivery, and only `a`'s readers run. `a`'s answer
    # is 4 modulo 3, its last one, so it ran and changed nothing.
    {engine, answer} = engine |> Engine.push(%{"a" => rows.(4)}, %{}, 1) |> Engine.pulse(1)
    assert answer == %{ran: [["a"]], changed: []}
    assert Engine.status(engine) == %{["a"] => :live, ["b"] => :live}

    # A source no derived source reads, and a key that is not a name, are not read.
    pushed = Engine.push(engine, %{"c" => rows.(1), nil => rows.(1)}, %{"c" => @n}, 2)
    assert pushed == engine
  end

  # -- the cost of a push ------------------------------------------------------------------

  # Reductions for a push of one changed delivery, `a`'s, on engines reading 10 and 10,000
  # sources, each read by a derived source of its own, every source delivered once.
  # Measured 2026-11-18 on the Elixir path: 1,074 and 1,074 reductions, 0.004 and 0.004 ms
  # (4,129 and 3,042,709, 0.03 and 9.1 ms, walking every source read before
  # macaw_data#365, each looked up by its spelling in the push's map).
  @push_budget 3_000
  # How much more the push may cost on 10,000 sources than on 10: measured 0 (3,038,580
  # before).
  @growth_budget 200

  defp all_delivered(n) do
    names = ["a" | for(i <- 1..(n - 1)//1, do: "s#{i}")]

    derived =
      Map.new(names, fn name ->
        {[name],
         Derived.new!(id: name, from: [{{:source, name}, nil}], schema: out(), function: :one)}
      end)

    {:ok, engine} = Engine.new(derived, sources: names, functions: @registry, debounce: 0)

    deliveries = Map.new(names, &{&1, Delivery.new!([%{n: 1}])})
    schemas = Map.new(names, &{&1, @n})
    engine |> Engine.push(deliveries, schemas, 0) |> Engine.run(0)
  end

  defp push_work(engine) do
    changed = %{"a" => Delivery.new!([%{n: 2}])}
    Work.reductions(fn -> Engine.push(engine, changed, %{"a" => @n}, 1) end)
  end

  @tag verifies: "derived-engine-push-cost"
  @tag timeout: 120_000
  test "a push of one changed delivery costs the same reading 10 sources as reading 10,000" do
    {small, _pushed} = push_work(all_delivered(10))
    {large, pushed} = push_work(all_delivered(10_000))

    assert large < @push_budget, "a push of one delivery on 10,000 sources: #{large}"
    assert large - small < @growth_budget, "#{small} to #{large}"

    # It marked `a`'s reader alone, which ran once more.
    ran = Engine.runs(Engine.run(pushed, 1))
    assert ran[["a"]] == 2
    assert ran |> Map.values() |> Enum.sum() == map_size(ran) + 1
  end
end
