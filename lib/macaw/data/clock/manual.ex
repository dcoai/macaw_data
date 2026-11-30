defmodule Macaw.Data.Clock.Manual do
  @moduledoc """
  A manual clock for tests (spec/01 §6.5), shipped in `lib/` as test code the rules
  allowlist names: a test drives every debounce, tick, backoff and timeout with it and
  never sleeps (macaw spec/00 §4.4 rule 1).

      {:ok, clock} = Macaw.Data.Clock.Manual.start_link(at: ~U[2026-11-16 12:00:00Z])
      Macaw.Data.Clock.Manual.advance(clock, 250)

  It is a process holding the wall time, the monotonic milliseconds and the armed timers.
  `advance/2` moves both by `ms` and fires every timer due by then, in due order (two due
  at once in the order they were armed), each sent before `advance/2` answers. `set/2`
  moves the wall time alone; the monotonic time never goes back.

  Every call waits for the clock with no timeout of its own: a clock certain to answer is
  never a wall-clock budget, which a loaded suite outlasts (macaw_live#109), and a clock
  that never answers is the test's timeout's to report.
  """

  @behaviour Macaw.Data.Clock

  use GenServer

  @doc """
  Starts a manual clock at `at:` (a UTC `DateTime`, required): `{:ok, pid}`, or
  `{:error, [{[:at], :required}]}` / `{:error, [{[:at], {:type, :time}}]}`.
  """
  @spec start_link(keyword()) :: GenServer.on_start() | {:error, [Macaw.Layers.Fault.t()]}
  def start_link(opts) when is_list(opts) do
    case Keyword.fetch(opts, :at) do
      {:ok, %DateTime{} = at} -> GenServer.start_link(__MODULE__, at)
      {:ok, _other} -> {:error, [{[:at], {:type, :time}}]}
      :error -> {:error, [{[:at], :required}]}
    end
  end

  @doc "Moves the clock `ms` ahead, firing every timer due by then in due order: `:ok`."
  @spec advance(pid(), non_neg_integer()) :: :ok
  def advance(clock, ms) when is_integer(ms) and ms >= 0,
    do: GenServer.call(clock, {:advance, ms}, :infinity)

  @doc "Moves the wall time to `datetime`: `:ok`. Timers are on the monotonic time and stay."
  @spec set(pid(), DateTime.t()) :: :ok
  def set(clock, %DateTime{} = datetime),
    do: GenServer.call(clock, {:set, datetime}, :infinity)

  @doc "The timers armed and not fired or canceled, as `[{due_ms, pid, message}]` in due order."
  @spec pending(pid()) :: [{integer(), pid(), term()}]
  def pending(clock), do: GenServer.call(clock, :pending, :infinity)

  @doc "How many times the wall time has been read, so a test shows a pulse reads it once."
  @spec reads(pid()) :: non_neg_integer()
  def reads(clock), do: GenServer.call(clock, :reads, :infinity)

  @impl Macaw.Data.Clock
  def now(clock), do: GenServer.call(clock, :now, :infinity)

  @impl Macaw.Data.Clock
  def monotonic_ms(clock), do: GenServer.call(clock, :monotonic_ms, :infinity)

  @impl Macaw.Data.Clock
  def send_after(clock, pid, message, ms) when is_integer(ms) and ms >= 0,
    do: GenServer.call(clock, {:send_after, pid, message, ms}, :infinity)

  @impl Macaw.Data.Clock
  def cancel(clock, ref), do: GenServer.call(clock, {:cancel, ref}, :infinity)

  @impl GenServer
  def init(at), do: {:ok, %{now: at, ms: 0, armed: 0, timers: %{}, reads: 0}}

  @impl GenServer
  def handle_call(:now, _from, state), do: {:reply, state.now, %{state | reads: state.reads + 1}}
  def handle_call(:reads, _from, state), do: {:reply, state.reads, state}
  def handle_call(:monotonic_ms, _from, state), do: {:reply, state.ms, state}

  def handle_call({:send_after, pid, message, ms}, _from, state) do
    ref = make_ref()
    timer = {state.ms + ms, state.armed, pid, message}

    {:reply, ref, %{state | armed: state.armed + 1, timers: Map.put(state.timers, ref, timer)}}
  end

  def handle_call({:cancel, ref}, _from, state),
    do: {:reply, :ok, %{state | timers: Map.delete(state.timers, ref)}}

  def handle_call({:set, datetime}, _from, state), do: {:reply, :ok, %{state | now: datetime}}

  def handle_call({:advance, ms}, _from, state) do
    target = state.ms + ms

    {due, later} =
      Enum.split_with(state.timers, fn {_ref, {at, _n, _pid, _m}} -> at <= target end)

    for {_ref, {_at, _n, pid, message}} <-
          Enum.sort_by(due, fn {_ref, {at, n, _, _}} -> {at, n} end),
        do: send(pid, message)

    {:reply, :ok,
     %{state | ms: target, now: DateTime.add(state.now, ms, :millisecond), timers: Map.new(later)}}
  end

  def handle_call(:pending, _from, state) do
    pending =
      state.timers
      |> Map.values()
      |> Enum.sort_by(fn {at, n, _pid, _message} -> {at, n} end)
      |> Enum.map(fn {at, _n, pid, message} -> {at, pid, message} end)

    {:reply, pending, state}
  end
end
