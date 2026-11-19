defmodule Macaw.Data.ManagersHoldingTest do
  @moduledoc """
  The source manager's holding and publications (macaw_data#404, #397, spec/01 §6.4.3):
  every subscription's window, read from what the manager published alone, equals a direct
  fetch of that window, for generated changelogs of a pushing source, drains, subscriptions
  and moves; a publication puts, supersedes and drops exactly what changed, and names the
  readers it concerns.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Source.{Description, Finish, Manager, Push, Request, Subscriptions}
  alias Macaw.Data.Table.Chunk

  @t0 ~U[2026-01-01 00:00:00Z]
  @span 10

  defp schema,
    do:
      Schema.new!(%{
        "t" => %{type: :number, window: true},
        "id" => %{type: :number, identity: true},
        "v" => %{type: :number}
      })

  defp description,
    do: Description.new!(schema: schema(), supports: [:push, :window], chunk_span: @span)

  defp describe(_name), do: {:error, :pushed}

  # -- the source's truth and its messages ---------------------------------------------------------

  defp row(id, t), do: %{"t" => t, "id" => id, "v" => rem(id * 7, 13)}

  defp delivery(rows, opts),
    do: Delivery.new!(rows, [schema: Schema.version(schema()), served: [resolution: 1]] ++ opts)

  defp snapshot(ref, truth, seq, window) do
    rows = if window, do: Enum.filter(truth, &within?(&1["t"], window)), else: truth

    Push.snapshot_message(
      ref,
      Delivery.new!(rows,
        schema: Schema.version(schema()),
        served: [position: seq, resolution: 1, window: window]
      )
    )
  end

  defp within?(t, [a, b]), do: (a == nil or t >= a) and (b == nil or t <= b)

  # -- reading ----------------------------------------------------------------------------------------

  defp normal(rows) do
    rows
    |> Enum.map(fn row -> Map.new(row, fn {k, v} -> {to_string(k), v} end) end)
    |> Enum.sort_by(&{&1["t"], &1["id"]})
  end

  defp request(window), do: Request.new!(window: window, now: @t0)

  defp direct(truth, window) do
    d = Delivery.new!(truth, schema: Schema.version(schema()), served: [resolution: 1])
    {:ok, finished} = Finish.finish(d, %Description{schema: schema()}, request(window))
    normal(finished.rows)
  end

  defp published(index, store, window) do
    lookup = &Map.get(store, &1)
    {:ok, delivery} = Manager.read(index, lookup, request(window))
    normal(Table.rows!(delivery.rows))
  end

  defp publish(manager, store) do
    {pub, manager} = Manager.take(manager)
    store = Enum.reduce(pub.put, store, fn {id, seq, view}, s -> Map.put(s, {id, seq}, view) end)
    store = Map.drop(store, pub.superseded)
    {pub, manager, store}
  end

  # -- generators ----------------------------------------------------------------------------------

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
      {4, map(list_of(t_gen(), min_length: 1, max_length: 4), &{:insert, &1})},
      {2, map(list_of(integer(0..1_000), min_length: 1, max_length: 2), &{:retract, &1})},
      {1,
       map({t_gen(), integer(1..25), list_of(integer(0..24), max_length: 3)}, fn {f, n, at} ->
         {:replace, f, f + n, Enum.map(at, &(f + rem(&1, n)))}
       end)},
      {1, map(one_of([constant(nil), map(t_gen(), &[&1, &1 + 30])]), &{:snapshot, &1})},
      {3, constant(:drain)},
      {2, map({integer(0..4), window_gen()}, fn {r, w} -> {:subscribe, r, w} end)},
      {2, map({integer(0..4), window_gen()}, fn {r, w} -> {:move, r, w} end)},
      {1, map(integer(0..4), &{:unsubscribe, &1})}
    ])
  end

  # -- the world: the source's truth, its numbering, the manager and the store ------------------

  defp world(initial) do
    ref = make_ref()
    {:ok, manager} = Manager.new(:svc, description(), resolution: 1, ref: ref)
    truth = for {t, i} <- Enum.with_index(initial), do: row(i, t)
    {:ok, manager} = Manager.receive(manager, Push.schema_message(ref, schema()))
    {:ok, manager} = Manager.receive(manager, snapshot(ref, truth, 0, nil))

    %{ref: ref, manager: manager, truth: truth, seq: 0, next_id: 10_000, store: %{}, index: nil}
  end

  defp increment(w, delivery) do
    seq = w.seq + 1
    {:ok, manager} = Manager.receive(w.manager, Push.increment_message(w.ref, seq, delivery))
    %{w | manager: manager, seq: seq}
  end

  defp step(w, {:insert, ts}) do
    rows = for {t, i} <- Enum.with_index(ts), do: row(w.next_id + i, t)
    w = increment(w, delivery(rows, []))
    %{w | truth: w.truth ++ rows, next_id: w.next_id + length(ts)}
  end

  defp step(%{truth: []} = w, {:retract, _picks}), do: w

  defp step(w, {:retract, picks}) do
    gone = picks |> Enum.map(&Enum.at(w.truth, rem(&1, length(w.truth)))) |> Enum.uniq()
    retracted = Enum.map(gone, &Map.take(&1, ["id", "t"]))
    w = increment(w, delivery([], retracted: retracted))
    %{w | truth: w.truth -- gone}
  end

  defp step(w, {:replace, f, t, ats}) do
    rows = for {at, i} <- Enum.with_index(ats), do: row(w.next_id + i, at)
    w = increment(w, delivery([], replace: [%{from: f, to: t, identities: nil, rows: rows}]))
    kept = Enum.reject(w.truth, &(&1["t"] >= f and &1["t"] < t))
    %{w | truth: kept ++ rows, next_id: w.next_id + length(ats)}
  end

  defp step(w, {:snapshot, window}) do
    {:ok, manager} = Manager.receive(w.manager, snapshot(w.ref, w.truth, w.seq, window))
    %{w | manager: manager}
  end

  defp step(w, :drain) do
    manager = Manager.drain(w.manager, &describe/1)
    {pub, manager, store} = publish(manager, w.store)
    check!(Map.merge(w, %{manager: manager, store: store, index: pub.index}))
  end

  defp step(w, {:subscribe, r, window}) do
    case Manager.subscribe(w.manager, r, window, nil) do
      {:ok, manager} -> %{w | manager: manager}
      {:error, _faults} -> w
    end
  end

  defp step(w, {:move, r, window}) do
    case Manager.move(w.manager, r, window, nil) do
      {:ok, manager} -> %{w | manager: manager}
      {:error, _faults} -> w
    end
  end

  defp step(w, {:unsubscribe, r}) do
    {:ok, manager} = Manager.unsubscribe(w.manager, r)
    %{w | manager: manager}
  end

  # Every reader whose window the manager holds reads, from the store alone, what a direct
  # fetch of its window answers; nothing outside the held slots is published.
  defp check!(w) do
    held = Manager.held(w.manager)
    subs = Manager.subscriptions(w.manager)

    for {k, _id, _seq} <- w.index.chunks do
      assert k == nil or Macaw.Data.Source.Ranges.covers?(held, {k, k + 1}),
             "published slot #{inspect(k)} outside #{inspect(held)}"
    end

    for r <- Subscriptions.readers(subs),
        window <- [Subscriptions.window(subs, r)],
        Macaw.Data.Source.Ranges.covers?(held, Subscriptions.range(subs, r)) do
      assert published(w.index, w.store, window) == direct(w.truth, window),
             "reader #{inspect(r)} window #{inspect(window)} held #{inspect(held)}"
    end

    w
  end

  @tag verifies: ["managers-integral", "sources-managers-holding"]
  property "every subscription's window read from the publications equals a direct fetch of it" do
    check all(
            initial <- list_of(t_gen(), max_length: 30),
            ops <- list_of(op_gen(), max_length: 40)
          ) do
      w = world(initial)
      w = Enum.reduce(ops ++ [:drain], w, &step(&2, &1))

      # Every reader, subscribed again over everything, reads the truth once a whole
      # snapshot is held.
      w = step(w, {:snapshot, nil})
      w = step(w, {:subscribe, :all, nil})
      w = step(w, :drain)
      assert published(w.index, w.store, nil) == direct(w.truth, nil)
    end
  end

  @tag verifies: ["managers-integral", "sources-managers-holding"]
  test "a snapshot with a served window holds only the slots wholly inside it, and drops what lands outside" do
    w = world(Enum.to_list(0..99))
    w = step(w, {:snapshot, [15, 54]})
    w = step(w, :drain)
    assert Manager.held(w.manager) == [{2, 5}]
    assert Enum.map(w.index.chunks, &elem(&1, 0)) == [2, 3, 4]

    # A push into a slot not held makes no chunk the publication shows.
    w = step(w, {:insert, [71]})
    w = step(w, :drain)
    assert Enum.map(w.index.chunks, &elem(&1, 0)) == [2, 3, 4]
    holding = Push.held(Manager.push(w.manager)).rows
    assert for({c, _, _} <- Table.chunks(holding), do: elem(Chunk.id(c), 2)) == [20, 30, 40]
    assert elem(Manager.take_errors(w.manager), 0) == []
  end

  @tag verifies: ["managers-integral", "sources-managers-holding"]
  test "drop/2 keeps every other chunk by id and version, and moves the changed set" do
    ref = make_ref()
    {:ok, push} = Push.new(:svc, ref, chunk_span: @span)
    {:ok, push} = Push.receive(push, Push.schema_message(ref, schema()))
    {:ok, push} = Push.receive(push, snapshot(ref, for(t <- 0..39, do: row(t, t)), 0, nil))
    # Drained again, so its chunks were held when the last drain began.
    push = push |> Push.drain(&describe/1) |> Push.drain(&describe/1)

    before =
      for {c, _, _} <- Table.chunks(Push.held(push).rows), do: {Chunk.id(c), Chunk.version(c)}

    [_, {gone, _} | _] = before
    dropped = Push.drop(push, [gone, :not_held])

    kept =
      for {c, _, _} <- Table.chunks(Push.held(dropped).rows), do: {Chunk.id(c), Chunk.version(c)}

    assert kept == List.keydelete(before, gone, 0)
    assert Push.changed(dropped).dropped == [gone]
    assert Push.write_seq(dropped, gone) == nil
    assert Push.drop(push, []) == push
  end

  # -- publications ---------------------------------------------------------------------------------

  @tag verifies: ["managers-publish", "sources-managers-holding"]
  test "a publication puts, supersedes and drops exactly what changed, naming the readers it concerns" do
    w = world(Enum.to_list(0..49))
    {:ok, manager} = Manager.subscribe(w.manager, :early, [0, 15], nil)
    {:ok, manager} = Manager.subscribe(manager, :late, [40, nil], 100)
    w = step(%{w | manager: manager}, :drain)
    {first, _, _} = {w.index, nil, nil}
    assert first.version == 1
    assert length(first.chunks) == 5

    # One row into slot 4: that chunk alone is put, its old version superseded, and only
    # the reader covering it named.
    w = step(w, {:insert, [42]})
    manager = Manager.drain(w.manager, &describe/1)
    {pub, manager} = Manager.take(manager)
    [{id, 2, {chunk, 0, 11}}] = pub.put
    assert elem(id, 2) == 40 and Chunk.size(chunk) == 11
    assert pub.superseded == [{id, 1}]
    assert pub.dropped == []
    assert pub.readers == [:late]
    assert pub.index.version == 2

    # Nothing changed: nothing put, nobody named.
    {pub, manager} = Manager.take(manager)
    assert {pub.put, pub.superseded, pub.dropped, pub.readers} == {[], [], [], []}

    # A snapshot of a window drops what it no longer holds.
    {:ok, manager} = Manager.receive(manager, snapshot(w.ref, w.truth, w.seq, [20, 39]))
    manager = Manager.drain(manager, &describe/1)
    {pub, _manager} = Manager.take(manager)
    assert Enum.sort(Enum.map(pub.dropped, &elem(&1, 2))) == [0, 10, 30, 40]
    assert Enum.sort(pub.readers) == [:early, :late]
  end

  @tag verifies: ["managers-publish", "sources-managers-holding"]
  test "at/2 moves a sliding window, so the readers a publication names follow it" do
    ref = make_ref()
    {:ok, m} = Manager.new(:svc, description(), resolution: 1, ref: ref, now: 30)
    {:ok, m} = Manager.subscribe(m, :live, {:last, 15}, nil)
    assert Subscriptions.range(Manager.subscriptions(m), :live) == {1, 4}
    {:ok, m} = Manager.at(m, 45)
    assert Subscriptions.range(Manager.subscriptions(m), :live) == {3, 5}
    assert Manager.at(m, @t0) == {:error, [{[:now], {:type, :number}}]}

    {:ok, m} = Manager.receive(m, Push.schema_message(ref, schema()))
    {:ok, m} = Manager.receive(m, snapshot(ref, for(t <- 0..49, do: row(t, t)), 0, nil))
    {pub, _m} = m |> Manager.drain(&describe/1) |> Manager.take()
    assert pub.readers == [:live]
    assert Enum.count(pub.put) == 5
  end

  @tag verifies: ["managers-publish", "sources-managers-holding"]
  test "new/3 refuses what it can't use, every fault at once" do
    independent = %{description() | viewer_independent: true}

    assert Manager.new(:svc, independent, viewer: %{user: 1}, ref: :x, params: [1]) ==
             {:error,
              [
                {[:params], {:type, :map}},
                {[:ref], {:type, :reference}},
                {[:viewer], :viewer_independent}
              ]}

    assert Manager.new(:svc, :nope) == {:error, [{[:description], {:type, :description}}]}
    assert Manager.new(:svc, description(), speed: 1) == {:error, [{[:speed], :unknown_key}]}
  end
end
