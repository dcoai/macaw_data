defmodule Macaw.Data.Derived.EngineMarkedPulseTest do
  @moduledoc """
  A pulse walks only the marked sources (spec/02 §8.2, macaw_data#346): it runs the same
  sources, in the same order, with the same answers, as the walk of every derived source
  it replaced (`Macaw.Data.Test.WalkedPulse`), and a pulse that marks one source costs the
  same on an engine of 10 derived sources as on one of 10,000.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  # The order a pulse runs its sources is told to this process by a registered name.
  use ExUnit.Case, async: false
  use ExUnitProperties

  @moduletag :capture_log

  alias Macaw.Data.{Delivery, Derived, Schema}
  alias Macaw.Data.Derived.{Engine, Functions}
  alias Macaw.Data.Test.{WalkedPulse, Work}

  @recorder :engine_marked_pulse_test

  defmodule Steps do
    use Macaw.Data.Derived.Functions

    # The source `d<i>` reads the source `t<i>`, so it knows itself by it: it tells the
    # test it ran, then answers the sum of its inputs' `n` modulo 3, so an answer often
    # does not change; a sum of 7 or more is a fault, so a pulse stops there too.
    defsource step(inputs) do
      ["t" <> i] = for "t" <> _ = key <- Map.keys(inputs), do: key
      send(:engine_marked_pulse_test, {:ran, ["d" <> i]})

      sum =
        inputs |> Map.values() |> List.flatten() |> Enum.map(&(&1[:n] || &1["n"])) |> Enum.sum()

      if sum >= 7, do: raise(ArgumentError, "seven"), else: [%{n: rem(sum, 3)}]
    end

    defsource(one(_inputs), do: [%{n: 1}])
  end

  @n Schema.new!(%{n: %{type: :number}})
  @registry Functions.registry!([Steps])

  defp out, do: %{n: %{type: :number}}

  # -- the same pulse as the walk ----------------------------------------------------------

  # An engine of `k` derived sources, `d<i>` reading `t<i>` and some of `d0..d<i-1>`, then
  # pulses, each a push of some `t`s' values.
  defp engine_and_pulses do
    gen all(
          k <- integer(1..8),
          reads <- fixed_list(for i <- 0..(k - 1), do: list_of(integer(0..max(i - 1, 0)))),
          pulses <-
            list_of(map(list_of(tuple({integer(0..(k - 1)), integer(0..3)})), &Map.new/1),
              min_length: 1,
              max_length: 5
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

  defp pushed(engine, values, now) do
    deliveries = Map.new(values, fn {i, v} -> {"t#{i}", Delivery.new!([%{n: v}])} end)
    schemas = Map.new(values, fn {i, _v} -> {"t#{i}", @n} end)
    Engine.push(engine, deliveries, schemas, now)
  end

  defp told do
    receive do
      {:ran, path} -> [path | told()]
    after
      0 -> []
    end
  end

  @tag verifies: "derived-engine-pulse-cost"
  property "a pulse runs the walk's sources, in its order, with its answers" do
    Process.register(self(), @recorder)

    check all({engine, pulses} <- engine_and_pulses(), max_runs: 200) do
      Enum.reduce(Enum.with_index(pulses), {engine, engine}, fn {values, now}, {marked, walked} ->
        marked = marked |> pushed(values, now) |> Engine.run(now)
        ran = told()
        {walked, computed} = walked |> pushed(values, now) |> WalkedPulse.run(now)

        # Every source the walk computed called its function, in order, but one waiting
        # on an input; the pulse called the same functions in the same order, and the two
        # engines are one value: outputs, faults, runs, checks and marks.
        assert ran == told()
        assert ran == Enum.filter(computed, &(&1 in ran))
        assert marked == walked
        {marked, walked}
      end)
    end
  end

  # -- the cost of a pulse -----------------------------------------------------------------

  # Reductions for a pulse that marks one source, `a`, on engines of 10 and 10,000 derived
  # sources, the other sources reading `b`, every source answered once. Measured
  # 2026-11-18: 976 and 976, 0.040 and 0.046 ms (1,027 and 60,967, 0.056 and 0.81 ms,
  # walking every derived source before macaw_data#346).
  @pulse_budget 2_000
  # How much more the pulse may cost on 10,000 sources than on 10: measured 0 (59,940
  # before).
  @growth_budget 200

  defp one_marked(n) do
    derived =
      Map.new(
        [
          {["a"],
           Derived.new!(id: :a, from: [{{:source, "a"}, nil}], schema: out(), function: :one)}
        ] ++
          for(
            i <- 1..(n - 1)//1,
            do:
              {["d#{i}"],
               Derived.new!(
                 id: "d#{i}",
                 from: [{{:source, "b"}, nil}],
                 schema: out(),
                 function: :one
               )}
          )
      )

    {:ok, engine} =
      Engine.new(derived, sources: ["a", "b"], functions: @registry, debounce: 0)

    rows = fn v -> Delivery.new!([%{n: v}]) end

    engine =
      engine
      |> Engine.push(%{"a" => rows.(1), "b" => rows.(1)}, %{"a" => @n, "b" => @n}, 0)
      |> Engine.run(0)
      |> Engine.push(%{"a" => rows.(2), "b" => rows.(1)}, %{"a" => @n, "b" => @n}, 1)

    assert Engine.due(engine) == 1
    engine
  end

  defp pulse_work(engine) do
    {work, pulsed} = Work.reductions(fn -> Engine.run(engine, 1) end)
    assert Engine.runs(pulsed)[["a"]] == 2
    assert Engine.runs(pulsed) |> Map.values() |> Enum.sum() == map_size(Engine.runs(pulsed)) + 1
    work
  end

  @tag verifies: "derived-engine-pulse-cost"
  test "a pulse marking one source costs the same on 10 derived sources as on 10,000" do
    few = one_marked(10)
    many = one_marked(10_000)

    small = pulse_work(few)
    large = pulse_work(many)

    assert large < @pulse_budget, "a pulse of one mark on 10,000 sources: #{large}"
    assert large - small < @growth_budget, "#{small} to #{large}"
  end
end
