defmodule Macaw.Data.Manager do
  @moduledoc """
  A source manager's process (spec/01 §6.4.6, dco-tek/macaw/macaw#108): the one owner of
  a source's data on a host, running the `Macaw.Data.Source.Manager` value. Moved from
  macaw_live's manager (dco-tek/macaw/macaw#478 decision 6a, #450, #461), so
  a headless pipeline runs a named source's manager with no macaw_live: what it took from
  macaw_live is its supervisor's (`Macaw.Data.Manager.Supervisor`) or a value passed in.

  - **One per source per host,** keyed (`key/4`) by the source's name, the digest of its
    entry in the host's sources (`entry_digest/1`), the digest of what every read asks
    (its `params` and `as_of`), and the viewer, `nil` for a source that declares itself
    `viewer_independent`, so a viewer-dependent source is never served across viewers.
    Started under the supervisor's `<name>.Managers`, `:transient`, by the first reader
    that finds none (`ensure/3`), and registered in its `Registry` with its table.
  - **A writer only.** It describes and subscribes its source, and runs each read its
    value plans (`take_reads/1`, `request/3`, the source's fetch, `answer/4` with what the
    read cost in reductions), each in a turn of its own under `<name>.Tasks`, bounded by
    `timeout:`, a failed one tried again after `tick:` doubled per failure up to 30 s. It
    buffers its source's pushes (`receive/2`) and drains them once per burst (a gap in
    them closed by the snapshot read the value plans, run as any read), polls a
    source that doesn't push every `tick:` (`poll/1`), and applies a change notice of its
    source's name (spec/01 §5), heard through the supervisor's `notify:`, as `notify/2`,
    a read of exactly what it names.
  - **A change detector** the supervisor's `detectors:` names for its source (spec/01
    §5) is made once the source is described and run in a turn every `every:` over the
    held slots, its notices applied as a writer's; a source it watches is never polled.
  - **It publishes** each change in its table (ETS, `read_concurrency`): the chunks put
    under `{id, write_seq}`, then one object of the index (its served facts the value's
    own, spec/01 §6.4.3), the held slots, the status and the params its reads ask, then
    the versions superseded deleted. A reader reads with `Macaw.Data.Manager.Reader.read/3`
    from the table alone, never calling the manager. The table's heir is the supervisor's
    `<name>.Tables`, which keeps it a grace past the manager's end, so a reader racing
    that end reads a whole table.
  - **It messages only the readers a change concerns:** after each publication, each
    process of a reader whose window covers a chunk put or dropped, of a reader whose
    window has become held, and of every reader when the status moved, is sent
    `{:macaw_data, :source, key, %{reader => status}}`, once per process.
  - **Lifetime:** while a reader is subscribed and `linger:` (5,000 ms) after the last
    leaves, then it stops and unsubscribes its source. A crashed manager is restarted by
    its supervisor; its readers' processes see its `:DOWN` and subscribe again.

  A reader is `{pid, name}`: the process it notifies and the reader's name there. A
  reader's process is monitored while it holds a reader, and its readers leave at its
  `:DOWN`.
  """

  use GenServer, restart: :transient

  alias Macaw.Data.{Delivery, Table}
  alias Macaw.Data.Source
  alias Macaw.Data.Source.{Change, Description, Detector, Ranges, Request, Subscriptions}
  alias Macaw.Data.Source.Manager, as: Value
  alias Macaw.Data.Clock
  alias Macaw.Data.Manager.{Budget, Finished}
  alias Macaw.Data.Manager.Supervisor, as: Sup

  @linger 5_000
  @backoff_max 30_000

  @typedoc """
  A manager's key: the source's name, its entry's digest, the digest of what every read
  asks, and the viewer's digest, `nil` for a viewer-independent source.
  """
  @type key :: {String.t(), String.t(), String.t(), String.t() | nil}

  @typedoc "A manager's status, as a monitor's reader's is: what a reader of it draws."
  @type status :: :loading | :live | :stale | {:down, term()}

  @doc """
  The key of the manager a reader of `name` reads (spec/01 §6.4.6): the source's name, the
  digest of its entry in the host's sources, the digest of the request's `params` and
  `as_of`, which every read asks, and the digest of its viewer unless the source declares
  itself `viewer_independent`. Everything else a request asks (its window, box, region,
  latest, order, budget and reducer) is finished by each reader from what the manager
  holds.
  """
  @spec key(String.t(), term(), Request.t(), boolean()) :: key()
  def key(name, entry, %Request{} = request, independent?) when is_binary(name) do
    viewer = if independent?, do: nil, else: digest({:viewer, request.viewer})
    reads = digest(%{params: request.params, as_of: request.as_of})
    {name, entry_digest(entry), reads, viewer}
  end

  # The kernel's digest of a term (`Macaw.Layers.Document.digest/1`), or, for a term it
  # can't digest (a viewer holding a PID, say), the SHA-256 of its external form: a key
  # need only be one for equal terms on its node.
  defp digest(term) do
    case Macaw.Layers.Document.digest(term) do
      {:ok, digest} ->
        digest

      {:error, _faults} ->
        :crypto.hash(:sha256, :erlang.term_to_binary(term)) |> Base.encode16(case: :lower)
    end
  end

  @doc """
  The digest of a source's entry in the host's sources, as a manager's key names it
  (spec/01 §6.4.6): the SHA-256 of its deterministic external form, lowercase hex. A manager
  is per node, so its key need only be one for equal entries on its node; an entry that
  holds its rows (an in-memory source of the host's own) is digested at the cost of
  writing it out once, never of walking each of its values as a document: a 50,000-row
  entry cost 38,500,000 reductions so, once for every key read, and costs 2,840,000
  written out (measured 2026-11-23, macaw_live#110).
  """
  @spec entry_digest(term()) :: String.t()
  def entry_digest(entry) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(entry, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  @doc """
  The manager of `key` under the supervisor `sup` (`Macaw.Data.Manager.Supervisor`'s name),
  started when none runs: `{:ok, pid}`, the one started first when two race, or
  `{:error, reason}`. `opts`: `entry:` (the source, or `{source, context}`), `params:`, `as_of:` and `viewer:` (what every
  read asks, the viewer `nil` for a viewer-independent source), the first reader's
  `clock:`, `tick:`, `timeout:` and `stale_after:`, and `linger:` (5,000 ms).
  """
  @spec ensure(atom(), key(), keyword()) :: {:ok, pid()} | {:error, term()}
  def ensure(sup, key, opts) when is_list(opts), do: ensure(sup, key, opts, 3)

  # A manager that ended leaves its `Registry` entry a moment after: a start that finds it
  # still taken and then gone tries again.
  defp ensure(_sup, _key, _opts, 0), do: {:error, :unregistered}

  defp ensure(sup, key, opts, tries) do
    case lookup(sup, key) do
      {:ok, pid, _table} ->
        {:ok, pid}

      :error ->
        child = {__MODULE__, [sup: sup, key: key] ++ opts}

        case DynamicSupervisor.start_child(Sup.child(sup, :managers), child) do
          {:ok, pid} ->
            {:ok, pid}

          :ignore ->
            case lookup(sup, key) do
              {:ok, pid, _table} -> {:ok, pid}
              :error -> ensure(sup, key, opts, tries - 1)
            end

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @doc """
  The manager of `key` and its table: `{:ok, pid, table}`, or `:error` for none running.
  Never calls the manager.
  """
  @spec lookup(atom(), key()) :: {:ok, pid(), :ets.tid()} | :error
  def lookup(sup, key) do
    case Registry.lookup(Sup.child(sup, :registry), {:manager, key}) do
      [{pid, table}] -> {:ok, pid, table}
      [] -> :error
    end
  end

  @doc """
  `reader`, `{pid, name}`, subscribed to `window` (a request's window: `nil` or `[from,
  to]`) with `budget`, or its window and budget moved when it is subscribed already:
  `:ok`, never waiting. The manager answers `reader`'s pid once its window is held.
  """
  @spec subscribe(pid(), {pid(), term()}, [term()] | nil, pos_integer() | nil) :: :ok
  def subscribe(manager, {pid, _name} = reader, window, budget)
      when is_pid(manager) and is_pid(pid) do
    send(manager, {:macaw_data, :subscribe, reader, window, budget})
    :ok
  end

  @doc "`reader` unsubscribed: `:ok`, never waiting."
  @spec unsubscribe(pid(), {pid(), term()}) :: :ok
  def unsubscribe(manager, {pid, _name} = reader) when is_pid(manager) and is_pid(pid) do
    send(manager, {:macaw_data, :unsubscribe, reader})
    :ok
  end

  @doc """
  The manager's present state: its key, status, publication version, readers by pid, the
  reads it made (`calls`) and the rows they answered (`rows`), the asks its readers
  finished and what finishing them cost (`finished`, `Finished.counted/1`),
  its value's `info/1`
  (chunks, bytes, held, stale, in flight, evicted, re-read), its push subscription's
  reference and position, the faults its source answered, its turns running and whether
  work waits in its mailbox. `{:ok, info}`, or `{:error, reason}` for a manager that ended
  or didn't answer within `timeout` (5,000 ms).
  """
  @spec info(pid(), timeout()) :: {:ok, map()} | {:error, term()}
  def info(manager, timeout \\ 5_000) when is_pid(manager), do: call(manager, :info, timeout)

  # A call to a manager: the request sent with a reply reference, the manager monitored,
  # and its answer, `{:error, {:down, reason}}` for one that ended, or `{:error,
  # :timeout}` past `timeout`. A reply after the deadline is a message the caller ignores.
  defp call(manager, request, timeout) do
    ref = Process.monitor(manager)
    send(manager, {:macaw_data, :call, request, {self(), ref}})

    receive do
      {:macaw_data, :reply, ^ref, answer} ->
        Process.demonitor(ref, [:flush])
        answer

      {:DOWN, ^ref, :process, _pid, reason} ->
        {:error, {:down, reason}}
    after
      timeout ->
        Process.demonitor(ref, [:flush])
        {:error, :timeout}
    end
  end

  @doc """
  The host's memory as its managers see it (spec/01 §6.4.6), read in the caller's process,
  never a manager's: `budget`, the supervisor's `memory:` (`nil` for none); `managers`,
  each manager's chunk bytes by key, as each last put them (only with a budget); `binary`, the BEAM's binary
  memory (`:erlang.memory(:binary)`), which counts a chunk until every process holding it
  has dropped it and been collected; and `holders`, the ten processes holding the most
  binary memory (`Macaw.Data.Manager.Budget.holders/1`), so a reader keeping evicted chunks
  alive is named. Each manager's evictions and reads of evicted slots again are its
  `info/2`'s `manager.evicted` and `manager.reread`.
  """
  @spec memory(atom()) :: %{
          budget: pos_integer() | nil,
          managers: %{key() => non_neg_integer()},
          binary: non_neg_integer(),
          holders: [map()]
        }
  def memory(sup) do
    %{
      budget: Budget.bytes(sup),
      managers: sup |> Budget.table() |> :ets.tab2list() |> Map.new(),
      binary: :erlang.memory(:binary),
      holders: Budget.holders(10)
    }
  end

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  # -- the process ------------------------------------------------------------------------

  @impl true
  def init(opts) do
    sup = Keyword.fetch!(opts, :sup)
    key = Keyword.fetch!(opts, :key)
    heir = Process.whereis(Sup.child(sup, :tables))

    heir = if is_pid(heir), do: {:heir, heir, {:manager, key}}, else: {:heir, :none}
    table = :ets.new(:macaw_live_manager, [:set, :public, {:read_concurrency, true}, heir])
    :ok = Finished.counting(table)

    case Registry.register(Sup.child(sup, :registry), {:manager, key}, table) do
      {:ok, _owner} ->
        {:ok, started(sup, key, table, opts)}

      {:error, {:already_registered, _pid}} ->
        # Never published, so no reader holds it.
        :ets.delete(table)
        :ignore
    end
  end

  defp started(sup, {name, _entry, _reads, _viewer} = key, table, opts) do
    # A change notice of its source's name refetches it once for all its readers (spec/01
    # §5), heard through the supervisor's transport, when it has one.
    _ = subscribe(Sup.option(sup, :notify), Sup.option(sup, :topic), name)

    state = %{
      sup: sup,
      key: key,
      name: name,
      entry: entry(Keyword.fetch!(opts, :entry)),
      params: Keyword.get(opts, :params, %{}),
      as_of: Keyword.get(opts, :as_of),
      viewer: Keyword.get(opts, :viewer),
      clock: Keyword.get(opts, :clock, {Macaw.Data.Clock.System, nil}),
      tick: Keyword.get(opts, :tick, 1_000),
      timeout: Keyword.get(opts, :timeout, 5_000),
      stale_after: Keyword.get(opts, :stale_after),
      linger: Keyword.get(opts, :linger, @linger),
      table: table,
      value: nil,
      description: nil,
      ref: nil,
      status: :loading,
      told: nil,
      index: nil,
      readers: %{},
      refused: %{},
      waiting: MapSet.new(),
      pages: %{},
      flight: %{},
      failures: 0,
      retrying: :read,
      timers: %{},
      work: false,
      calls: 0,
      rows: 0,
      last_ok: nil,
      errors: [],
      detector: detector(sup, name),
      told?: Sup.option(sup, :told?),
      every: nil,
      budget: Budget.bytes(sup),
      share: nil
    }

    {state, _nobody} = publish(state)
    state |> describe() |> lingering()
  end

  defp subscribe(nil, _topic, _name), do: :ok
  defp subscribe({module, arg}, topic, name), do: module.subscribe(arg, topic.(name))

  # A source as the host's sources map it: a source, or `{source, context}`.
  defp entry({%_{} = source, context}), do: {source, context}
  defp entry(%_{} = source), do: {source, nil}
  defp entry(other), do: {other, nil}

  @impl true
  def handle_info({:macaw_data, :subscribe, {pid, _name} = reader, window, budget}, state) do
    state = watch(state, pid)
    state = %{state | readers: Map.put(state.readers, reader, {window, budget})}
    state = %{state | waiting: MapSet.put(state.waiting, reader)}
    {:noreply, state |> unlinger() |> subscribed(reader) |> work()}
  end

  def handle_info({:macaw_data, :unsubscribe, reader}, state),
    do: {:noreply, state |> left([reader]) |> work()}

  def handle_info({:macaw_data, :call, request, from}, state) do
    {answer, state} = called(request, state)
    {pid, ref} = from
    send(pid, {:macaw_data, :reply, ref, answer})
    {:noreply, state}
  end

  # The burst of messages before it taken: drained, published and read once.
  def handle_info({:macaw_data, :work}, state), do: {:noreply, worked(%{state | work: false})}

  # A push of the source's subscription (spec/01 §4), buffered for the next drain.
  def handle_info({:macaw_source, ref, _message} = message, %{value: %Value{}} = state)
      when is_reference(ref) do
    case Value.receive(state.value, message) do
      {:ok, value} -> {:noreply, work(%{state | value: value})}
      :ignore -> {:noreply, state}
    end
  end

  # A writer's notice of the source's name (spec/01 §5): what it names read again, once a
  # burst.
  def handle_info({:macaw_data, :changed, name, what}, %{name: name, value: %Value{}} = state) do
    # A derived output's owner tells its manager when it has an output to read: a read it
    # answered `loading` waits for this, not for its backoff.
    state = if state.told?.(state.entry), do: unretry(state), else: state
    {:noreply, state |> noticed([%Change{source: name, what: what}]) |> work()}
  end

  # Chunks dropped under the budget: collected now the work that dropped them has returned.
  def handle_info({:macaw_data, :collect}, state) do
    :erlang.garbage_collect()
    {:noreply, state}
  end

  # Another manager found the host over its budget (spec/01 §6.4.6): this one to its share.
  def handle_info({:macaw_data, :budget}, %{value: %Value{}} = state),
    do: {:noreply, budgeted(state, :quiet)}

  def handle_info({:macaw_data, :timer, kind, token}, state) do
    case Map.fetch(state.timers, kind) do
      {:ok, {_timer, ^token}} ->
        state = %{state | timers: Map.delete(state.timers, kind)}

        # The linger passed with no reader: it stops, and `terminate/2` unsubscribes.
        if kind == :linger and state.readers == %{},
          do: {:stop, :normal, state},
          else: {:noreply, fired(state, kind)}

      _other ->
        {:noreply, state}
    end
  end

  # A turn answered: a describe or a read.
  def handle_info({ref, answer}, state)
      when is_reference(ref) and is_map_key(state.flight, ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, state |> landed(ref, answer) |> work()}
  end

  # A turn's liveness bound passed: killed, its read failed.
  def handle_info({:macaw_data, :turn_timeout, token}, state) do
    case Enum.find(state.flight, fn {_ref, turn} -> turn.token == token end) do
      {ref, %{pid: pid}} ->
        Process.demonitor(ref, [:flush])
        Process.exit(pid, :kill)
        {:noreply, state |> landed(ref, {:down, :timeout}) |> work()}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) when is_map_key(state.flight, ref),
    do: {:noreply, state |> landed(ref, {:down, {:crashed, reason}}) |> work()}

  # A reading page ended: its readers leave.
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    gone = for {^pid, _name} = reader <- Map.keys(state.readers), do: reader
    {:noreply, state |> left(gone) |> work()}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.ref, do: Source.unsubscribe(elem(state.entry, 0), state.ref)
    if state.budget, do: Budget.leave(state.sup, state.key)
    :ok
  end

  # -- calls --------------------------------------------------------------------------------

  defp called(:info, state) do
    value = state.value

    {{:ok,
      %{
        key: state.key,
        status: state.status,
        version: state.index && state.index.version,
        readers: state.readers |> Map.keys() |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)),
        calls: state.calls,
        rows: state.rows,
        held: if(value, do: Value.held(value), else: []),
        manager: if(value, do: Value.info(value)),
        ref: state.ref,
        position: if(value, do: Source.Push.position(Value.push(value))),
        errors: state.errors,
        turns: for({_ref, %{pid: pid}} <- state.flight, do: pid),
        work: state.work,
        finished: Finished.counted(state.table),
        memory: %{budget: state.budget, share: state.share}
      }}, state}
  end

  defp called(_request, state), do: {{:error, :unknown_call}, state}

  # -- readers ------------------------------------------------------------------------------

  defp watch(state, pid) do
    if Map.has_key?(state.pages, pid),
      do: state,
      else: %{state | pages: Map.put(state.pages, pid, Process.monitor(pid))}
  end

  # A reader's window put in the value, once described: subscribed, or moved; a window the
  # value refuses is the reader's own fault, drawn `down` (`{:request, faults}`).
  defp subscribed(%{value: nil} = state, _reader), do: state

  defp subscribed(state, reader) do
    {window, budget} = Map.fetch!(state.readers, reader)
    subs = Value.subscriptions(state.value)

    answer =
      if reader in Subscriptions.readers(subs),
        do: Value.move(state.value, reader, window, budget),
        else: Value.subscribe(state.value, reader, window, budget)

    case answer do
      {:ok, value} ->
        %{state | value: value, refused: Map.delete(state.refused, reader)}

      {:error, faults} ->
        {:ok, value} = Value.unsubscribe(state.value, reader)
        %{state | value: value, refused: Map.put(state.refused, reader, {:request, faults})}
    end
  end

  defp left(state, []), do: state

  defp left(state, gone) do
    value =
      Enum.reduce(gone, state.value, fn reader, value ->
        if value, do: elem(Value.unsubscribe(value, reader), 1), else: value
      end)

    readers = Map.drop(state.readers, gone)
    pids = for {pid, _name} <- Map.keys(readers), into: MapSet.new(), do: pid

    pages =
      for {pid, ref} <- state.pages, reduce: state.pages do
        pages ->
          if MapSet.member?(pids, pid) do
            pages
          else
            Process.demonitor(ref, [:flush])
            Map.delete(pages, pid)
          end
      end

    state = %{
      state
      | value: value,
        readers: readers,
        pages: pages,
        refused: Map.drop(state.refused, gone),
        waiting: Enum.reduce(gone, state.waiting, &MapSet.delete(&2, &1))
    }

    lingering(state)
  end

  # -- the work of a burst ------------------------------------------------------------------

  # Work asked: done once the messages before it are taken.
  defp work(%{work: true} = state), do: state

  defp work(state) do
    send(self(), {:macaw_data, :work})
    %{state | work: true}
  end

  # Everything buffered drained and published, the readers it concerns told, and the reads
  # the demand lacks started, unless a failure's backoff waits.
  defp worked(%{value: nil} = state) do
    {state, everyone} = publish(state)
    notified(state, everyone)
  end

  defp worked(state) do
    {source, context} = state.entry
    value = Value.drain(state.value, Source.describer(%{state.name => {source, context}}))
    {errors, value} = Value.take_errors(value)
    {publication, value} = Value.take(value)
    state = %{state | value: value, errors: Enum.take(state.errors ++ errors, -20)}
    state = published(state, publication)
    {state, everyone} = publish(state)
    state = notified(state, MapSet.union(MapSet.new(publication.readers), everyone))
    state = budgeted(state, :tell)
    state = if Map.has_key?(state.timers, :retry), do: state, else: read(state)
    polled(state)
  end

  # A publication put in the table: its chunks, then its index (with its served facts), the
  # held slots, the status and the params its reads ask, then the versions it superseded
  # deleted.
  defp published(state, %{put: put, superseded: superseded, index: index}) do
    if put != [], do: :ets.insert(state.table, for({id, seq, view} <- put, do: {{id, seq}, view}))

    moved? = state.index == nil or index.version != state.index.version or put != []
    state = if moved? or superseded != [], do: put_index(%{state | index: index}), else: state
    for {id, seq} <- superseded, do: :ets.delete(state.table, {id, seq})
    :ok = Finished.purge(state.table, superseded)
    state
  end

  # The status published when it moved since it last was, after the drain that answered
  # it, so a reader told is never ahead of what it reads: `{state, readers}`, every reader
  # to tell when it moved, with whatever else this burst tells them, once.
  defp publish(%{status: status, told: status} = state), do: {state, MapSet.new()}

  defp publish(state),
    do: {put_index(%{state | told: state.status}), MapSet.new(Map.keys(state.readers))}

  defp put_index(state) do
    held = if state.value, do: Value.held(state.value), else: []
    :ets.insert(state.table, {:index, state.index, held, state.status, asked(state)})
    state
  end

  # The params every read of this manager asks, as `Source.fetch/3` hands them to the
  # source, its description's defaults filled in: what a direct fetch's delivery states it
  # was answered for, which `Macaw.Data.Source.Manager.read/3` doesn't state (spec/01
  # §6.4.6).
  # They are the manager's key's, never captured from an answer.
  defp asked(%{description: %Description{params: params}, params: given}) do
    case Macaw.Data.Parameter.validate(params, given) do
      {:ok, filled} -> filled
      {:error, _faults} -> given
    end
  end

  defp asked(%{params: given}), do: given

  # Each page of a reader `concerned`, of one waiting whose window is now held, refused or
  # whose source can't answer, told once with each such reader's status; a reader still
  # waiting is told nothing, so it never reads a window before it is held.
  defp notified(state, concerned) do
    {ready, waiting} = Enum.split_with(state.waiting, &answered?(state, &1))
    waiting = MapSet.new(waiting)
    told = ready |> Enum.reduce(concerned, &MapSet.put(&2, &1)) |> MapSet.difference(waiting)
    tell(%{state | waiting: waiting}, told)
  end

  defp tell(state, readers) do
    readers
    |> Enum.filter(&Map.has_key?(state.readers, &1))
    |> Enum.group_by(&elem(&1, 0), fn {_pid, name} = reader ->
      {name, reader_status(state, reader)}
    end)
    |> Enum.each(fn {pid, statuses} ->
      send(pid, {:macaw_data, :source, state.key, Map.new(statuses)})
    end)

    state
  end

  defp reader_status(state, reader) do
    case Map.fetch(state.refused, reader) do
      {:ok, reason} -> {:down, reason}
      :error -> state.status
    end
  end

  # Whether a waiting reader is answered: its window held, refused, or its source unable
  # to answer it now (down, or a read that failed or passed its bound with nothing held).
  defp answered?(state, reader) do
    cond do
      Map.has_key?(state.refused, reader) -> true
      state.value == nil -> match?({:down, _}, state.status)
      held?(state, reader) -> true
      true -> match?({:down, _}, state.status) or state.failures > 0
    end
  end

  defp held?(state, reader) do
    case Subscriptions.range(Value.subscriptions(state.value), reader) do
      nil -> false
      range -> Ranges.covers?(Value.held(state.value), range)
    end
  end

  # The status moved, published at the next drain (`publish/1`).
  defp status(state, status), do: %{state | status: status}

  # -- turns ----------------------------------------------------------------------------------

  # The source described, and subscribed when it pushes, in a turn.
  defp describe(state) do
    {source, context} = state.entry
    owner = self()

    turn(state, :describe, fn ->
      with {:ok, %Description{} = description} <- Source.describe(source, context) do
        if :push in description.supports do
          case Source.subscribe(source, owner) do
            {:ok, ref} -> {:ok, description, ref}
            {:error, reason} -> {:error, {:subscribe, reason}}
          end
        else
          {:ok, description, nil}
        end
      end
    end)
  end

  # The reads the demand lacks, each in a turn. A snapshot read (`snapshot: true`, which the
  # value answers while a pushing source's holding asks one after a gap or a resolution
  # change, macaw_data#413) is run as any other: its request fetched and its answer taken
  # by `answer/4`, which the next drain hands in as the holding's snapshot.
  defp read(state) do
    {reads, value} = Value.take_reads(state.value)
    # The clock read once for the reads this burst makes, none when it makes none.
    now = if reads != [], do: Clock.now(state.clock)
    state = %{state | value: value}

    Enum.reduce(reads, state, fn read, state ->
      case Value.request(state.value, read, now) do
        {:ok, request} ->
          {source, _context} = state.entry
          description = state.description
          turn(state, {:read, read.id}, fn -> Source.fetch(source, description, request) end)

        {:error, faults} ->
          {:ok, value} = Value.answer(state.value, read.id, {:error, {:request, faults}})
          %{state | value: value}
      end
    end)
  end

  # Work in a turn of its own under `<name>.Tasks`, bounded by `timeout:` on the clock, the
  # bound armed before the work begins, so the clock moving while it runs can't carry the
  # bound later (macaw_live#37); the turn watches this process and stops at its end.
  defp turn(state, what, work) do
    tasks = Sup.child(state.sup, :tasks)
    owner = self()
    token = make_ref()

    timer =
      Clock.send_after(state.clock, self(), {:macaw_data, :turn_timeout, token}, state.timeout)

    task = Task.Supervisor.async_nolink(tasks, fn -> run(owner, work) end)
    turn = %{what: what, pid: task.pid, timer: timer, token: token}
    %{state | flight: Map.put(state.flight, task.ref, turn)}
  end

  defp run(owner, work) do
    watch = Process.monitor(owner)
    parent = self()
    tag = make_ref()

    {pid, ref} =
      spawn_monitor(fn ->
        answer = work.()
        {:reductions, spent} = Process.info(self(), :reductions)
        send(parent, {tag, answer, spent})
      end)

    receive do
      {^tag, answer, spent} ->
        Process.demonitor(ref, [:flush])
        {:ok, answer, spent}

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:down, {:crashed, reason}}

      {:DOWN, ^watch, :process, ^owner, _reason} ->
        Process.exit(pid, :kill)
        {:down, :shutdown}
    end
  end

  # A turn's answer taken.
  defp landed(state, ref, answer) do
    {%{what: what, timer: timer}, flight} = Map.pop(state.flight, ref)
    Clock.cancel(state.clock, timer)
    took(%{state | flight: flight}, what, answer)
  end

  defp took(state, :describe, {:ok, {:ok, description, ref}, _spent}) do
    viewer = if description.viewer_independent, do: nil, else: state.viewer
    # No sliding window is subscribed (a reader's window is resolved at its page's now),
    # so the value needs no now of its own.
    opts = [ref: ref, params: state.params, viewer: viewer]

    case Value.new(state.name, description, opts) do
      {:ok, value} ->
        state = %{state | value: value, description: description, ref: ref, failures: 0}
        state = Enum.reduce(Map.keys(state.readers), state, &subscribed(&2, &1))
        detecting(state)

      {:error, faults} ->
        if ref, do: Source.unsubscribe(elem(state.entry, 0), ref)
        state |> failed(:describe) |> status({:down, {:manager, faults}})
    end
  end

  defp took(state, :describe, {:ok, {:error, reason}, _spent}),
    do: state |> failed(:describe) |> status({:down, reason})

  defp took(state, :describe, {:down, reason}),
    do: state |> failed(:describe) |> status(down(state, reason))

  # A detector's poll: its notices applied, its state kept; a fault or a crash keeps the
  # state it had, the fault among the manager's errors.
  defp took(state, :detect, {:ok, {:ok, notices, %Detector{} = detector}, _spent}),
    do: polled(noticed(%{state | detector: detector}, notices))

  defp took(state, :detect, {:ok, {:error, reason, %Detector{} = detector}, _spent}),
    do:
      polled(%{
        state
        | detector: detector,
          errors: Enum.take(state.errors ++ [{:detect, reason}], -20)
      })

  defp took(state, :detect, {:down, reason}),
    do: polled(%{state | errors: Enum.take(state.errors ++ [{:detect, reason}], -20)})

  defp took(state, {:read, id}, {:ok, result, spent}) do
    {:ok, value} = Value.answer(state.value, id, result, measured: spent)
    state = %{state | value: value, calls: state.calls + 1}

    case result do
      {:ok, delivery} ->
        ms = Clock.monotonic_ms(state.clock)
        state = %{state | rows: state.rows + rows(delivery), failures: 0, last_ok: ms}
        state |> unretry() |> staling() |> status(:live)

      # A derived output not yet published: its readers drawn `loading`, read again when
      # its owner tells (or, should that never come, after the backoff).
      {:error, :loading} ->
        if state.told?.(state.entry),
          do: failed(state, :read),
          else: state |> failed(:read) |> status({:down, :loading})

      {:error, reason} ->
        state |> failed(:read) |> status({:down, reason})
    end
  end

  defp took(state, {:read, id}, {:down, reason}) do
    {:ok, value} = Value.answer(state.value, id, {:error, reason})
    state = %{state | value: value, calls: state.calls + 1}
    state |> failed(:read) |> status(down(state, reason))
  end

  # A turn past its bound or crashed: as `fetch/2` draws a hung fetch, a source that never
  # answered stays `loading`, and one that did keeps its status. A crash is a bug, never a
  # source's answer (spec/01 §6.4.6).
  defp down(%{status: status}, reason) when reason == :timeout or elem(reason, 0) == :crashed,
    do: status

  defp down(_state, reason), do: {:down, reason}

  defp rows(%Delivery{rows: %Table{} = table}), do: Table.size(table)
  defp rows(%Delivery{rows: rows}) when is_list(rows), do: length(rows)
  defp rows(_delivery), do: 0

  # A failure: tried again after `tick:` doubled per failure in a row, up to 30 s.
  defp failed(state, what) do
    failures = state.failures + 1
    ms = min(state.tick * Integer.pow(2, failures - 1), @backoff_max)
    arm(%{state | failures: failures}, :retry, ms, what)
  end

  defp unretry(state), do: disarm(state, :retry)

  # -- the host's memory budget -------------------------------------------------------------

  # The manager's bytes put in the host's budget (spec/01 §6.4.6); over its share, the chunks
  # no reader covers evicted down to it and the eviction published, its superseded rows
  # deleted, and the drop followed by a collection, so the binaries it held are freed now
  # rather than at this process's next collection: its heap holds the chunks' structure,
  # never their bytes, so the collection is short. The collection is its own message, run
  # once the work that dropped them has returned, since the work's frames still reference
  # the value it evicted from. `:tell` asks every other manager to do the same when the
  # host is over its budget.
  defp budgeted(%{budget: nil} = state, _tell), do: state
  defp budgeted(%{value: nil} = state, _tell), do: state

  defp budgeted(state, tell) do
    %{bytes: mine} = Value.info(state.value)

    state =
      case Budget.put(state.sup, state.key, mine, state.budget) do
        :fits ->
          %{state | share: nil}

        {:ok, share} ->
          {:ok, value} = Value.evict(state.value, share)
          {publication, value} = Value.take(value)
          state = published(%{state | value: value, share: share}, publication)
          state = notified(state, MapSet.new(publication.readers))
          %{bytes: left} = Value.info(state.value)
          _ = Budget.put(state.sup, state.key, left, state.budget)
          if left < mine, do: send(self(), {:macaw_data, :collect})
          state
      end

    if tell == :tell and Budget.over?(state.sup, state.budget), do: tell_budget(state)
    state
  end

  defp tell_budget(state) do
    registry = Sup.child(state.sup, :registry)

    for {key, _bytes} <- :ets.tab2list(Budget.table(state.sup)),
        key != state.key,
        [{pid, _table}] <- [Registry.lookup(registry, {:manager, key})],
        do: send(pid, {:macaw_data, :budget})

    :ok
  end

  # -- change detectors and notices -------------------------------------------------------

  # The detector the supervisor's `detectors:` names for the source (spec/01 §5), as
  # given, made once the source is described.
  defp detector(sup, name) do
    case Sup.option(sup, :detectors) do
      %{^name => given} -> {:given, given}
      _none -> nil
    end
  end

  # The source described: its detector made with the source and its context, `name:` the
  # source's and `axis: :holding` the holding's slots; one the behavior refuses is among
  # the errors, and the source polled as without one.
  defp detecting(%{detector: {:given, given}} = state) do
    {module, opts, every} = given(given, state.tick)
    {source, context} = state.entry

    opts =
      opts
      |> Keyword.put_new(:name, state.name)
      |> Enum.map(fn
        {:axis, :holding} -> {:axis, Value.subscriptions(state.value)}
        other -> other
      end)

    case Detector.new(module, source, context, opts) do
      {:ok, %Detector{} = detector} ->
        %{state | detector: detector, every: every}

      {:error, reason} ->
        %{state | detector: nil, errors: Enum.take(state.errors ++ [{:detector, reason}], -20)}
    end
  end

  defp detecting(state), do: state

  defp given({module, opts}, tick), do: {module, opts, tick}
  defp given({module, opts, extra}, tick), do: {module, opts, Keyword.get(extra, :every, tick)}

  defp detecting?(state), do: Enum.any?(state.flight, fn {_ref, turn} -> turn.what == :detect end)

  # Notices applied to the value, each what it names due a read (macaw_data's
  # `Source.Manager.notify/2`); the reads are planned at the next `work/1`, once.
  defp noticed(state, notices) do
    value =
      Enum.reduce(notices, state.value, fn %Change{} = change, value ->
        {:ok, value} = Value.notify(value, change)
        value
      end)

    %{state | value: value}
  end

  # -- timers ---------------------------------------------------------------------------------

  defp fired(%{retrying: :describe} = state, :retry), do: describe(state)
  defp fired(state, :retry), do: work(state)

  defp fired(%{value: %Value{}} = state, :poll) do
    {:ok, value} = Value.poll(state.value)
    work(%{state | value: value})
  end

  defp fired(%{value: %Value{}, detector: %Detector{} = detector} = state, :detect) do
    held = Value.held(state.value)
    turn(state, :detect, fn -> Detector.detect(detector, held) end)
  end

  defp fired(state, :stale) do
    if state.status == :live, do: work(status(state, :stale)), else: state
  end

  defp fired(state, _kind), do: state

  # A source that doesn't push is polled every `tick:` while a reader reads it, unless a
  # detector watches it, which is then run every `every:`.
  defp polled(%{detector: %Detector{}} = state) do
    cond do
      state.readers == %{} -> disarm(state, :detect)
      Map.has_key?(state.timers, :detect) or detecting?(state) -> state
      true -> arm(state, :detect, state.every)
    end
  end

  defp polled(%{description: %Description{supports: supports}} = state) do
    cond do
      :push in supports or state.readers == %{} -> disarm(state, :poll)
      state.told?.(state.entry) -> disarm(state, :poll)
      Map.has_key?(state.timers, :poll) -> state
      true -> arm(state, :poll, state.tick)
    end
  end

  defp polled(state), do: state

  # A live source unanswered past `stale_after:` is stale.
  defp staling(%{stale_after: nil} = state), do: state

  defp staling(state), do: arm(disarm(state, :stale), :stale, state.stale_after + 1)

  # Armed once, when the last reader leaves: a later leave that empties nothing (a reader
  # unsubscribed twice, say) keeps the linger it found, which counts from the last reader's
  # leaving, as the derived process's does (macaw_live#88). Re-armed, it moved later, and a
  # clock moved past the first was answered by a token no longer armed.
  defp lingering(%{readers: readers} = state) when readers == %{} do
    if Map.has_key?(state.timers, :linger),
      do: state,
      else: arm(state, :linger, state.linger)
  end

  defp lingering(state), do: state

  defp unlinger(state), do: disarm(state, :linger)

  defp arm(state, kind, ms, what \\ nil) do
    state = disarm(state, kind)
    token = make_ref()
    timer = Clock.send_after(state.clock, self(), {:macaw_data, :timer, kind, token}, ms)
    state = %{state | timers: Map.put(state.timers, kind, {timer, token})}
    if kind == :retry, do: %{state | retrying: what}, else: state
  end

  defp disarm(state, kind) do
    case Map.pop(state.timers, kind) do
      {{timer, _token}, timers} ->
        Clock.cancel(state.clock, timer)
        %{state | timers: timers}

      {nil, _timers} ->
        state
    end
  end
end
