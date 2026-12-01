defmodule Macaw.Data.Test.Breadcrumb do
  @moduledoc """
  A trail of the tests a suite started and finished, written as it runs, so a VM that dies
  mid-suite leaves behind which tests were running (macaw_data#472, #457, #99).

  ExUnit names a test only when it reports it, and a VM that segfaults reports nothing:
  #99's crash left a job log of dots. This formatter writes a line when a test starts and
  another when it finishes, each with its own `write(2)`, unbuffered, so every line it has
  written is in the kernel's page cache and outlives the VM, whatever kills it. The tests
  started and not finished are the ones in flight: with async modules, several.

  It is a formatter, so it writes on ExUnit's events. ExUnit sends `:test_started` before it
  spawns the test's process, and the formatter runs at high priority, so a test's line is
  written as it starts, but not in the test's own process: a test that killed the VM
  within its first instants could die unnamed. `sync/0` waits until every event sent
  before it is written.

  Enabled where `MACAW_DATA_BREADCRUMBS` names a directory (CI's Zig `test` job,
  `test/test_helper.exs`). Each VM writes `breadcrumb-<os pid>.log` there, so the trail and
  a core dump named by the pid (`core.<pid>`) pair, and concurrent suites (the `stress`
  job) never share a file. `elixir ci/breadcrumb.exs DIR` reads them.

  The lines, tab-separated:

      suite	<seed>	<os pid>	<started, UTC>
      S	<module>	<test name>	<file>:<line>
      F	<module>	<test name>	<passed | failed | invalid | skipped | excluded>
      end	<tests finished>
  """
  use GenServer

  @variable "MACAW_DATA_BREADCRUMBS"

  @doc "The formatters to add: this one where `#{@variable}` names a directory, else none."
  @spec formatters() :: [module()]
  def formatters, do: if(System.get_env(@variable), do: [__MODULE__], else: [])

  @doc "Waits until every event the formatter was sent before this call is written."
  @spec sync() :: :ok
  def sync, do: GenServer.call(__MODULE__, :sync, :infinity)

  @doc "A name or a module as a field of a line: its tabs and line breaks become spaces."
  @spec field(atom() | String.t()) :: String.t()
  def field(name) when is_atom(name), do: name |> Atom.to_string() |> field()
  def field(name) when is_binary(name), do: String.replace(name, ["\t", "\r", "\n"], " ")

  @impl true
  def init(opts) do
    Process.flag(:priority, :high)
    true = Process.register(self(), __MODULE__)
    dir = System.fetch_env!(@variable)
    :ok = File.mkdir_p(dir)
    pid = System.pid()
    {:ok, io} = File.open(Path.join(dir, "breadcrumb-#{pid}.log"), [:write, :raw, :binary])
    started = DateTime.utc_now() |> DateTime.to_iso8601()
    :ok = write(io, ["suite", to_string(opts[:seed]), pid, started])
    {:ok, %{io: io, finished: 0}}
  end

  @impl true
  def handle_call(:sync, _from, state), do: {:reply, :ok, state}

  @impl true
  def handle_cast({:test_started, %ExUnit.Test{} = test}, state) do
    :ok = write(state.io, ["S", inspect(test.module), field(test.name), where(test.tags)])
    {:noreply, state}
  end

  def handle_cast({:test_finished, %ExUnit.Test{} = test}, state) do
    :ok = write(state.io, ["F", inspect(test.module), field(test.name), outcome(test.state)])
    {:noreply, %{state | finished: state.finished + 1}}
  end

  def handle_cast({:suite_finished, _times}, state) do
    :ok = write(state.io, ["end", to_string(state.finished)])
    {:noreply, state}
  end

  def handle_cast(_event, state), do: {:noreply, state}

  defp write(io, fields), do: :file.write(io, [Enum.intersperse(fields, "\t"), "\n"])

  defp where(%{file: file, line: line}), do: "#{Path.relative_to_cwd(file)}:#{line}"
  defp where(_tags), do: "?"

  defp outcome(nil), do: "passed"
  defp outcome({state, _}), do: Atom.to_string(state)
end
