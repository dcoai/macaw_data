defmodule Macaw.Data.Manager.Finished do
  @moduledoc """
  Identical asks finished once (spec/01 §6.4.6, dco-tek/macaw/macaw#108 "Reader workers"):
  a window a reader asks of a manager's table, finished for its request, is computed by
  the first process to ask it and read by every other asking it meanwhile or after, in
  the manager's table under `{:finished, ask, inputs, served}`:

  - `ask`, the request as finishing reads it (its window, box, region, latest, order,
    budget and reducer; never its `now`, viewer or subscription, which finishing doesn't
    read, and whose params, as-of and viewer the manager's key already names);
  - `inputs`, the `{id, seq}` of every published chunk the window reads, each naming one
    content for the table's life, so an entry is valid exactly while its inputs are
    published;
  - `served`, the index's served facts that `Macaw.Data.Source.Manager.read/3` states and
    the chunks don't carry (spec/01 §6.4.3), which an answer can move without
    moving a chunk's contents: the slot ranges a capped answer, or one the source reduced
    itself, last held, and the holding's stale, note, resolution and `complete_until`.
    Never its position, which every push moves: the finished window states the position
    it was first finished at.

  **The worker is the first asker's own process,** most often a short-lived one (a
  turn of a host's, a proof): it claims the ask with `:ets.insert_new/2`,
  finishes it, puts the result in its entry and answers each process that asked
  meanwhile. Another asker finds the entry finished and reads it, or finds it claimed and
  waits for the claimer's answer, or the claimer's end (it then takes the ask over). A
  one-off ask is finished in its asker's own process, as before, at the cost of one
  `insert_new`. An entry holds no chunk past its inputs' publication: the manager deletes
  the entries whose inputs a publication superseded (`purge/2`), and a claimer finishing
  after that deletes its own (`run/3`).
  """

  alias Macaw.Data.Source.{Request, Subscriptions}
  alias Macaw.Data.Source.Manager.Index

  @served [:capped, :reduced_by, :stale, :note, :resolution, :complete_until]

  @typedoc "An entry's key: `{:finished, ask, inputs, served}`."
  @type key :: {:finished, Request.t(), [{term(), non_neg_integer()}], map()}

  @doc """
  The key of `request`'s window over `index`, with the index's served facts but its
  position.
  """
  @spec key(Index.t(), Request.t()) :: key()
  def key(%Index{served: served} = index, %Request{} = request) do
    ask = %{request | now: nil, viewer: nil, subscription: nil}
    {:finished, ask, inputs(index, request.window), Map.take(served, @served)}
  end

  # The published chunks a window reads, as `Macaw.Data.Source.Manager.read/3` reads them.
  defp inputs(%Index{chunks: chunks} = index, window) do
    wanted = wanted(index, window)
    for {k, id, seq} <- chunks, wanted.(k), do: {id, seq}
  end

  defp wanted(%Index{whole: true}, _window), do: fn _k -> true end
  defp wanted(%Index{}, nil), do: fn _k -> true end

  defp wanted(%Index{axis: axis}, window) do
    {lo, hi} = Subscriptions.slots_of(axis, window, :outer)
    fn k -> k != nil and (lo == nil or k >= lo) and (hi == nil or k < hi) end
  end

  @doc """
  The result of `key` in `table`, `compute`d once: read from its entry when finished,
  waited for when another process is finishing it, else finished here by `compute`, which
  answers `{:ok, delivery}`, `{:error, faults}` (both kept) or `{:error, {:missing, id,
  seq}}` (a chunk superseded under the read, not kept: its asker reads the fresh index).
  """
  @spec once(:ets.tid(), key(), (-> term())) :: term()
  def once(table, key, compute) when is_function(compute, 0) do
    case :ets.lookup(table, key) do
      [{^key, {:done, result}}] ->
        result

      [{^key, {:running, pid}}] ->
        wait(table, key, pid, compute)

      [] ->
        if :ets.insert_new(table, {key, {:running, self()}}),
          do: run(table, key, compute),
          else: once(table, key, compute)
    end
  end

  # Finished here: kept unless a chunk went missing under it, and dropped again when the
  # manager superseded an input meanwhile; each process that asked meanwhile answered.
  defp run(table, {:finished, _ask, inputs, _served} = key, compute) do
    {:reductions, before} = Process.info(self(), :reductions)
    result = compute.()
    {:reductions, spent} = Process.info(self(), :reductions)
    count(table, kept?(result), spent - before)

    if kept?(result) do
      :ets.insert(table, {key, {:done, result}})
      unless Enum.all?(inputs, &:ets.member(table, &1)), do: :ets.delete(table, key)
    else
      :ets.delete_object(table, {key, {:running, self()}})
    end

    answer(key, result)
    result
  end

  defp kept?({:error, {:missing, _id, _seq}}), do: false
  defp kept?(_result), do: true

  defp answer(key, result) do
    receive do
      {:macaw_data, :finish_wait, ^key, reply} ->
        send(reply, {:macaw_data, :finished, reply, result})
        answer(key, result)
    after
      0 -> :ok
    end
  end

  # Waiting for the claimer: asked through an alias, so an answer after this process has
  # what it needs is dropped, never left in its mailbox; the entry looked at again after
  # asking, since the claimer may have answered every asker before this one asked.
  defp wait(table, key, pid, compute) do
    watch = Process.monitor(pid)
    reply = Process.alias([:explicit_unalias])
    send(pid, {:macaw_data, :finish_wait, key, reply})

    case :ets.lookup(table, key) do
      [{^key, {:done, result}}] ->
        settle(watch, reply)
        result

      _claimed ->
        receive do
          {:macaw_data, :finished, ^reply, result} ->
            settle(watch, reply)
            if kept?(result), do: result, else: once(table, key, compute)

          {:DOWN, ^watch, :process, ^pid, _reason} ->
            Process.unalias(reply)
            flush(reply)
            :ets.delete_object(table, {key, {:running, pid}})
            once(table, key, compute)
        end
    end
  end

  defp settle(watch, reply) do
    Process.demonitor(watch, [:flush])
    Process.unalias(reply)
    flush(reply)
  end

  defp flush(reply) do
    receive do
      {:macaw_data, :finished, ^reply, _result} -> :ok
    after
      0 -> :ok
    end
  end

  @doc """
  `table` counting its finishes: the manager's, when it makes its table.
  """
  @spec counting(:ets.tid()) :: :ok
  def counting(table) do
    true = :ets.insert(table, {:finishes, :counters.new(2, [:write_concurrency])})
    :ok
  end

  @doc """
  How many asks `table`'s readers finished, and the reductions finishing took (a finish
  tried again on a fresh index among them):
  `%{count: n, reductions: r}`, each since the table was made.
  """
  @spec counted(:ets.tid()) :: %{count: non_neg_integer(), reductions: non_neg_integer()}
  def counted(table) do
    counters = :ets.lookup_element(table, :finishes, 2)
    %{count: :counters.get(counters, 1), reductions: :counters.get(counters, 2)}
  end

  # A finish counted when kept (one that found a chunk superseded under it is tried again
  # on the fresh index, and is no window finished); its reductions always.
  defp count(table, kept?, reductions) do
    counters = :ets.lookup_element(table, :finishes, 2)
    if kept?, do: :counters.add(counters, 1, 1)
    :counters.add(counters, 2, reductions)
  end

  @doc """
  The entries of `table` whose inputs include a chunk `superseded` names, deleted: the
  manager's, after a publication.
  """
  @spec purge(:ets.tid(), [{term(), non_neg_integer()}]) :: :ok
  def purge(_table, []), do: :ok

  def purge(table, superseded) do
    gone = MapSet.new(superseded)
    spec = [{{{:finished, :_, :_, :_}, :_}, [], [{:element, 1, :"$_"}]}]

    for {:finished, _ask, inputs, _served} = key <- :ets.select(table, spec),
        Enum.any?(inputs, &MapSet.member?(gone, &1)),
        do: :ets.delete(table, key)

    :ok
  end
end
