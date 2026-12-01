defmodule Macaw.Data.Native do
  @moduledoc """
  The optional native kernels (spec/04 §1.7): Zig, compiled through Zigler when the build
  has a Zig of the version Zigler targets, or, while they are ported (macaw_data#476), Rust,
  compiled through Rustler when the build selects them and has a cargo; each reading a column's packed Arrow buffers in
  place and answering exactly what the step's Elixir path answers. Without them every step
  runs its Elixir path, with the same results.

  - **`loaded?/0`** is decided once, when the application starts, and held in
    `:persistent_term`, so a step asks it for free.
  - **`config :macaw_data, native: :optional | :required`**, default `:optional`:
    `:required` fails the build without the toolchain, and the application's start when the
    built kernels don't load; `:optional` warns at compile time and runs the Elixir path.
  - **The 1 ms rule:** a call over at most `sync_rows/0` rows runs on a normal scheduler,
    well within a millisecond; a larger one on a dirty CPU scheduler (`scheduler/1`).
  - **Counted on normal schedulers:** a call on a normal scheduler is charged a few
    reductions whatever its time, and one on a dirty scheduler is charged by its time, so
    `normal_schedulers/1` makes every call in its process on a normal scheduler for a
    statement of work in reductions with the kernels (spec/04 §1.7, macaw_data#60).
  """

  require Logger

  alias Macaw.Data.Native.Kernels
  alias Macaw.Data.Native.Kernels.Build

  @key {__MODULE__, :loaded?}
  @elixir {__MODULE__, :elixir}
  @normal {__MODULE__, :normal_schedulers}
  # The interface version the kernels answer (`abi/0`), so a stale library is not used.
  @abi 8
  # The CRC-32 of the kernels' sources in name order, as their `digest/0` computes it when
  # they compile (kernels.zig, or the crate's build.rs): the start refuses a library built
  # from other sources, which `abi` alone, bumped by hand, never sees (macaw_data#300). A file
  # kernels.zig leaves out of its digest makes the two differ, so it fails the start, never
  # quietly.
  @sources Build.sources()
  for file <- @sources, do: @external_resource(file)
  @digest @sources |> Enum.map(&File.read!/1) |> :erlang.crc32()
  # Which module this build compiled, the kernels or their stub, read when this one compiles:
  # a constant, so the start of a build without the kernels never reaches the probe. Read of
  # `Build`, which has no NIF, so compiling this module never loads the kernels' library.
  @built Build.built?()
  # The kernels this build's backend runs (`runs?/1`): every one under Zig, those ported so
  # far under Rust (macaw_data#476).
  @ported Build.ported()
  @sync_rows 8_192
  @finish_buckets 1_024
  @sync_entries 2_048

  @doc "Whether the native kernels are built and loaded: decided once, at the application's start."
  @spec loaded?() :: boolean()
  def loaded?, do: :persistent_term.get(@key, false)

  @doc """
  Whether a step in this process runs its kernels: they are loaded and the process is not
  inside `elixir/1`. Each step with a kernel asks this.
  """
  @spec active?() :: boolean()
  def active?, do: loaded?() and Process.get(@elixir) == nil

  @doc """
  `fun`'s result, every step in it run on its Elixir path, kernels loaded or not. The
  Elixir path is the reference a kernel is held equal to, and with no kernel in it a run's
  reductions count all its work.

  `fun` runs in a process of its own (`scope!/2`), which holds the scope's flag and ends
  with it, so no exit from `fun` leaves the caller's process on the Elixir path
  (macaw_data#101). Its reductions are that process's: a count of them is taken inside it,
  as `Macaw.Data.Test.Work.reductions(fun, native: :elixir)` takes it.
  """
  @spec elixir((-> result)) :: result when result: term()
  def elixir(fun) when is_function(fun, 0), do: scope!(:elixir, fun)

  @doc """
  `fun`'s result, every kernel call in it made on a normal scheduler, whatever its size:
  `scheduler/1` and `finish_scheduler/1` answer `:normal`, and `entry_limit/0` lifts the
  limit past which a normal `group_sum` call hands itself to a dirty one. The same kernel
  runs either way; only the scheduler changes.

  A kernel call on a normal scheduler is charged a fixed few reductions, whatever its
  time; one on a dirty CPU scheduler is charged by its time, about four a microsecond on
  the box #60 measured, so it counts more on a loaded host. A statement of work in
  reductions with the kernels, such as the frame's (spec/04 §1.5.1), is counted inside
  this scope, and `Macaw.Data.Test.Work` refuses a count with a dirty call in it. A call
  past the 1 ms rule then holds its scheduler longer than the rule allows, so this is for
  measuring, never for serving.

  `fun` runs in a process of its own (`scope!/2`), as in `elixir/1`, so no exit from it
  leaves the caller's process on normal schedulers; a count is taken inside that process,
  as `Macaw.Data.Test.Work.reductions(fun, native: :normal_schedulers)` takes it.
  """
  @spec normal_schedulers((-> result)) :: result when result: term()
  def normal_schedulers(fun) when is_function(fun, 0), do: scope!(:normal_schedulers, fun)

  @typedoc "A scope a function runs in: on the Elixir path, or with every kernel call normal."
  @type scope :: :elixir | :normal_schedulers

  @doc """
  `fun` run in a process spawned for it alone, holding `scope`'s flag and the caller's
  other one, its `$callers` and its minimum heap sizes: `{:ok, result}`, or `{:error,
  {:down, reason}}` when it raised, threw or exited, `reason` its exit reason (`{exception,
  stacktrace}` for a raise). The flag lives and ends with that process, so no exit from
  `fun` can leave it set in the caller (spec/04 §1.7, macaw_data#101): a flag put in the
  caller's dictionary and cleared after `fun` stayed set when a raise in `fun` was caught.
  `fun` must not depend on the caller's mailbox or `self()`. Nothing outlives it but a
  caller killed while it runs, which leaves it to finish alone.
  """
  @spec scope(scope(), (-> result)) :: {:ok, result} | {:error, {:down, term()}}
        when result: term()
  def scope(scope, fun) when scope in [:elixir, :normal_schedulers] and is_function(fun, 0) do
    parent = self()
    tag = make_ref()
    flags = flags(scope)
    callers = [parent | Process.get(:"$callers", [])]

    heaps =
      for key <- [:min_heap_size, :min_bin_vheap_size],
          do: {key, elem(Process.info(parent, key), 1)}

    {pid, monitor} =
      :proc_lib.spawn_opt(
        fn ->
          Process.put(:"$callers", callers)
          Enum.each(flags, fn {key, value} -> Process.put(key, value) end)
          send(parent, {tag, fun.()})
        end,
        [:monitor | heaps]
      )

    receive do
      {^tag, result} ->
        Process.demonitor(monitor, [:flush])
        {:ok, result}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, {:down, reason}}
    end
  end

  @doc """
  As `scope/2`, `fun`'s result alone; a raise, throw or exit in `fun` is passed on to the
  caller as it ended `fun`'s process: the exception with its stack trace, the thrown value,
  or the exit reason.
  """
  @spec scope!(scope(), (-> result)) :: result when result: term()
  def scope!(scope, fun) do
    case scope(scope, fun) do
      {:ok, result} ->
        result

      {:error, {:down, {exception, stacktrace}}} when is_exception(exception) ->
        reraise exception, stacktrace

      {:error, {:down, {{:nocatch, value}, stacktrace}}} ->
        :erlang.raise(:throw, value, stacktrace)

      {:error, {:down, reason}} ->
        exit(reason)
    end
  end

  @doc """
  The flags of `scope`, and whichever of the two the caller already holds, for the rest of
  the calling process: only for a process that ends with the scope, such as a counter's
  spawned run. `scope/2` is the scope for any other caller, since nothing clears the flag.

  A host that counts reductions in a process of its own enters the scope there, since
  `elixir/1` and `normal_schedulers/1` run their function in another process, whose work
  the count would miss (spec/04 §1.7, macaw_data#224). `Macaw.Data.Test.Work`'s counted
  run does the same. A scope outside `t:scope/0` is a `FunctionClauseError`, as at
  `scope/2`.

      iex> parent = self()
      iex> spawn(fn ->
      ...>   :ok = Macaw.Data.Native.enter(:elixir)
      ...>   :ok = Macaw.Data.Native.enter(:normal_schedulers)
      ...>   big = Macaw.Data.Native.sync_rows() + 1
      ...>   send(parent, {:counted, Macaw.Data.Native.active?(), Macaw.Data.Native.scheduler(big)})
      ...> end)
      iex> receive do: ({:counted, active?, scheduler} -> {active?, scheduler})
      {false, :normal}
      iex> Macaw.Data.Native.scheduler(Macaw.Data.Native.sync_rows() + 1)
      :dirty
  """
  @spec enter(scope()) :: :ok
  def enter(scope) when scope in [:elixir, :normal_schedulers] do
    Enum.each(flags(scope), fn {key, value} -> Process.put(key, value) end)
  end

  # The scope's flag and whichever of the two the caller already holds, so the scopes nest.
  defp flags(scope) do
    own = %{elixir: @elixir, normal_schedulers: @normal}[scope]
    held = for key <- [@elixir, @normal], Process.get(key) == true, do: {key, true}
    Enum.uniq([{own, true} | held])
  end

  @doc "Whether this build compiled the native kernels (the toolchain was present)."
  @spec built?() :: boolean()
  def built?, do: @built

  @doc "The `native:` setting this build was compiled under: `:optional` or `:required`."
  @spec mode() :: :optional | :required
  def mode, do: Build.mode()

  @doc false
  # The backend this build compiled the kernels from, `:zig` or `:rust`: this project's own
  # switch while the kernels move to Rust (`native_backend:`, macaw_data#476).
  @spec backend() :: :zig | :rust
  def backend, do: Build.backend()

  @doc false
  # Whether this build's kernels are loaded and run kernel `name`, or every kernel of a list:
  # every kernel under Zig; under Rust, those ported so far. A kernel its backend doesn't run
  # answers `:fallback`, so its step runs the Elixir path. The suite asks this where a test
  # holds a kernel, or a pipeline of them, to its own answer or cost.
  @spec runs?(atom() | [atom()]) :: boolean()
  def runs?(names) when is_list(names), do: Enum.all?(names, &runs?/1)
  def runs?(name) when is_atom(name), do: loaded?() and name in @ported

  @doc """
  The most rows a kernel call works on a normal scheduler, 8,192, one canonical chunk: a
  few nanoseconds a row, and at worst, every row its own bucket, about half a millisecond
  building the answer's terms, within the BEAM's 1 ms rule.
  """
  @spec sync_rows() :: pos_integer()
  def sync_rows, do: @sync_rows

  @doc """
  Where a kernel call over `rows` rows runs: `:normal` up to `sync_rows/0`, else `:dirty`;
  `:normal` inside `normal_schedulers/1`.
  """
  @spec scheduler(non_neg_integer()) :: :normal | :dirty
  def scheduler(rows) when rows <= @sync_rows, do: :normal
  def scheduler(_rows), do: if(normal?(), do: :normal, else: :dirty)

  @doc """
  The most buckets a finish kernel (`m4`'s columns, `lttb`'s selection) reads on a normal
  scheduler, #{@finish_buckets}. A bucket costs 50 to 60 ns of the scheduler thread's CPU
  idle, and up to 4.5 times that with other threads sharing its core and caches: at most
  about 300 ns measured with the suite running on the CI runners (spec/04 §4.5.4,
  macaw_data#432), so a call at the bound stays within a third of the BEAM's 1 ms rule. Past
  it the kernel runs on a dirty CPU scheduler.
  """
  @spec finish_buckets() :: pos_integer()
  def finish_buckets, do: @finish_buckets

  @doc """
  Where a finish kernel over `buckets` runs: `:normal` up to `finish_buckets/0`, else
  `:dirty`; `:normal` inside `normal_schedulers/1`.
  """
  @spec finish_scheduler(non_neg_integer()) :: :normal | :dirty
  def finish_scheduler(buckets) when buckets <= @finish_buckets, do: :normal
  def finish_scheduler(_buckets), do: if(normal?(), do: :normal, else: :dirty)

  @doc """
  The most entries, groups and their float exponents' sums, an exact sum by group
  (`group_sum`) answers on a normal scheduler, #{@sync_entries}: its scan is a few
  nanoseconds a row, but each entry of its answer is a few terms at tens of nanoseconds
  each, so a call answering more is handed, before any term is built, to a dirty CPU
  scheduler, within the BEAM's 1 ms rule.
  """
  @spec sync_entries() :: pos_integer()
  def sync_entries, do: @sync_entries

  @doc """
  The limit a normal `group_sum` call is given: `sync_entries/0`, past which it answers
  `:dirty` and is made again on a dirty scheduler; `0`, no limit, inside
  `normal_schedulers/1`.
  """
  @spec entry_limit() :: non_neg_integer()
  def entry_limit, do: if(normal?(), do: 0, else: @sync_entries)

  defp normal?, do: Process.get(@normal) == true

  @doc false
  # Kernel `name` called with `args` on `scheduler` (`scheduler/1`'s, `finish_scheduler/1`'s),
  # its answer read through `answer/3`. Every kernel call is made here. A kernel this build's
  # backend doesn't run (`runs?/1`) answers `:fallback`, which every caller reads as the
  # Elixir path's to answer.
  @spec kernel(atom(), [term()], :normal | :dirty) :: term()
  def kernel(name, args, :normal), do: answer(name, apply(Kernels, name, args), args)
  def kernel(name, args, :dirty), do: answer(name, apply(Kernels, dirty(name), args), args)

  defp dirty(:ladder), do: :ladder_dirty
  defp dirty(:m4_finish), do: :m4_finish_dirty
  defp dirty(:lttb_finish), do: :lttb_finish_dirty
  defp dirty(:group_sum), do: :group_sum_dirty
  defp dirty(:filter_mask), do: :filter_mask_dirty
  defp dirty(:take), do: :take_dirty
  defp dirty(:take_bits), do: :take_bits_dirty
  defp dirty(:extremes), do: :extremes_dirty

  @doc false
  # A kernel's answer (spec/04 §1.7, macaw_data#101). A kernel answers a fault as a term,
  # never as a Zig error: out of memory is `:fallback`, so the Elixir path answers instead;
  # any other fault, a buffer, piece or form the kernel can't read, is a defect in this
  # library's own packing, raised with the kernel's name and its arguments' shapes.
  @spec answer(atom(), term(), [term()]) :: term()
  def answer(_name, {:fault, :out_of_memory}, _args), do: :fallback
  def answer(name, {:fault, reason}, args), do: fault!(name, reason, args)
  def answer(_name, answer, _args), do: answer

  defp fault!(name, reason, args) do
    raise "native kernel #{name} answered the fault #{inspect(reason)} for arguments " <>
            "shaped #{inspect(Enum.map(args, &shape/1))}: the Elixir side packs every " <>
            "buffer it reads, so this is a defect here (spec/04 §1.7, macaw_data#101)"
  end

  defp shape(binary) when is_binary(binary), do: {:binary, byte_size(binary)}
  defp shape(list) when is_list(list), do: {:list, length(list)}
  defp shape(value) when is_number(value) or is_boolean(value) or is_atom(value), do: value
  defp shape(tuple) when is_tuple(tuple), do: {:tuple, tuple_size(tuple)}
  defp shape(_other), do: :term

  @doc false
  # At the application's start: whether the kernels loaded, held in `:persistent_term`. A
  # build under `native: :required` whose kernels don't load fails the start, with why.
  # A build without them is not probed: the stub, chosen at compile time, says so itself,
  # where its raise in the probe's process would log a crash report (macaw_data#76).
  @spec start() :: :ok | {:error, term()}
  def start do
    result = if @built, do: probe(), else: {:error, :not_built}
    :persistent_term.put(@key, result == :ok)
    settle(result, mode())
  end

  @doc false
  # What the start answers for a probe's result under the `native:` setting.
  @spec settle(:ok | {:error, term()}, :optional | :required) :: :ok | {:error, term()}
  def settle(:ok, _mode), do: :ok
  def settle({:error, reason}, :required), do: {:error, {:native_kernels, reason}}
  def settle({:error, :not_built}, :optional), do: :ok

  def settle({:error, reason}, :optional) do
    Logger.warning(
      "macaw_data: the native kernels were built but did not load " <>
        "(#{inspect(reason)}); every step runs its Elixir path (spec/04 §1.7)"
    )

    :ok
  end

  # The built kernels are asked their interface version and their sources' digest in a
  # process of its own, which sends them back and ends: a library that did not load raises
  # there, and the process's exit reason is the answer, with nothing caught.
  defp probe do
    parent = self()

    {pid, ref} =
      spawn_monitor(fn -> send(parent, {:abi, self(), Kernels.abi(), Kernels.digest()}) end)

    receive do
      {:abi, ^pid, abi, digest} ->
        receive do: ({:DOWN, ^ref, :process, ^pid, _normal} -> :ok)
        verdict(abi, digest)

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:error, reason}
    end
  end

  @doc false
  # Whether a library answering this interface version and digest is this build's: the
  # version first, as before, then the sources (macaw_data#300).
  @spec verdict(non_neg_integer(), non_neg_integer()) :: :ok | {:error, term()}
  def verdict(@abi, @digest), do: :ok
  def verdict(@abi, digest), do: {:error, {:stale, @digest, digest}}
  def verdict(abi, _digest), do: {:error, {:abi, abi, @abi}}

  @doc false
  # The digest of the sources this build compiled beside (`verdict/2`).
  @spec source_digest() :: non_neg_integer()
  def source_digest, do: @digest
end
