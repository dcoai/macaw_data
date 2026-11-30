defmodule Macaw.Data.Clock do
  @moduledoc """
  The runtime's clock, a behavior over an argument (spec/01 §6.5), so a test's clock holds
  its state without a global. Moved from macaw_live with the source managers, which read
  it (dco-tek/macaw/macaw#478 decision 6a, #450, #460).

  **The runtime reads the clock in one place, the page, once per pulse** (spec/01 §6.2).
  That instant is the surface's now: every request's `now`, every cell's context `now` and
  every event's `time`. A source manager reads it once for the reads of a burst. No
  source, component, cell or turn reads a clock.

  A clock is given as `{module, arg}`: `{Macaw.Data.Clock.System, nil}`, the default, or
  `{Macaw.Data.Clock.Manual, clock}` in a test.
  """

  @typedoc "A clock as the runtime takes it: its module and its argument."
  @type t :: {module(), term()}

  @doc "The wall time, UTC."
  @callback now(arg :: term()) :: DateTime.t()

  @doc "Monotonic milliseconds, for debounces, ticks, backoffs and timeouts."
  @callback monotonic_ms(arg :: term()) :: integer()

  @doc "Sends `message` to `pid` after `ms` milliseconds; the timer's reference."
  @callback send_after(arg :: term(), pid(), message :: term(), ms :: non_neg_integer()) ::
              reference()

  @doc "Cancels a timer `send_after/4` armed; `:ok` whether or not it had fired."
  @callback cancel(arg :: term(), reference()) :: :ok

  @callbacks [now: 1, monotonic_ms: 1, send_after: 4, cancel: 2]

  @doc """
  Whether a value is a clock: `{module, arg}` of a loaded module exporting the four
  callbacks. A `clock:` that isn't one is `{[:clock], {:type, :clock}}`.
  """
  @spec clock?(term()) :: boolean()
  def clock?({module, _arg}) when is_atom(module) do
    Code.ensure_loaded?(module) and
      Enum.all?(@callbacks, fn {fun, arity} ->
        Macaw.Layers.Callback.exported?(module, fun, arity)
      end)
  end

  def clock?(_other), do: false

  @doc "The clock's wall time."
  @spec now(t()) :: DateTime.t()
  def now({module, arg}), do: module.now(arg)

  @doc "The clock's monotonic milliseconds."
  @spec monotonic_ms(t()) :: integer()
  def monotonic_ms({module, arg}), do: module.monotonic_ms(arg)

  @doc "A timer on the clock: `message` sent to `pid` after `ms`."
  @spec send_after(t(), pid(), term(), non_neg_integer()) :: reference()
  def send_after({module, arg}, pid, message, ms), do: module.send_after(arg, pid, message, ms)

  @doc "A timer canceled."
  @spec cancel(t(), reference()) :: :ok
  def cancel({module, arg}, ref), do: module.cancel(arg, ref)
end
