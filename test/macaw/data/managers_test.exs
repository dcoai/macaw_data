defmodule Macaw.Data.ManagersTest do
  # Source managers' processes (spec/01 §6.4.6, dco-tek/macaw/macaw#108), moved from
  # macaw_live with their tests (#450, #461), over the time series
  # (`Macaw.Data.Test.Series`), on the manual clock: a poll is a timer a test fires by
  # advancing it, never a sleep. No macaw_live runs: the supervisor is macaw_data's own,
  # and the test's processes are the readers.
  use ExUnit.Case, async: true

  import Macaw.Data.Test.Managers

  alias Macaw.Data.Clock.Manual
  alias Macaw.Data.Delivery
  alias Macaw.Data.Manager
  alias Macaw.Data.Manager.{Finished, Reader}
  alias Macaw.Data.Source.Request
  alias Macaw.Data.Test.Series

  setup do: start()

  defp flush(tag) do
    receive do
      message when elem(message, 0) == tag -> [message | flush(tag)]
    after
      0 -> []
    end
  end

  # The window `minutes` minutes back from the series' instant, `{from, to}` of minutes.
  defp minutes({from, to}) do
    now = Series.now()
    [DateTime.add(now, -from * 60, :second), DateTime.add(now, -to * 60, :second)]
  end

  # A reader of this process subscribed to `window` of the series' manager, held, and its
  # window read once told, as a page's read turn reads it: the manager's key and pid.
  defp subscribed(host, entry, window) do
    request = Request.new!(window: window, now: Series.now())
    {key, pid} = ensure(host, "series", entry, request)
    status = subscribe(key, pid, :reader, request)
    assert status == :live
    assert {:live, %Delivery{}} = Reader.read(host.sup, key, request)
    settle(pid)
    {key, pid}
  end

  @tag verifies: "managers-process-union"
  test "two readers subscribing overlapping windows of one source cause one manager to read their union, each row once, held once, and each reads its own window from it",
       host do
    entry = {%Series{n: 20_000, notify: self()}, nil}
    me = self()

    # 3:00 to 2:00 ago and 2:30 to 1:30 ago, each read by a process of its own at once.
    asks =
      for {from, to} <- [{180, 120}, {150, 90}] do
        request = Request.new!(window: minutes({from, to}), now: Series.now())

        # A bound no loaded run reaches: the reads are what is measured, not the wait.
        spawn_link(fn ->
          send(me, {:read, from, window(host, "series", entry, request, timeout: 60_000)})
        end)

        {from, request}
      end

    for {from, _request} <- asks do
      await({:read, ^from, {:ok, %Delivery{} = delivery}})
      # Each its own window, its end inclusive.
      assert length(Delivery.rows!(delivery)) == 60 * 60 + 1
    end

    # One row a second, each kept once, by one manager. The union read in whole
    # ten-minute slots, 9:00 to 10:40: one read, or two when the second subscribes after
    # the first read is planned, each window's end inclusive (so the boundary second read
    # twice, the range replacement keeping it once).
    reads = for {:series, rows, _window} <- flush(:series), do: rows
    assert Enum.sum(reads) == 100 * 60 + length(reads)
    {_from, request} = hd(asks)

    {:ok, pid, _table} = Manager.lookup(host.sup, Manager.key("series", entry, request, true))
    {:ok, info} = Manager.info(pid, :infinity)
    # Held once: the union's ten-minute slots among the held ones.
    slot = fn minutes -> div(DateTime.to_unix(Series.now()) - minutes * 60, 600) end
    assert Macaw.Data.Source.Ranges.covers?(info.manager.held, {slot.(180), slot.(90)})
    assert info.manager.chunks == 10
  end

  @tag verifies: "managers-process-poll"
  test "a polled time series is read every tick: only its open chunk and later, its settled chunks kept as they were published",
       host do
    entry = {%Series{n: 20_000, notify: self()}, nil}
    {key, pid} = subscribed(host, entry, minutes({60, 0}))
    flush(:series)
    {:ok, index, :live} = Reader.index(host.sup, key)
    before = Map.new(index.chunks, fn {k, id, seq} -> {k, {id, seq}} end)

    Manual.advance(host.clock, 1_000)
    settle(pid)

    # One read, of the open chunk: at most a chunk's ten minutes and the second since.
    assert [{:series, rows, [from, _to]}] = flush(:series)
    assert rows <= 10 * 60 + 2
    assert DateTime.diff(Series.now(), from, :second) in 0..(10 * 60)

    {:ok, index, :live} = Reader.index(host.sup, key)
    after_ = Map.new(index.chunks, fn {k, id, seq} -> {k, {id, seq}} end)
    open = after_ |> Map.keys() |> Enum.max()
    for {k, kept} <- before, k < open - 1, do: assert(after_[k] == kept)
    assert Process.alive?(pid)
  end

  @tag verifies: "managers-process-readers"
  test "a reader reads published chunks without calling the manager: a manager suspended mid-write leaves every held window readable, through its key and through a host's reader",
       host do
    entry = {%Series{n: 20_000, notify: self()}, nil}
    {key, pid} = subscribed(host, entry, nil)

    request =
      Request.new!(
        window: [DateTime.add(Series.now(), -600, :second), Series.now()],
        now: Series.now()
      )

    # Suspended, as a manager is while it drains a large write.
    :ok = :sys.suspend(pid, :infinity)
    assert {:live, %Delivery{} = delivery} = Reader.read(host.sup, key, request)
    assert length(Delivery.rows!(delivery)) == 601

    flush(:series)
    assert {:ok, %Delivery{}} = window(host, "series", entry, request)
    assert flush(:series) == []
    :ok = :sys.resume(pid, :infinity)
  end

  @tag verifies: "managers-process-readers"
  test "a host's reader reads a window its manager doesn't hold by subscribing, waiting within its bound and reading, then leaves",
       host do
    entry = {%Series{n: 20_000, notify: self()}, nil}

    request =
      Request.new!(
        window: [DateTime.add(Series.now(), -120, :second), Series.now()],
        now: Series.now()
      )

    assert {:ok, %Delivery{} = delivery} = window(host, "series", entry, request, timeout: 60_000)
    assert length(Delivery.rows!(delivery)) == 121
    assert [_one_read] = flush(:series)

    # Read again, held: no read of the source, and the caller subscribed nowhere.
    assert {:ok, ^delivery} = window(host, "series", entry, request)
    assert flush(:series) == []
    key = Manager.key("series", entry, request, true)
    {:ok, pid, _table} = Manager.lookup(host.sup, key)
    until(fn -> match?({:ok, %{readers: r}} when r == %{}, Manager.info(pid, :infinity)) end)
  end

  # The finished entries of a manager's table, by key.
  defp finished(table) do
    :ets.select(table, [{{{:finished, :_, :_, :_}, :_}, [], [{:element, 1, :"$_"}]}])
  end

  @tag verifies: "managers-process-finished"
  test "readers asking one window at once finish it once, each answered the same delivery, and a one-off ask is finished in its asker's own process; an entry is deleted once its manager supersedes a chunk it read",
       host do
    entry = {%Series{n: 20_000, notify: self()}, nil}
    {key, manager} = subscribed(host, entry, minutes({60, 0}))
    {:ok, _pid, table} = Manager.lookup(host.sup, key)
    now = Series.now()

    request =
      Request.new!(
        window: [DateTime.add(now, -1_800, :second), DateTime.add(now, -600, :second)],
        budget: 100,
        now: now
      )

    {:ok, %{finished: before}} = Manager.info(manager, :infinity)
    me = self()

    readers =
      for i <- 1..8 do
        spawn_link(fn ->
          receive do
            :go -> send(me, {:read, i, Reader.read(host.sup, key, request)})
          end
        end)
      end

    Enum.each(readers, &send(&1, :go))

    answers =
      for i <- 1..8 do
        await({:read, ^i, answer})
        answer
      end

    assert [{:live, %Delivery{} = delivery}] = Enum.uniq(answers)
    assert length(Delivery.rows!(delivery)) <= 100
    {:ok, %{finished: shared}} = Manager.info(manager, :infinity)
    assert shared.count - before.count == 1

    # One asker: finished here, its reductions this process's, no message left behind.
    one = %{request | budget: 50}
    {:reductions, mine} = Process.info(self(), :reductions)
    assert {:live, %Delivery{}} = Reader.read(host.sup, key, one)
    {:reductions, mine_after} = Process.info(self(), :reductions)
    {:ok, %{finished: alone}} = Manager.info(manager, :infinity)
    assert alone.count - shared.count == 1
    assert mine_after - mine >= alone.reductions - shared.reductions
    {:messages, left} = Process.info(self(), :messages)
    refute Enum.any?(left, &match?({:macaw_data, :finished, _reply, _result}, &1))

    # A poll supersedes the open chunk: the entries that read it go, the rest read only
    # what is published.
    held = finished(table)
    Manual.advance(host.clock, 1_000)
    settle(manager)
    after_poll = finished(table)
    assert Enum.any?(held, &(&1 not in after_poll))

    for {:finished, _ask, inputs, _served} <- after_poll,
        input <- inputs,
        do: assert(:ets.member(table, input))
  end

  @tag verifies: "managers-process-finished"
  test "an ask's claimer answers every asker waiting for it, and one that ends before finishing leaves the ask to the next asker",
       _host do
    table = :ets.new(:finished_test, [:set, :public])
    :ok = Finished.counting(table)
    true = :ets.insert(table, {{1, 1}, :chunk})
    key = {:finished, Request.new!(now: Series.now()), [{1, 1}], %{}}
    me = self()

    claim = fn answer ->
      spawn(fn ->
        Finished.once(table, key, fn ->
          send(me, :claimed)
          receive do: (:go -> answer)
        end)
      end)
    end

    # A claimer killed mid-finish: its waiter finishes the ask itself.
    claimer = claim.({:ok, :never})
    await(:claimed)
    waiter = Task.async(fn -> Finished.once(table, key, fn -> {:ok, :mine} end) end)
    until(fn -> Process.info(claimer, :message_queue_len) == {:message_queue_len, 1} end)
    Process.exit(claimer, :kill)
    assert Task.await(waiter, :infinity) == {:ok, :mine}
    assert Finished.counted(table).count == 1
    assert Finished.once(table, key, fn -> flunk("finished again") end) == {:ok, :mine}

    # A claimer that finishes answers each asker waiting.
    :ets.delete(table, key)
    claimer = claim.({:ok, :shared})
    await(:claimed)

    waiters =
      for _ <- 1..3,
          do: Task.async(fn -> Finished.once(table, key, fn -> flunk("finished twice") end) end)

    until(fn -> Process.info(claimer, :message_queue_len) == {:message_queue_len, 3} end)
    send(claimer, :go)
    assert Enum.map(waiters, &Task.await(&1, :infinity)) == List.duplicate({:ok, :shared}, 3)
    assert Finished.counted(table).count == 2
  end

  # Measured 2026-11-23 in macaw_live (macaw_live#110): a 50,000-row entry walked as a
  # document cost 38,500,000 reductions, written out 2,840,000. Here at 5,000 rows.
  @tag verifies: "managers-process-key"
  test "a manager's key names its source's entry by its external form's digest: equal entries one key, entries that differ two, and an entry holding its rows digested at under a fifth of a document walk of them" do
    request = Request.new!(now: Series.now())

    rows = fn n ->
      for i <- 1..n, do: %{"t" => Series.now(), "v" => i * 1.0, "host" => "h#{i}"}
    end

    entry = {%{rows: rows.(5_000)}, nil}
    same = {%{rows: rows.(5_000)}, nil}
    other = {%{rows: rows.(4_999)}, nil}

    assert Manager.key("metrics", entry, request, true) ==
             Manager.key("metrics", same, request, true)

    refute Manager.key("metrics", entry, request, true) ==
             Manager.key("metrics", other, request, true)

    {written, digest} = Macaw.Data.Test.Work.reductions(fn -> Manager.entry_digest(entry) end)

    {walked, {:ok, _digest}} =
      Macaw.Data.Test.Work.reductions(fn -> Macaw.Layers.Document.digest(entry) end)

    assert {"metrics", ^digest, _reads, nil} = Manager.key("metrics", entry, request, true)
    assert written * 5 < walked, "written out #{written}, walked #{walked}"
  end
end
