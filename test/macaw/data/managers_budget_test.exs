defmodule Macaw.Data.ManagersBudgetTest do
  # The host's memory budget for its managers (spec/01 §6.4.6), moved from macaw_live with
  # the managers (#450, #461), over the time series on the manual clock. Not async: it
  # reads the BEAM's binary memory, which every test shares.
  use ExUnit.Case, async: false

  import Macaw.Data.Test.Managers

  alias Macaw.Data.Clock.Manual
  alias Macaw.Data.Delivery
  alias Macaw.Data.Manager
  alias Macaw.Data.Manager.Reader
  alias Macaw.Data.Source.{Ranges, Request}
  alias Macaw.Data.Test.Series

  defp flush(tag) do
    receive do
      message when elem(message, 0) == tag -> [message | flush(tag)]
    after
      0 -> []
    end
  end

  defp slot(seconds_ago), do: div(DateTime.to_unix(Series.now()) - seconds_ago, 600)

  defp request(from, to) do
    now = Series.now()

    Request.new!(
      window: [DateTime.add(now, -from, :second), DateTime.add(now, -to, :second)],
      now: now
    )
  end

  @tag verifies: "managers-process-budget"
  test "under the host's budget a manager evicts only uncovered chunks, never a covered or open one; a holder of evicted chunks is named, and once it ends none holds them; a manager that ends leaves the budget" do
    host = start(memory: 50_000)
    entry = {%Series{n: 20_000, notify: self()}, nil}

    # Two hours read and left: no reader covers them.
    old = request(4 * 3_600, 2 * 3_600)
    # Read in a process of its own, so this test's frames never hold the rows.
    read =
      Task.async(fn ->
        match?({:ok, %Delivery{}}, window(host, "series", entry, old, timeout: 60_000))
      end)

    assert Task.await(read, :infinity)
    key = Manager.key("series", entry, old, true)
    {:ok, manager, _table} = Manager.lookup(host.sup, key)

    # A process keeping that read's rows: its chunks, as the table held them.
    me = self()

    keeper =
      spawn(fn ->
        {_status, %Delivery{} = kept} = Reader.read(host.sup, key, old)
        send(me, :kept)
        receive do: (:stop -> kept)
      end)

    await(:kept)

    # The last hour subscribed: read, held, covered, its open chunk among it.
    recent = request(3_600, 0)
    _status = subscribe(key, manager, :recent, recent)
    {:ok, info} = Manager.info(manager, :infinity)

    # Over the budget: the old slots evicted, the covered hour and its open chunk kept.
    assert info.manager.evicted > 0
    assert info.memory.share != nil
    refute Ranges.covers?(info.held, {slot(4 * 3_600), slot(2 * 3_600 + 600)})
    assert Ranges.covers?(info.held, {slot(3_600), slot(0)})
    assert {:live, %Delivery{}} = Reader.read(host.sup, key, recent)
    assert {:loading, nil} = Reader.read(host.sup, key, old)

    # The keeper is named: it holds the evicted chunks now that the table doesn't.
    memory = Manager.memory(host.sup)
    assert memory.budget == 50_000
    assert Map.has_key?(memory.managers, key)
    assert Enum.any?(memory.holders, &(&1.pid == keeper))

    # Its chunks' buffers (its binaries of 4 KB and more; smaller ones are names and
    # digests every reader shares), once it ends, are held by none of the managers'
    # processes: the table and the manager dropped them at eviction, so the BEAM frees
    # them with it.
    kept =
      for(
        {id, bytes, _refs} <- elem(Process.info(keeper, :binary), 1),
        bytes >= 4_096,
        into: MapSet.new(),
        do: id
      )

    assert MapSet.size(kept) > 0
    watch = Process.monitor(keeper)
    send(keeper, :stop)
    await({:DOWN, ^watch, :process, ^keeper, :normal})
    :erlang.garbage_collect()

    # The managers' processes: the manager, the supervisor's children and its turns, and
    # this test. (A tool tracing the run may hold a reference a moment; it is no reader.)
    tasks = Manager.Supervisor.child(host.sup, :tasks)

    runtime = [
      self(),
      manager | Supervisor.which_children(host.sup) |> Enum.map(&elem(&1, 1))
    ]

    runtime = runtime ++ Task.Supervisor.children(tasks)

    holding =
      for pid <- runtime,
          is_pid(pid),
          {:binary, binaries} <- [Process.info(pid, :binary)],
          {id, bytes, _refs} <- binaries,
          bytes > 64 and MapSet.member?(kept, id),
          uniq: true,
          do: pid

    assert holding == []

    # Its last reader gone and its linger passed, the manager ends and leaves the budget.
    down = Process.monitor(manager)
    :ok = Manager.unsubscribe(manager, {self(), :recent})
    {:ok, _info} = Manager.info(manager, :infinity)
    Manual.advance(host.clock, 5_000)
    await({:DOWN, ^down, :process, ^manager, :normal})
    refute Map.has_key?(Manager.memory(host.sup).managers, key)
    _ = flush(:series)
  end

  @tag verifies: "managers-process-budget"
  test "a budget that is no positive integer is the supervisor's fault; a manager's share is the whole budget while the host fits it, and in proportion to what it holds once over" do
    assert {:error, [{[:memory], {:type, :pos_integer}}]} =
             Manager.Supervisor.start_link(name: :nope, memory: 0)

    assert Manager.Budget.share(1_000, 300, 800) == 1_000
    assert Manager.Budget.share(1_000, 300, 1_500) == 200
  end
end
