defmodule Macaw.Data.ManagersDemandTest do
  @moduledoc """
  Window subscriptions and their demand (dco-tek/macaw/macaw#108, macaw_data#401, spec/01
  §6.4.1): for generated sequences of subscribe, move, unsubscribe and `at`, the demand is
  the union of the live windows' slots and the changes emitted sum to it; `covering/2`,
  `count/2` and `pinned?/2` agree with a direct scan of every subscription.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  doctest Macaw.Data.Source.Demand
  doctest Macaw.Data.Source.Subscriptions

  alias Macaw.Data.Source.{Demand, Subscriptions}
  alias Macaw.Data.Table
  alias Macaw.Data.Table.Chunk

  # Slots are checked inside this universe; every generated window lies well within it, so
  # an open bound reaches its edge.
  @universe -2_000..2_000
  @t0 ~U[2026-01-01 00:00:00Z]
  @hour_us 3_600_000_000

  # -- the model ----------------------------------------------------------------------------

  defp points(ranges), do: ranges |> Enum.flat_map(&points_of/1) |> MapSet.new()

  defp points_of({lo, hi}) do
    first = if lo == nil, do: @universe.first, else: max(lo, @universe.first)
    last = if hi == nil, do: @universe.last, else: min(hi - 1, @universe.last)
    if first <= last, do: Enum.to_list(first..last), else: []
  end

  # The slots a number window meets, by a direct scan: slot k holds [k·span, (k + 1)·span).
  defp scan_slots(nil, _span), do: MapSet.new(@universe)

  defp scan_slots([from, to], span) do
    for k <- @universe,
        to == nil or k * span <= to,
        from == nil or (k + 1) * span > from,
        into: MapSet.new(),
        do: k
  end

  defp resolve({:last, span}, now), do: [now - span, now]
  defp resolve(window, _now), do: window

  defp disjoint_sorted?(ranges) do
    ranges
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.all?(fn [{_, hi}, {lo, _}] -> hi != nil and lo != nil and hi < lo end)
  end

  # -- generators ----------------------------------------------------------------------------

  defp bound, do: one_of([integer(-200..200), float(min: -200.0, max: 200.0), constant(nil)])

  defp window_gen do
    frequency([
      {6,
       bind({bound(), bound()}, fn
         {a, b} when is_number(a) and is_number(b) -> constant([min(a, b), max(a, b)])
         {a, b} -> constant([a, b])
       end)},
      {2, map(integer(0..120), &{:last, &1})},
      {1, constant(nil)}
    ])
  end

  defp op_gen do
    reader = integer(0..6)

    frequency([
      {4, map({reader, window_gen()}, fn {r, w} -> {:subscribe, r, w} end)},
      {3, map({reader, window_gen()}, fn {r, w} -> {:move, r, w} end)},
      {2, map(reader, &{:unsubscribe, &1})},
      {1, map(integer(-100..300), &{:at, &1})}
    ])
  end

  defp step(subs, {:subscribe, r, w}), do: Subscriptions.subscribe(subs, r, w, 100)
  defp step(subs, {:move, r, w}), do: Subscriptions.move(subs, r, w, nil)
  defp step(subs, {:unsubscribe, r}), do: Subscriptions.unsubscribe(subs, r)
  defp step(subs, {:at, now}), do: Subscriptions.at(subs, now)

  defp model(model, {:subscribe, r, w}, true), do: Map.put(model, r, w)
  defp model(model, {:subscribe, _r, _w}, false), do: model
  defp model(model, {:move, r, w}, true), do: Map.put(model, r, w)
  defp model(model, {:move, _r, _w}, false), do: model
  defp model(model, {:unsubscribe, r}, _ok), do: Map.delete(model, r)
  defp model(model, {:at, _now}, _ok), do: model

  # -- properties ------------------------------------------------------------------------------

  @tag verifies: ["managers-demand", "sources-managers-demand"]
  property "demand is the union of the live windows' slots, and the changes emitted sum to it" do
    check all(
            span <- one_of([integer(1..25), float(min: 0.5, max: 30.0)]),
            now <- integer(-100..300),
            ops <- list_of(op_gen(), max_length: 40)
          ) do
      {:ok, subs} = Subscriptions.new(type: :number, span: span, now: now)

      Enum.reduce(ops, {subs, %{}, MapSet.new(), now}, fn op, {subs, model, summed, now} ->
        before = points(Subscriptions.demand(subs))

        {subs, ok, change} =
          case step(subs, op) do
            {:ok, subs, change} -> {subs, true, change}
            {:error, _faults} -> {subs, false, %{needed: [], released: []}}
          end

        model = model(model, op, ok)
        now = with {:at, n} <- op, do: n, else: (_ -> now)
        demand = Subscriptions.demand(subs)
        needed = points(change.needed)
        released = points(change.released)

        # The demand is the union of every live window's slots, scanned directly.
        expected =
          model
          |> Enum.map(fn {_r, w} -> scan_slots(resolve(w, now), span) end)
          |> Enum.reduce(MapSet.new(), &MapSet.union/2)

        assert points(demand) == expected, "op #{inspect(op)} model #{inspect(model)}"
        assert disjoint_sorted?(demand)
        assert disjoint_sorted?(change.needed) and disjoint_sorted?(change.released)

        # Needed slots were not demanded; released ones were and are no longer.
        assert MapSet.disjoint?(needed, before)
        assert MapSet.subset?(released, before) and MapSet.disjoint?(released, expected)

        summed = summed |> MapSet.union(needed) |> MapSet.difference(released)
        assert summed == expected

        # Each reader's range is the slots its window meets.
        for {r, w} <- model do
          assert points([Subscriptions.range(subs, r)]) == scan_slots(resolve(w, now), span)
          assert Subscriptions.window(subs, r) == w
        end

        assert Enum.sort(Subscriptions.readers(subs)) == Enum.sort(Map.keys(model))
        {subs, model, summed, now}
      end)
    end
  end

  @tag verifies: ["managers-demand", "sources-managers-demand"]
  test "overlapping windows are one demanded range, needed once and released once" do
    {:ok, subs} = Subscriptions.new(type: :number, span: 10)
    {:ok, subs, c1} = Subscriptions.subscribe(subs, :a, [100, 110], nil)
    {:ok, subs, c2} = Subscriptions.subscribe(subs, :b, [105, 125], 50)
    {:ok, subs, c3} = Subscriptions.subscribe(subs, :c, [118, 135], nil)
    assert c1 == %{needed: [{10, 12}], released: []}
    assert c2 == %{needed: [{12, 13}], released: []}
    assert c3 == %{needed: [{13, 14}], released: []}
    assert Subscriptions.demand(subs) == [{10, 14}]
    assert Subscriptions.budget(subs, :b) == 50

    # A move adds before it removes: slots both cover are neither released nor needed.
    {:ok, subs, moved} = Subscriptions.move(subs, :a, [100, 145], nil)
    assert moved == %{needed: [{14, 15}], released: []}

    {:ok, subs, _} = Subscriptions.unsubscribe(subs, :b)
    {:ok, subs, _} = Subscriptions.unsubscribe(subs, :c)
    {:ok, subs, gone} = Subscriptions.unsubscribe(subs, :a)
    assert gone == %{needed: [], released: [{10, 15}]}
    assert Subscriptions.demand(subs) == []
    assert Subscriptions.unsubscribe(subs, :a) == {:ok, subs, %{needed: [], released: []}}
  end

  @tag verifies: ["managers-demand", "sources-managers-demand"]
  test "a sliding window moves with at/2, and a time window's slots are its spans' starts" do
    span = Duration.new!(hour: 1)
    {:ok, subs} = Subscriptions.new(type: :time, span: span, now: DateTime.add(@t0, 90, :minute))
    {:ok, subs, c} = Subscriptions.subscribe(subs, :live, {:last, Duration.new!(minute: 45)}, nil)
    base = div(DateTime.to_unix(@t0, :microsecond), @hour_us)
    assert c.needed == [{base, base + 2}]

    {:ok, subs, moved} = Subscriptions.at(subs, DateTime.add(@t0, 150, :minute))
    assert moved == %{needed: [{base + 2, base + 3}], released: [{base, base + 1}]}

    # A naive time and a date are slotted on the same instant scale.
    {:ok, subs, _} =
      Subscriptions.subscribe(subs, :day, [~D[2026-01-01], ~N[2026-01-01 00:30:00]], nil)

    assert Subscriptions.range(subs, :day) == {base, base + 1}
  end

  @tag verifies: ["managers-demand", "sources-managers-demand"]
  test "a source with no span is demanded whole" do
    for opts <- [[], [type: :point], [type: :number], [type: nil, span: nil]] do
      {:ok, subs} = Subscriptions.new(opts)
      {:ok, subs, c} = Subscriptions.subscribe(subs, :a, [1, 2], nil)
      assert c == %{needed: [{nil, nil}], released: []}
      {:ok, subs, c} = Subscriptions.subscribe(subs, :b, nil, nil)
      assert c == %{needed: [], released: []}
      assert Enum.sort(Subscriptions.covering(subs, 123)) == [:a, :b]
      {:ok, subs, _} = Subscriptions.unsubscribe(subs, :a)
      assert {:ok, _subs, %{released: [{nil, nil}]}} = Subscriptions.unsubscribe(subs, :b)
    end
  end

  @tag verifies: ["managers-demand", "sources-managers-demand"]
  test "bad windows, budgets, readers and options are each their fault, nothing changed" do
    assert Subscriptions.new(type: :time, span: 10, now: 3) ==
             {:error, [{[:span], {:type, :duration}}, {[:now], {:type, :time}}]}

    assert Subscriptions.new(type: :number, span: -1) == {:error, [{[:span], {:type, :number}}]}
    assert Subscriptions.new(type: :text) == {:error, [{[:type], {:type, :window_type}}]}
    assert Subscriptions.new(spin: 1) == {:error, [{[:spin], :unknown_key}]}

    {:ok, subs} = Subscriptions.new(type: :number, span: 10)

    assert Subscriptions.subscribe(subs, :a, [5, 1], 0) ==
             {:error, [{[:window], {:window, :inverted}}, {[:budget], {:type, :pos_integer}}]}

    assert Subscriptions.subscribe(subs, :a, [@t0, nil], nil) ==
             {:error, [{[:window], {:type, :number}}]}

    assert Subscriptions.subscribe(subs, :a, {:last, 5}, nil) ==
             {:error, [{[:window], :no_now}]}

    assert Subscriptions.subscribe(subs, :a, {:last, -5}, nil) ==
             {:error, [{[:window], {:type, :span}}]}

    assert Subscriptions.subscribe(subs, :a, :soon, nil) ==
             {:error, [{[:window], {:type, :window}}]}

    assert Subscriptions.move(subs, :a, [1, 2], nil) == {:error, [{[:reader], :unknown}]}
    {:ok, subs, _} = Subscriptions.subscribe(subs, :a, [1, 2], nil)
    assert Subscriptions.subscribe(subs, :a, [1, 2], nil) == {:error, [{[:reader], :subscribed}]}
    assert Subscriptions.at(subs, @t0) == {:error, [{[:now], {:type, :number}}]}
  end

  # -- covering ----------------------------------------------------------------------------

  defp meets?(nil, _start, _stop), do: true

  defp meets?([from, to], start, stop),
    do: (to == nil or start <= to) and (from == nil or stop > from)

  @tag verifies: ["managers-covering", "sources-managers-demand"]
  property "covering/2, count/2 and pinned?/2 agree with a direct scan of every subscription" do
    check all(
            span <- integer(1..25),
            windows <- list_of({integer(0..8), window_gen()}, max_length: 12),
            slots <- list_of(integer(-30..30), min_length: 1, max_length: 10)
          ) do
      {:ok, subs} = Subscriptions.new(type: :number, span: span, now: 50)

      {subs, model} =
        Enum.reduce(windows, {subs, %{}}, fn {r, w}, {subs, model} ->
          case Subscriptions.subscribe(subs, r, w, nil) do
            {:ok, subs, _} -> {subs, Map.put(model, r, resolve(w, 50))}
            {:error, _} -> {subs, model}
          end
        end)

      for k <- slots, given <- [k * span, {:s, 1, k * span}] do
        expected =
          for {r, w} <- model, meets?(w, k * span, (k + 1) * span), do: r

        assert Enum.sort(Subscriptions.covering(subs, given)) == Enum.sort(expected)
        assert Subscriptions.count(subs, given) == length(expected)
        assert Subscriptions.pinned?(subs, given) == (expected != [])
      end

      unplaced = for {r, nil} <- model, do: r
      assert Enum.sort(Subscriptions.covering(subs, nil)) == Enum.sort(unplaced)
      assert Subscriptions.pinned?(subs, {:s, 1, nil}) == (unplaced != [])
    end
  end

  @tag verifies: ["managers-covering", "sources-managers-demand"]
  test "a time source's chunks, by the ids its table gives them, are covered as their spans meet" do
    span = Duration.new!(hour: 1)
    times = for m <- [0, 30, 59, 60, 61, 125, 300], do: DateTime.add(@t0, m, :minute)

    {:ok, table} =
      Table.new([{"t", :time, times}],
        origin: %{source: :s, resolution: 1, window: "t", span: span}
      )

    ids = for {chunk, _, _} <- Table.chunks(table), do: Chunk.id(chunk)
    assert length(ids) == 4

    {:ok, subs} = Subscriptions.new(type: :time, span: span)

    {:ok, subs, _} =
      Subscriptions.subscribe(
        subs,
        :a,
        [DateTime.add(@t0, 59, :minute), @t0 |> DateTime.add(61, :minute)],
        nil
      )

    {:ok, subs, _} = Subscriptions.subscribe(subs, :b, [DateTime.add(@t0, 5, :hour), nil], nil)

    assert Enum.map(ids, &Subscriptions.covering(subs, &1)) == [[:a], [:a], [], [:b]]
  end

  @tag verifies: ["managers-covering", "sources-managers-demand"]
  test "start/2 is where a slot begins as a window value, and slot_index/2 of it is that slot" do
    {:ok, time} = Subscriptions.new(type: :time, span: Duration.new!(hour: 1))
    k = div(DateTime.to_unix(@t0, :microsecond), @hour_us) + 3
    assert DateTime.compare(Subscriptions.start(time, k), DateTime.add(@t0, 3, :hour)) == :eq
    assert Subscriptions.slot_index(time, Subscriptions.start(time, k)) == k
    assert Subscriptions.start(time, nil) == nil

    {:ok, number} = Subscriptions.new(type: :number, span: 2.5)
    assert Subscriptions.start(number, -4) == -10.0
    assert Subscriptions.slot_index(number, -10.0) == -4
    assert Subscriptions.slot_index(number, nil) == nil
  end

  # -- the aggregator alone ------------------------------------------------------------------

  @tag verifies: ["managers-demand", "sources-managers-demand"]
  test "Demand splits and joins only what a range touches, and merges equal neighbors" do
    d = Demand.new()
    {d, [{0, 10}]} = Demand.add(d, :a, {0, 10})
    {d, [{10, 15}]} = Demand.add(d, :b, {5, 15})
    {d, []} = Demand.add(d, :c, {2, 3})
    assert Demand.ranges(d) == [{0, 15}]
    assert Demand.readers_at(d, 2) |> Enum.sort() == [:a, :c]
    assert Demand.readers_at(d, 7) |> Enum.sort() == [:a, :b]
    assert Demand.readers_at(d, 15) == []
    {d, []} = Demand.remove(d, :c, {2, 3})
    {d, [{10, 15}]} = Demand.remove(d, :b, {5, 15})
    assert Demand.segments(d) == 1
    {d, [{nil, 0}]} = Demand.add(d, :z, {nil, 3})
    assert Demand.ranges(d) == [{nil, 10}]
    {d, [{nil, 0}]} = Demand.remove(d, :z, {nil, 3})
    {d, [{0, 10}]} = Demand.remove(d, :a, {0, 10})
    assert Demand.ranges(d) == [] and Demand.segments(d) == 0
  end
end
