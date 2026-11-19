defmodule Macaw.Data.ManagersMemoryTest do
  @moduledoc """
  The source manager's memory and distinct values (macaw_data#406, #397, spec/01 §6.4.5):
  uncovered chunks evicted under a budget, oldest uncovered first, covered and open ones
  never, every reader still reading a direct fetch's window once its reads are answered;
  a field's distinct values from what is held, a dictionary column read by its codes.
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

  alias Macaw.Data.Test.Work

  @t0 ~U[2026-01-01 00:00:00Z]

  defp schema,
    do:
      Schema.new!(%{
        "t" => %{type: :number, window: true},
        "id" => %{type: :number, identity: true},
        "c" => %{type: :category},
        "s" => %{type: :text},
        "n" => %{type: :number}
      })

  defp description(extra),
    do: Description.new!([schema: schema(), supports: [:window], chunk_span: 10] ++ extra)

  defp version, do: Schema.version(schema())
  defp describe(_name), do: {:error, :described}

  defp row(id, t) do
    c = Enum.at(["red", "green", nil, "blue"], rem(id, 4))
    s = if rem(id, 5) == 0, do: nil, else: "s#{rem(id, 3)}"
    %{"t" => t, "id" => id, "c" => c, "s" => s, "n" => rem(id, 6) / 2}
  end

  defp within?(_t, nil), do: true
  defp within?(t, [a, b]), do: (a == nil or t >= a) and (b == nil or t <= b)

  defp normal(rows) do
    rows
    |> Enum.map(fn row -> Map.new(row, fn {k, v} -> {to_string(k), v} end) end)
    |> Enum.sort_by(&{&1["t"], &1["id"]})
  end

  defp request(window), do: Request.new!(window: window, now: @t0)

  defp direct_rows(truth, window) do
    d = Delivery.new!(truth, schema: version(), served: [resolution: 1])
    {:ok, finished} = Finish.finish(d, %Description{schema: schema()}, request(window))
    normal(finished.rows)
  end

  # -- a pulled source's world --------------------------------------------------------------------

  defp world(truth, extra \\ []) do
    {:ok, m} = Manager.new(:svc, description(extra), resolution: 1)
    %{m: m, truth: truth, store: %{}, index: nil, next_id: 10_000}
  end

  defp answer_all(w) do
    {reads, m} = Manager.take_reads(w.m)

    m =
      Enum.reduce(reads, m, fn read, m ->
        rows = Enum.filter(w.truth, &within?(&1["t"], read.window))
        d = Delivery.new!(rows, schema: version(), served: [resolution: 1])
        {:ok, m} = Manager.answer(m, read.id, {:ok, d})
        m
      end)

    {reads, drained(%{w | m: m})}
  end

  defp drained(w) do
    m = Manager.drain(w.m, &describe/1)
    {pub, m} = Manager.take(m)

    store =
      Enum.reduce(pub.put, w.store, fn {id, seq, view}, s -> Map.put(s, {id, seq}, view) end)

    store = Map.drop(store, pub.superseded)
    Map.merge(w, %{m: m, store: store, index: pub.index, pub: pub})
  end

  defp settle(w, rounds \\ 0) do
    {reads, w} = answer_all(w)
    if reads != [] and rounds < 6, do: settle(w, rounds + 1), else: w
  end

  defp published(w, window) do
    {:ok, d} = Manager.read(w.index, &Map.get(w.store, &1), request(window))
    normal(Table.rows!(d.rows))
  end

  defp slots(w), do: for({k, _id, _seq} <- w.index.chunks, do: k)

  defp subscribe(w, r, window) do
    {:ok, m} = Manager.subscribe(w.m, r, window, nil)
    %{w | m: m}
  end

  # -- eviction ------------------------------------------------------------------------------------

  @tag verifies: ["managers-evict", "sources-managers-memory"]
  test "uncovered chunks go oldest first; covered ones and the open one stay; a chunk read again counts" do
    truth = for t <- 0..99, do: row(t, t)
    w = world(truth) |> subscribe(:all, [0, nil]) |> settle()
    assert slots(w) == Enum.to_list(0..9)

    # Slots 2 and up released first, then slot 5 released later: younger.
    {:ok, m} = Manager.move(w.m, :all, [0, 19], nil)
    {:ok, m} = Manager.subscribe(m, :b, [50, 59], nil)
    {:ok, m} = Manager.unsubscribe(m, :b)
    w = %{w | m: m}

    size = fn k ->
      {id, seq} = for({^k, id, seq} <- w.index.chunks, do: {id, seq}) |> hd()
      {chunk, _, _} = w.store[{id, seq}]
      :erlang.external_size(chunk)
    end

    total = Manager.info(w.m).bytes
    assert total == Enum.sum(Enum.map(0..9, size))
    old = Enum.sum(Enum.map([2, 3, 4, 6, 7, 8], size))
    {:ok, m} = Manager.evict(w.m, total - old)
    w = drained(%{w | m: m})
    assert slots(w) == [0, 1, 5, 9]
    assert Enum.sort(Enum.map(w.pub.dropped, &elem(&1, 2))) == [20, 30, 40, 60, 70, 80]
    assert Manager.held(w.m) == [{0, 2}, {5, 6}, {9, nil}]
    assert Manager.info(w.m).evicted == 6

    # Nothing left to give: the covered slots and the open one stay over any budget.
    {:ok, m} = Manager.evict(w.m, 0)
    w = drained(%{w | m: m})
    assert slots(w) == [0, 1, 9]

    # A reader covering an evicted slot reads it again, counted.
    w = w |> subscribe(:c, [20, 29]) |> settle()
    assert slots(w) == [0, 1, 2, 9]
    assert Manager.info(w.m).reread == 1
    assert published(w, [20, 29]) == direct_rows(truth, [20, 29])

    assert Manager.evict(w.m, -1) == {:error, [{[:bytes], {:type, :non_neg_integer}}]}
  end

  defp t_gen, do: integer(0..99)

  defp window_gen do
    one_of([
      map({t_gen(), integer(0..30)}, fn {a, n} -> [a, a + n] end),
      map(t_gen(), &[&1, nil]),
      map(t_gen(), &[nil, &1])
    ])
  end

  defp op_gen do
    frequency([
      {2, map({integer(0..3), window_gen()}, fn {r, wd} -> {:subscribe, r, wd} end)},
      {2, map({integer(0..3), window_gen()}, fn {r, wd} -> {:move, r, wd} end)},
      {1, map(integer(0..3), &{:unsubscribe, &1})},
      {3, constant(:answer)},
      {3, map(integer(0..20_000), &{:evict, &1})},
      {2, map(list_of(t_gen(), min_length: 1, max_length: 3), &{:insert, &1})}
    ])
  end

  defp step(w, {:subscribe, r, window}), do: ok(w, Manager.subscribe(w.m, r, window, nil))
  defp step(w, {:move, r, window}), do: ok(w, Manager.move(w.m, r, window, nil))
  defp step(w, {:unsubscribe, r}), do: ok(w, Manager.unsubscribe(w.m, r))
  defp step(w, :answer), do: elem(answer_all(w), 1)

  defp step(w, {:evict, bytes}) do
    held = Manager.held(w.m)
    subs = Manager.subscriptions(w.m)
    covered = for r <- Subscriptions.readers(subs), do: Subscriptions.range(subs, r)
    pinned = Ranges.intersect(Ranges.normalize(covered), held)
    {:ok, m} = Manager.evict(w.m, bytes)
    assert Ranges.subtract(pinned, Manager.held(m)) == [], "a covered slot was evicted"
    drained(%{w | m: m})
  end

  defp step(w, {:insert, ts}) do
    rows = for {t, i} <- Enum.with_index(ts), do: row(w.next_id + i, t)
    {:ok, m} = Manager.notify(w.m, Change.range(:svc, Enum.min(ts), Enum.max(ts) + 1))
    %{w | m: m, truth: w.truth ++ rows, next_id: w.next_id + length(ts)}
  end

  defp ok(w, {:ok, m}), do: %{w | m: m}
  defp ok(w, {:error, _faults}), do: w

  @tag verifies: ["managers-evict", "sources-managers-memory"]
  property "with evictions, every reader's window from the publications equals a direct fetch once its reads are answered" do
    check all(
            initial <- list_of(t_gen(), max_length: 40),
            ops <- list_of(op_gen(), max_length: 40)
          ) do
      truth = for {t, i} <- Enum.with_index(initial), do: row(i, t)
      w = Enum.reduce(ops, world(truth), &step(&2, &1))
      w = settle(w)
      subs = Manager.subscriptions(w.m)

      for r <- Subscriptions.readers(subs), window <- [Subscriptions.window(subs, r)] do
        assert published(w, window) == direct_rows(w.truth, window),
               "reader #{inspect(r)} #{inspect(window)}"
      end
    end
  end

  # -- distinct values ------------------------------------------------------------------------------

  defp direct_distinct(truth, field, window) do
    truth |> direct_rows(window) |> Enum.map(& &1[field]) |> MapSet.new()
  end

  @tag verifies: ["managers-distinct", "sources-managers-memory"]
  property "distinct/3 equals the distinct values of a direct fetch of the window" do
    check all(
            ts <- list_of(t_gen(), max_length: 60),
            field <- member_of(["c", "s", "n", "t"]),
            window <- one_of([constant(nil), window_gen()])
          ) do
      truth = for {t, i} <- Enum.with_index(ts), do: row(i, t)
      w = world(truth) |> subscribe(:all, nil) |> settle()
      {:ok, values} = Manager.distinct(w.m, field, window)
      assert MapSet.new(values) == direct_distinct(truth, field, window)
      assert length(values) == MapSet.size(MapSet.new(values))
    end
  end

  @tag verifies: ["managers-distinct", "sources-managers-memory"]
  test "a window not held names its slots; an unknown field is its fault" do
    w = world(for(t <- 0..99, do: row(t, t))) |> subscribe(:a, [0, 9]) |> settle()
    assert {:ok, values} = Manager.distinct(w.m, :c, [0, 9])
    assert Enum.sort_by(values, &to_string/1) == [nil, "blue", "green", "red"]
    assert Manager.distinct(w.m, "c", [50, 65]) == {:error, {:not_held, [{5, 7}]}}
    assert Manager.distinct(w.m, "c") == {:error, {:not_held, [{nil, 0}, {1, nil}]}}

    assert Manager.distinct(w.m, "nope", [0, 9]) ==
             {:error, [{[:field], {:unknown_field, "nope"}}]}
  end

  @tag verifies: ["managers-distinct", "sources-managers-memory"]
  test "over a dictionary column of 50,000 rows distinct/3 allocates fewer words than the rows" do
    ref = make_ref()
    d = Description.new!(schema: schema(), supports: [:push, :window], chunk_span: 10_000)
    {:ok, m} = Manager.new(:svc, d, resolution: 1, ref: ref)
    rows = for t <- 0..49_999, do: row(t, t)
    snapshot = Delivery.new!(rows, schema: version(), served: [resolution: 1, position: 0])
    {:ok, m} = Manager.receive(m, Push.schema_message(ref, schema()))
    {:ok, m} = Manager.receive(m, Push.snapshot_message(ref, snapshot))
    m = Manager.drain(m, &describe/1)
    pieces = Table.packed(Push.held(Manager.push(m)).rows, "c")
    assert pieces != [] and Enum.all?(pieces, &match?({{:dictionary, _, _, _, nil}, _, _}, &1))

    {words, {:ok, values}} = Work.words(fn -> Manager.distinct(m, "c") end)
    assert MapSet.new(values) == MapSet.new([nil, "blue", "green", "red"])
    assert words < 50_000, "#{words} words"
  end
end
