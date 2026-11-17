defmodule Macaw.Data.MonitorShareTest do
  @moduledoc """
  `Macaw.Data.Monitor.share/1` (spec/01 §6.3, macaw_data#323): a monitor sent to another
  process carries a copy of each table's structure for every place the table occurs, a
  pool's holding, its answers and each reader's delivery; shared again, it is the value
  it was, `==`, and its words no longer grow with its readers.
  """
  use ExUnit.Case, async: true

  alias Macaw.Data.{Monitor, Table}
  alias Macaw.Data.Source.Static

  @rows 20_000

  defp monitor(readers, budget \\ fn _name -> 2 * @rows end) do
    table =
      Table.new!([
        {"t", :number, Enum.to_list(1..@rows)},
        {"v", :number, Enum.map(1..@rows, &(&1 * 0.5))}
      ])

    readers = Map.new(1..readers, &{&1, [source: :s, ask: [budget: budget.(&1)]]})
    {:ok, monitor} = Monitor.new(%{s: Static.new!(table)}, readers)
    {:ok, monitor} = Monitor.tick(monitor, now: 0, at: ~U[2026-11-01 00:00:00Z])
    monitor
  end

  # The monitor sent to a process of its own, which answers its words as received and
  # shared, the shared monitor (copied apart again by the answer) and what `look` reads of
  # it there.
  defp sent(monitor, look \\ fn _shared -> nil end) do
    parent = self()

    pid =
      spawn_link(fn ->
        receive do
          {:monitor, received} ->
            shared = Monitor.share(received)
            sizes = {:erts_debug.size(received), :erts_debug.size(shared)}
            send(parent, {:sent, sizes, shared, look.(shared)})
        end
      end)

    send(pid, {:monitor, monitor})

    receive do
      {:sent, {received, shared}, monitor, looked} -> {received, shared, monitor, looked}
    end
  end

  describe "share/1 (spec/01 §6.3; #323)" do
    @tag verifies: "monitor-share"
    test "a monitor sent with N readers, shared, no longer grows with N and is the same value" do
      one = monitor(1)
      eight = monitor(8)
      chunks = one |> Monitor.deliveries() |> Map.fetch!(1) |> Map.fetch!(:rows) |> Table.chunks()
      assert length(chunks) >= 3
      assert Map.keys(Monitor.status(eight)) == Enum.to_list(1..8)
      assert Enum.all?(Monitor.status(eight), fn {_name, status} -> status == :live end)

      {received1, shared1, back1, nil} = sent(one)
      {received8, shared8, back8, nil} = sent(eight)

      assert back1 == one
      assert back8 == eight
      assert Monitor.share(eight) == eight

      # A copy of each chunk's structure for each reader as sent, and a reader's own
      # entries only, shared, as the monitor before its send: measured 2026-11-17 over
      # 20,000 rows in 3 chunks, 2,440 and 5,198 words sent at 1 and 8 readers (394 a
      # reader), 1,391 and 1,622 shared (33 a reader, as unsent); over 50,000 rows in 7
      # chunks, 790 a reader sent and 33 shared.
      assert received8 - received1 > 7 * 100 * length(chunks)
      assert shared8 - shared1 <= 7 * 64
      assert shared8 - shared1 <= :erts_debug.size(eight) - :erts_debug.size(one) + 7 * 8
    end

    @tag verifies: "monitor-share"
    test "a table equal to another is one term, its chunks with it, and unequal ones are kept" do
      look = fn shared ->
        deliveries = Monitor.deliveries(shared)
        [a, b, c] = for name <- 1..3, do: deliveries[name]
        held = shared |> Monitor.held() |> Map.fetch!(1)
        pairs = Enum.zip(Table.chunks(held.rows), Table.chunks(a.rows))

        %{
          deliveries: :erts_debug.same(a, b) and :erts_debug.same(b, c),
          equal: Table.equal?(held.rows, a.rows),
          chunks: Enum.all?(pairs, fn {{x, _, _}, {y, _, _}} -> :erts_debug.same(x, y) end)
        }
      end

      {_received, _shared, _back, looked} = sent(monitor(3), look)
      assert looked == %{deliveries: true, equal: true, chunks: true}

      # A reader reduced to its own budget holds a table of its own, kept as it is.
      mixed = monitor(3, fn name -> if name == 3, do: 50, else: 2 * @rows end)
      shared = Monitor.share(mixed)
      assert shared == mixed
      assert Table.size(Monitor.deliveries(shared)[3].rows) <= 50
      assert Table.size(Monitor.deliveries(shared)[1].rows) == @rows
    end
  end
end
