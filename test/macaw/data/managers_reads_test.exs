defmodule Macaw.Data.ManagersReadsTest do
  @moduledoc """
  The source manager's reads and refresh (macaw_data#405, #397, spec/01 §6.4.4): for pulled
  and pushing sources, generated changelogs, subscriptions, moves and notices, reads
  answered late, out of order or failed, and answers the stream has passed, every
  subscription's window read from the publications equals a direct fetch once every read
  is answered; a poll reads only an ordered source's open chunk and later.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Schema, Table}

  alias Macaw.Data.Source.{
    Change,
    Description,
    Finish,
    Manager,
    Push,
    Ranges,
    Request,
    Subscriptions
  }

  @t0 ~U[2026-01-01 00:00:00Z]
  @span 10

  defp schema,
    do:
      Schema.new!(%{
        "t" => %{type: :number, window: true},
        "id" => %{type: :number, identity: true},
        "v" => %{type: :number}
      })

  defp description(pushing?, extra) do
    supports = if pushing?, do: [:push, :window], else: [:window]
    Description.new!([schema: schema(), supports: supports, chunk_span: @span] ++ extra)
  end

  defp describe(_name), do: {:error, :described}
  defp row(id, t), do: %{"t" => t, "id" => id, "v" => rem(id * 7, 13)}
  defp version, do: Schema.version(schema())

  defp within?(_t, nil), do: true
  defp within?(t, [a, b]), do: (a == nil or t >= a) and (b == nil or t <= b)

  defp normal(rows) do
    rows
    |> Enum.map(fn row -> Map.new(row, fn {k, v} -> {to_string(k), v} end) end)
    |> Enum.sort_by(&{&1["t"], &1["id"]})
  end

  defp request(window), do: Request.new!(window: window, now: @t0)

  defp direct(truth, window) do
    d = Delivery.new!(truth, schema: version(), served: [resolution: 1])
    {:ok, finished} = Finish.finish(d, %Description{schema: schema()}, request(window))
    normal(finished.rows)
  end

  defp published(w, window) do
    {:ok, delivery} = Manager.read(w.index, &Map.get(w.store, &1), request(window))
    normal(Table.rows!(delivery.rows))
  end

  # -- the world -------------------------------------------------------------------------------

  defp world(pushing?, initial, extra \\ []) do
    ref = make_ref()
    {:ok, m} = Manager.new(:svc, description(pushing?, extra), resolution: 1, ref: ref)
    m = if pushing?, do: elem(Manager.receive(m, Push.schema_message(ref, schema())), 1), else: m
    truth = for {t, i} <- Enum.with_index(initial), do: row(i, t)

    %{
      pushing?: pushing?,
      ref: ref,
      m: m,
      truth: truth,
      seq: 0,
      next_id: 10_000,
      store: %{},
      index: nil,
      flight: %{},
      computed: %{},
      facts: [],
      lossy: false
    }
  end

  # The source's answer to a read now: the truth in its window, at its position.
  defp answer_now(w, read) do
    rows = Enum.filter(w.truth, &within?(&1["t"], read.window))
    served = if w.pushing?, do: [resolution: 1, position: w.seq], else: [resolution: 1]
    Delivery.new!(rows, schema: version(), served: served ++ w.facts)
  end

  # A change to the truth: pushed as an increment, or announced by a notice of its range.
  defp changed(w, delivery, {from, to}) do
    if w.pushing? do
      seq = w.seq + 1
      {:ok, m} = Manager.receive(w.m, Push.increment_message(w.ref, seq, delivery))
      %{w | m: m, seq: seq}
    else
      {:ok, m} = Manager.notify(w.m, Change.range(:svc, from, to))
      %{w | m: m}
    end
  end

  defp pick(map, n),
    do: map |> Map.keys() |> Enum.sort() |> then(&Enum.at(&1, rem(n, length(&1))))

  defp step(w, {:insert, ts}) do
    rows = for {t, i} <- Enum.with_index(ts), do: row(w.next_id + i, t)
    d = Delivery.new!(rows, schema: version(), served: [resolution: 1])
    w = changed(w, d, {Enum.min(ts), Enum.max(ts) + 1})
    %{w | truth: w.truth ++ rows, next_id: w.next_id + length(ts)}
  end

  defp step(%{truth: []} = w, {:retract, _n}), do: w

  defp step(w, {:retract, n}) do
    gone = Enum.at(w.truth, rem(n, length(w.truth)))

    d =
      Delivery.new!([],
        schema: version(),
        served: [resolution: 1],
        retracted: [Map.take(gone, ["id", "t"])]
      )

    w = changed(w, d, {gone["t"], gone["t"] + 1})
    %{w | truth: w.truth -- [gone]}
  end

  defp step(w, {:replace, f, t, ats}) do
    rows = for {at, i} <- Enum.with_index(ats), do: row(w.next_id + i, at)

    d =
      Delivery.new!([],
        schema: version(),
        served: [resolution: 1],
        replace: [%{from: f, to: t, identities: nil, rows: rows}]
      )

    w = changed(w, d, {f, t})
    kept = Enum.reject(w.truth, &(&1["t"] >= f and &1["t"] < t))
    %{w | truth: kept ++ rows, next_id: w.next_id + length(ats)}
  end

  # A pushing source's increment lost on the way (a gap), or sent at another resolution:
  # the source holds its rows, the manager never merges them.
  defp step(%{pushing?: true} = w, {:lose, ts}) do
    rows = for {t, i} <- Enum.with_index(ts), do: row(w.next_id + i, t)
    %{w | seq: w.seq + 1, truth: w.truth ++ rows, next_id: w.next_id + length(ts)}
  end

  defp step(%{pushing?: true} = w, {:mismatch, ts}) do
    rows = for {t, i} <- Enum.with_index(ts), do: row(w.next_id + i, t)
    d = Delivery.new!(rows, schema: version(), served: [resolution: 2])
    {:ok, m} = Manager.receive(w.m, Push.increment_message(w.ref, w.seq + 1, d))
    %{w | m: m, seq: w.seq + 1, truth: w.truth ++ rows, next_id: w.next_id + length(ts)}
  end

  defp step(w, {kind, _ts}) when kind in [:lose, :mismatch], do: w

  defp step(w, :plan) do
    {reads, m} = Manager.take_reads(w.m)
    %{w | m: m, flight: Enum.reduce(reads, w.flight, &Map.put(&2, &1.id, &1))}
  end

  defp step(%{flight: flight} = w, {kind, _n})
       when kind in [:answer, :fail, :compute] and map_size(flight) == 0,
       do: w

  defp step(w, {:answer, n}) do
    id = pick(w.flight, n)
    {:ok, m} = Manager.answer(w.m, id, {:ok, answer_now(w, w.flight[id])}, measured: 100)
    %{w | m: m, flight: Map.delete(w.flight, id)}
  end

  defp step(w, {:fail, n}) do
    id = pick(w.flight, n)
    {:ok, m} = Manager.answer(w.m, id, {:error, :down})
    %{w | m: m, flight: Map.delete(w.flight, id)}
  end

  # The source answers now; the answer arrives later.
  defp step(w, {:compute, n}) do
    id = pick(w.flight, n)

    %{
      w
      | computed: Map.put(w.computed, id, answer_now(w, w.flight[id])),
        flight: Map.delete(w.flight, id)
    }
  end

  defp step(%{computed: computed} = w, {:deliver, _n}) when map_size(computed) == 0, do: w

  defp step(w, {:deliver, n}) do
    id = pick(w.computed, n)
    {:ok, m} = Manager.answer(w.m, id, {:ok, w.computed[id]})
    %{w | m: m, computed: Map.delete(w.computed, id)}
  end

  defp step(w, :poll) do
    {:ok, m} = Manager.poll(w.m)
    %{w | m: m}
  end

  defp step(w, :drain) do
    m = Manager.drain(w.m, &describe/1)
    {pub, m} = Manager.take(m)

    store =
      Enum.reduce(pub.put, w.store, fn {id, seq, view}, s -> Map.put(s, {id, seq}, view) end)

    w = Map.merge(w, %{m: m, store: Map.drop(store, pub.superseded), index: pub.index})
    if w.pushing? and not w.lossy, do: check_held!(w), else: w
  end

  defp step(w, {:subscribe, r, window}), do: subscribed(w, Manager.subscribe(w.m, r, window, nil))
  defp step(w, {:move, r, window}), do: subscribed(w, Manager.move(w.m, r, window, nil))
  defp step(w, {:unsubscribe, r}), do: subscribed(w, Manager.unsubscribe(w.m, r))

  defp subscribed(w, {:ok, m}), do: %{w | m: m}
  defp subscribed(w, {:error, _faults}), do: w

  # A pushing source's held, fresh readers read the truth at every drain.
  defp check_held!(w) do
    subs = Manager.subscriptions(w.m)
    fresh = Ranges.subtract(Manager.held(w.m), Manager.stale(w.m))

    for r <- Subscriptions.readers(subs),
        window <- [Subscriptions.window(subs, r)],
        Ranges.covers?(fresh, Subscriptions.range(subs, r)),
        window != nil or Manager.held(w.m) == [{nil, nil}] do
      assert published(w, window) == direct(w.truth, window),
             "held reader #{inspect(r)} #{inspect(window)}"
    end

    w
  end

  # Every computed answer delivered, then reads planned and answered at once until none is
  # planned: every reader reads the truth.
  defp settle(w, rounds \\ 0) do
    w = Enum.reduce(Map.keys(w.computed), w, fn _id, w -> step(w, {:deliver, 0}) end)
    w = Enum.reduce(Map.keys(w.flight), w, fn _id, w -> step(w, {:answer, 0}) end)
    w = step(w, :drain)
    {reads, m} = Manager.take_reads(w.m)
    w = %{w | m: m, flight: Map.new(reads, &{&1.id, &1})}

    cond do
      reads != [] and rounds < 6 ->
        settle(w, rounds + 1)

      true ->
        assert reads == [], "still reading after #{rounds} rounds: #{inspect(reads)}"
        w
    end
  end

  defp t_gen, do: integer(0..99)

  defp window_gen do
    one_of([
      constant(nil),
      map({t_gen(), integer(0..40)}, fn {a, n} -> [a, a + n] end),
      map(t_gen(), &[&1, nil]),
      map(t_gen(), &[nil, &1])
    ])
  end

  defp op_gen do
    frequency([
      {3, map(list_of(t_gen(), min_length: 1, max_length: 3), &{:insert, &1})},
      {2, map(integer(0..1_000), &{:retract, &1})},
      {1,
       map({t_gen(), integer(1..25), list_of(integer(0..24), max_length: 3)}, fn {f, n, at} ->
         {:replace, f, f + n, Enum.map(at, &(f + rem(&1, n)))}
       end)},
      {3, constant(:plan)},
      {2, map(integer(0..100), &{:answer, &1})},
      {1, map(integer(0..100), &{:fail, &1})},
      {2, map(integer(0..100), &{:compute, &1})},
      {2, map(integer(0..100), &{:deliver, &1})},
      {1, constant(:poll)},
      {3, constant(:drain)},
      {2, map({integer(0..3), window_gen()}, fn {r, wd} -> {:subscribe, r, wd} end)},
      {2, map({integer(0..3), window_gen()}, fn {r, wd} -> {:move, r, wd} end)},
      {1, map(integer(0..3), &{:unsubscribe, &1})}
    ])
  end

  @tag verifies: ["managers-reads", "sources-managers-reads"]
  property "once every read is answered, every subscription's window from the publications equals a direct fetch" do
    check all(
            pushing? <- boolean(),
            initial <- list_of(t_gen(), max_length: 30),
            ops <- list_of(op_gen(), max_length: 50)
          ) do
      w = Enum.reduce(ops, world(pushing?, initial), &step(&2, &1))
      w = step(w, {:subscribe, :all, nil})
      w = settle(w)
      subs = Manager.subscriptions(w.m)

      for r <- Subscriptions.readers(subs), window <- [Subscriptions.window(subs, r)] do
        assert published(w, window) == direct(w.truth, window),
               "#{if pushing?, do: "pushing", else: "pulled"} reader #{inspect(r)} #{inspect(window)}"
      end
    end
  end

  # -- served facts (macaw_data#427) -----------------------------------------------------------

  # The served facts a reader draws by: a read's from the publications, and a direct fetch's
  # of the source's answer, finished alike.
  defp drawn(%Delivery{served: served}), do: Map.take(served, [:capped, :reduced_by, :ordered])

  defp published_served(w, request) do
    {:ok, delivery} = Manager.read(w.index, &Map.get(w.store, &1), request)
    drawn(delivery)
  end

  defp direct_served(w, request) do
    d = Delivery.new!(w.truth, schema: version(), served: [resolution: 1] ++ w.facts)
    {:ok, finished} = Finish.finish(d, %Description{schema: schema()}, request)
    drawn(finished)
  end

  defp facts_gen do
    one_of([
      constant([]),
      constant(capped: true),
      constant(reduced_by: :source),
      constant(capped: true, reduced_by: :source)
    ])
  end

  @tag verifies: ["managers-served", "sources-managers-holding"]
  property "a reader's served facts equal a direct fetch's of the same answer, for capped, reduced and plain sources" do
    check all(
            pushing? <- boolean(),
            facts <- facts_gen(),
            initial <- list_of(t_gen(), max_length: 30),
            ops <- list_of(op_gen(), max_length: 40),
            budget <- one_of([constant(nil), integer(1..20)]),
            order? <- boolean()
          ) do
      w = %{world(pushing?, initial) | facts: facts}
      w = Enum.reduce(ops, w, &step(&2, &1))
      w = step(w, {:subscribe, :all, nil})
      w = settle(w)
      subs = Manager.subscriptions(w.m)

      for r <- Subscriptions.readers(subs), window <- [Subscriptions.window(subs, r)] do
        request =
          Request.new!(
            [window: window, budget: budget, now: @t0] ++
              if(order?, do: [order: [{"v", :desc}]], else: [])
          )

        assert published_served(w, request) == direct_served(w, request),
               "#{inspect(facts)} reader #{inspect(r)} #{inspect(window)}"
      end
    end
  end

  @tag verifies: ["managers-served", "sources-managers-holding"]
  test "capped is kept per slot range: a reader is capped only over slots a capped read held, until an uncapped read of them" do
    w = world(false, Enum.to_list(0..59), cost: [call: 1, row: 1])
    {:ok, m} = Manager.subscribe(w.m, :a, [0, 19], nil)
    {:ok, m} = Manager.subscribe(m, :b, [40, 59], nil)
    {reads, m} = Manager.take_reads(m)
    w = %{w | m: m}

    m =
      Enum.reduce(reads, w.m, fn read, m ->
        facts = if read.range == {0, 2}, do: [capped: true], else: [reduced_by: :source]
        {:ok, m} = Manager.answer(m, read.id, {:ok, answer_now(%{w | facts: facts}, read)})
        m
      end)

    w = step(%{w | m: m}, :drain)

    facts = fn w, window ->
      served = published_served(w, request(window))
      {Map.get(served, :capped, false), Map.get(served, :reduced_by)}
    end

    assert facts.(w, [0, 19]) == {true, nil}
    assert facts.(w, [40, 59]) == {false, :source}
    assert facts.(w, [5, 45]) == {true, :source}
    assert facts.(w, nil) == {true, :source}
    assert w.index.served.capped == [{0, 2}]

    # An uncapped read of the same slots clears it.
    {:ok, m} = Manager.notify(w.m, Change.range(:svc, 0, 20))
    {[read], m} = Manager.take_reads(m)
    {:ok, m} = Manager.answer(m, read.id, {:ok, answer_now(w, read)})
    w = step(%{w | m: m}, :drain)
    assert {facts.(w, [0, 19]), facts.(w, nil)} == {{false, nil}, {false, :source}}
    assert w.index.served.capped == []
  end

  @tag verifies: ["managers-served", "sources-managers-holding"]
  test "a pushing source's capped snapshot marks the slots it holds, and an evicted slot is capped no more" do
    w = %{world(true, []) | truth: [row(1, 5), row(2, 25)]}
    {:ok, m} = Manager.subscribe(w.m, :a, [0, 29], nil)

    snapshot =
      Delivery.new!(w.truth,
        schema: version(),
        served: [resolution: 1, position: 0, window: [0, 30], capped: true]
      )

    {:ok, m} = Manager.receive(m, Push.snapshot_message(w.ref, snapshot))
    w = step(%{w | m: m}, :drain)
    assert w.index.served.capped == [{0, 3}]
    assert Map.get(published_served(w, request([0, 9])), :capped) == true

    {:ok, m} = Manager.unsubscribe(w.m, :a)
    {:ok, m} = Manager.subscribe(m, :b, [20, 29], nil)
    {:ok, m} = Manager.evict(m, 0)
    w = step(%{w | m: m}, :drain)

    assert {Manager.held(w.m), w.index.served.capped, Manager.info(w.m).evicted} ==
             {[{1, 3}], [{1, 3}], 1}
  end

  # -- a pushing source's gap closed by a snapshot read (macaw_data#428) ------------------------

  defp increment(w, rows) do
    d = Delivery.new!(rows, schema: version(), served: [resolution: 1])
    {:ok, m} = Manager.receive(w.m, Push.increment_message(w.ref, w.seq + 1, d))
    %{w | m: m, seq: w.seq + 1, truth: w.truth ++ rows}
  end

  defp held_world(initial) do
    w = %{world(true, initial) | lossy: true}
    {:ok, m} = Manager.subscribe(w.m, :a, [0, 59], nil)
    {_reads, w} = read_all(%{w | m: m})
    assert Push.refetch(Manager.push(w.m)) == nil
    w
  end

  @tag verifies: ["managers-gap", "sources-managers-reads"]
  test "a gap is closed by one snapshot read, and the pushes held behind it apply" do
    w = held_world(Enum.to_list(0..29))
    w = step(w, {:lose, [31]})
    before = w.truth
    w = w |> increment([row(500, 32)]) |> step(:drain)
    assert Push.refetch(Manager.push(w.m)) == {:gap, 1, 1}
    refute published(w, nil) == direct(w.truth, nil)

    {[read], m} = Manager.take_reads(w.m)
    assert %{snapshot: true, range: {0, nil}, window: [0, nil]} = read
    # Not asked again while it is out, and no other read meanwhile.
    assert {[], m} = Manager.take_reads(m)

    # The snapshot the source took before the held push: at position 1.
    rows = Enum.filter(before, &within?(&1["t"], read.window))
    snap = Delivery.new!(rows, schema: version(), served: [resolution: 1, position: 1])
    {:ok, m} = Manager.answer(m, read.id, {:ok, snap})
    w = step(%{w | m: m}, :drain)

    assert Push.refetch(Manager.push(w.m)) == nil
    assert Push.position(Manager.push(w.m)) == 2
    assert published(w, nil) == direct(w.truth, nil)
    assert {[], _m} = Manager.take_reads(w.m)

    # Later pushes apply as they come.
    w = w |> increment([row(501, 33)]) |> step(:drain)
    assert published(w, nil) == direct(w.truth, nil)
  end

  @tag verifies: ["managers-gap", "sources-managers-reads"]
  test "a resolution change is closed by a snapshot read the same way" do
    w = held_world(Enum.to_list(0..29))
    w = w |> step({:mismatch, [40]}) |> step(:drain)
    assert Push.refetch(Manager.push(w.m)) == {:resolution, 1, 2}

    {[read], m} = Manager.take_reads(w.m)
    assert read.snapshot
    assert {[], m} = Manager.take_reads(m)
    # The source answers at the mismatch's position; a push after it arrives first.
    snap = answer_now(w, read)
    w = w |> Map.put(:m, m) |> increment([row(600, 41)])
    {:ok, m} = Manager.answer(w.m, read.id, {:ok, snap})
    w = step(%{w | m: m}, :drain)

    assert Push.refetch(Manager.push(w.m)) == nil
    assert published(w, nil) == direct(w.truth, nil)
    assert {[], _m} = Manager.take_reads(w.m)
  end

  @tag verifies: ["managers-gap", "sources-managers-reads"]
  test "a failed snapshot answer is asked again at the next take_reads" do
    w = held_world(Enum.to_list(0..29))
    w = w |> step({:lose, [31]}) |> increment([row(500, 32)]) |> step(:drain)
    {[read], m} = Manager.take_reads(w.m)
    {:ok, m} = Manager.answer(m, read.id, {:error, :down})
    {[again], m} = Manager.take_reads(m)
    assert again.snapshot and again.id != read.id
    assert {[], m} = Manager.take_reads(m)

    unpositioned = Delivery.new!([], schema: version(), served: [resolution: 1])
    {:ok, m} = Manager.answer(m, again.id, {:ok, unpositioned})
    {errors, m} = Manager.take_errors(m)
    assert {:read, read.id, :down} in errors and {:read, again.id, :no_position} in errors
    {[third], m} = Manager.take_reads(m)
    assert third.snapshot

    {:ok, m} = Manager.answer(m, third.id, {:ok, answer_now(w, third)})
    w = step(%{w | m: m}, :drain)
    assert Push.refetch(Manager.push(w.m)) == nil
    assert published(w, nil) == direct(w.truth, nil)
  end

  # The property's case at seed 236165 (macaw_data#434): a whole read and the snapshot read
  # answered at the same position, the whole read handed off first while the gap still
  # held the stream back. It waited, and the snapshot, handed in after it in the same
  # drain, brought the holding to its position; left waiting, it kept its slots in flight,
  # so nothing read them and the reader of everything read only the snapshot's slots.
  @tag verifies: ["managers-gap", "sources-managers-reads"]
  test "an answer waiting on a gap is applied in the drain whose snapshot brings the stream to it" do
    ops = [
      {:lose, [0]},
      {:subscribe, 0, nil},
      {:insert, [0]},
      :plan,
      {:move, 0, [35, 58]},
      :drain,
      :plan,
      {:insert, [50]},
      {:subscribe, :all, nil}
    ]

    w = Enum.reduce(ops, %{world(true, [0, 0]) | lossy: true}, &step(&2, &1))
    assert [%{snapshot: false, range: {nil, nil}}, %{snapshot: true}] = Map.values(w.flight)

    w = Enum.reduce(Map.keys(w.flight), w, fn _id, w -> step(w, {:answer, 0}) end)
    w = step(w, :drain)
    assert Push.refetch(Manager.push(w.m)) == nil
    assert Manager.held(w.m) == [{nil, nil}]
    assert published(w, nil) == direct(w.truth, nil)
    assert published(w, [35, 58]) == direct(w.truth, [35, 58])
    assert {[], _m} = Manager.take_reads(w.m)
  end

  @tag verifies: ["managers-gap", "sources-managers-reads"]
  test "an answer waiting on a gap that the source's own later snapshot passes is dropped in that drain, its slots read again" do
    w = %{world(true, Enum.to_list(0..59)) | lossy: true}
    {:ok, m} = Manager.subscribe(w.m, :a, [30, 59], nil)
    {_reads, w} = read_all(%{w | m: m})
    w = w |> step({:lose, [31]}) |> increment([row(500, 32)])
    # Planned before the gap is drained, so an ordinary read, answered past the gap.
    {:ok, m} = Manager.subscribe(w.m, :b, [0, 9], nil)
    {[read], m} = Manager.take_reads(m)
    assert %{snapshot: false, range: {0, 1}} = read
    {:ok, m} = Manager.answer(m, read.id, {:ok, answer_now(w, read)})
    w = step(%{w | m: m}, :drain)
    assert Push.refetch(Manager.push(w.m)) == {:gap, 1, 1}

    # The source's own snapshot of a's slots, past the waiting answer.
    w = step(w, {:lose, [75]})
    rows = Enum.filter(w.truth, &within?(&1["t"], [30, 59]))

    snap =
      Delivery.new!(rows,
        schema: version(),
        served: [resolution: 1, position: w.seq, window: [30, 60]]
      )

    {:ok, m} = Manager.receive(w.m, Push.snapshot_message(w.ref, snap))
    w = step(%{w | m: m}, :drain)
    assert Push.refetch(Manager.push(w.m)) == nil

    # The waiting answer is superseded, so b's slots are read again now.
    {[again], m} = Manager.take_reads(w.m)
    assert again.range == {0, 1}
    w = %{w | m: m, flight: %{again.id => again}} |> step({:answer, 0}) |> step(:drain)
    assert published(w, [0, 9]) == direct(w.truth, [0, 9])
    assert published(w, [30, 59]) == direct(w.truth, [30, 59])
  end

  defp lossy_gen do
    frequency([
      {8, op_gen()},
      {1, map(list_of(t_gen(), min_length: 1, max_length: 2), &{:lose, &1})},
      {1, map(list_of(t_gen(), min_length: 1, max_length: 2), &{:mismatch, &1})}
    ])
  end

  @tag verifies: ["managers-gap", "sources-managers-reads"]
  property "after a gap or a resolution change closes, every reader's window equals a direct fetch" do
    check all(
            initial <- list_of(t_gen(), max_length: 30),
            ops <- list_of(lossy_gen(), max_length: 50)
          ) do
      w = Enum.reduce(ops, %{world(true, initial) | lossy: true}, &step(&2, &1))
      # A lost increment shows as a gap once a later one arrives.
      w = step(w, {:insert, [50]})
      w = step(w, {:subscribe, :all, nil})
      w = settle(w)
      assert Push.refetch(Manager.push(w.m)) == nil
      subs = Manager.subscriptions(w.m)

      for r <- Subscriptions.readers(subs), window <- [Subscriptions.window(subs, r)] do
        assert published(w, window) == direct(w.truth, window),
               "reader #{inspect(r)} #{inspect(window)}"
      end
    end
  end

  # -- poll and notices --------------------------------------------------------------------------

  defp read_all(w) do
    {reads, m} = Manager.take_reads(w.m)
    w = %{w | m: m, flight: Map.new(reads, &{&1.id, &1})}
    w = Enum.reduce(reads, w, fn _r, w -> step(w, {:answer, 0}) end)
    {reads, step(w, :drain)}
  end

  @tag verifies: ["managers-poll", "sources-managers-reads"]
  test "a poll reads only an ordered source's open chunk and later, settled chunks kept as they were" do
    w = world(false, Enum.to_list(0..59))
    {:ok, m} = Manager.subscribe(w.m, :a, [0, nil], nil)
    {[read], w} = read_all(%{w | m: m})
    assert read.range == {0, nil}
    before = Map.new(w.index.chunks, fn {k, id, seq} -> {k, {id, seq}} end)
    views = Map.new(w.index.chunks, fn {k, id, seq} -> {k, Map.fetch!(w.store, {id, seq})} end)

    # No claim: the last held chunk is the open one.
    {:ok, m} = Manager.poll(w.m)
    assert Manager.stale(m) == [{5, nil}]
    w = step(%{w | m: m}, {:insert, [57]})
    {[read], w} = read_all(w)
    assert read.range == {5, nil}

    after_ = Map.new(w.index.chunks, fn {k, id, seq} -> {k, {id, seq}} end)
    for k <- 0..4, do: assert(after_[k] == before[k])
    for k <- 0..4, {id, seq} = after_[k], do: assert(Map.fetch!(w.store, {id, seq}) == views[k])
    assert after_[5] != before[5]
    assert published(w, nil) == direct(w.truth, nil)
  end

  @tag verifies: ["managers-poll", "sources-managers-reads"]
  test "a source's settled claim moves the open chunk; an unordered source is read whole" do
    w = world(false, Enum.to_list(0..59))
    {:ok, m} = Manager.subscribe(w.m, :a, [0, nil], nil)
    w = %{w | m: m}
    {reads, m} = Manager.take_reads(w.m)
    [read] = reads

    claimed =
      Delivery.new!(Enum.filter(w.truth, &within?(&1["t"], read.window)),
        schema: version(),
        served: [resolution: 1, complete_until: 30]
      )

    {:ok, m} = Manager.answer(m, read.id, {:ok, claimed})
    m = Manager.drain(m, &describe/1)
    {:ok, m} = Manager.poll(m)
    assert Manager.stale(m) == [{3, nil}]

    {:ok, whole} =
      Manager.new(:svc, Description.new!(schema: Schema.new!(%{"v" => %{type: :number}})),
        resolution: 1
      )

    {:ok, whole} = Manager.subscribe(whole, :a, nil, nil)
    {[%{range: {nil, nil}, window: nil}], whole} = Manager.take_reads(whole)
    {:ok, whole} = Manager.poll(whole)
    assert {[], _} = Manager.take_reads(whole)
  end

  @tag verifies: ["managers-poll", "sources-managers-reads", "sources-change-delivery"]
  test "a notice refreshes exactly what it names, again after a read it lands during" do
    # A call as cheap as a row: no two slots' reads merge.
    w = world(false, Enum.to_list(0..59), cost: [call: 1, row: 1])
    {:ok, m} = Manager.subscribe(w.m, :a, [0, 59], nil)
    {_reads, w} = read_all(%{w | m: m})

    {:ok, m} = Manager.notify(w.m, Change.range(:svc, 20, 30))
    assert Manager.stale(m) == [{2, 3}]
    {:ok, m} = Manager.notify(m, Change.range(:other, 0, 60))
    assert Manager.stale(m) == [{2, 3}]
    {:ok, m} = Manager.notify(m, Change.identities(:svc, [45]))
    assert Manager.stale(m) == [{2, 3}, {4, 5}]

    # A notice landing while the read is out: read again once it lands.
    {[r1, r2], m} = Manager.take_reads(m)
    assert {r1.range, r2.range} == {{2, 3}, {4, 5}}
    {:ok, m} = Manager.notify(m, Change.range(:svc, 22, 23))
    w = %{w | m: m, flight: %{r1.id => r1, r2.id => r2}}
    w = w |> step({:answer, 0}) |> step({:answer, 0}) |> step(:drain)
    assert Manager.stale(w.m) == [{2, 3}]
    {[again], _m} = Manager.take_reads(w.m)
    assert again.range == {2, 3}

    {:ok, m} = Manager.notify(w.m, Change.all(:svc))
    assert Manager.stale(m) == [{0, 6}]
    assert Manager.notify(m, :soon) == {:error, [{[:change], {:type, :change}}]}
  end

  @tag verifies: ["managers-poll", "sources-managers-reads"]
  test "a read with no position, an unknown id and a failed read are their faults" do
    w = world(true, [1, 2, 3])
    {:ok, m} = Manager.subscribe(w.m, :a, [0, 9], nil)
    {[read], m} = Manager.take_reads(m)
    assert read.range == {0, nil}
    {:ok, request} = Manager.request(m, read, @t0)
    assert request.subscription == w.ref and request.window == [0, nil]

    assert Manager.answer(m, :nope, {:error, :x}) == {:error, [{[:read], :unknown}]}
    unpositioned = Delivery.new!([], schema: version(), served: [resolution: 1])
    {:ok, m} = Manager.answer(m, read.id, {:ok, unpositioned})
    {errors, m} = Manager.take_errors(m)
    assert errors == [{:read, read.id, :no_position}]

    {[again], m} = Manager.take_reads(m)
    {:ok, m} = Manager.answer(m, again.id, {:error, :down})
    {errors, _m} = Manager.take_errors(m)
    assert errors == [{:read, again.id, :down}]
  end
end
