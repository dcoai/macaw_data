defmodule Macaw.Data.BoundedTest do
  # A raise the bounded runner answers logs nothing at error level (spec/02 §6.4,
  # macaw_data#79). Not async: a capture holds every process's events while it runs, and
  # only a module run alone can say that no event in it came from somewhere else.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Macaw.Data.Bounded
  alias Macaw.Data.Derived.Sandbox
  alias Macaw.Data.Source.Conformance
  alias Macaw.Data.Test.Sources.Broken

  # The call's events, its runtime's report included. A raw process's crash report reaches
  # the handlers through the logger's proxy, after the caller has its answer; asked its
  # state, the proxy has handled every event sent to it before.
  defp logged(fun) do
    capture_log([level: :debug], fn ->
      send(self(), {:answer, fun.()})
      _ = :sys.get_state(:logger_proxy)
    end)
  end

  defp answer do
    receive do
      {:answer, answer} -> answer
    end
  end

  describe "a raise" do
    @tag verifies: "derived-runner-quiet-raise"
    test "a raise in a call, in a compile and in the bounded runner itself logs no error" do
      # A stored function's raises: arithmetic, a map read on an atom, a missing clause.
      for {source, args, module} <- [
            {"fn x -> 1 / x end", [0], ArithmeticError},
            {"fn m -> m.halt end", [:erlang], BadMapError},
            {"fn 1 -> 1 end", [2], FunctionClauseError}
          ] do
        {:ok, compiled} = Sandbox.compile(source)
        log = logged(fn -> Sandbox.run(compiled, args) end)

        assert answer() == {:error, :raised, module}
        refute log =~ "[error]", "#{source} logged:\n#{log}"
      end

      # A source the checker passes and the compiler refuses raises in the runner too.
      log = logged(fn -> Sandbox.compile("fn x -> <<x::utf8-size(8)>> end") end)
      assert {:error, [{nil, {:compile, message}}]} = answer()
      assert is_binary(message)
      refute log =~ "[error]", log

      # The runner itself, as the conformance kit calls it: a raise and a throw keep the
      # exit reason a raw process has, the exception and its stack.
      log = logged(fn -> Bounded.run(fn -> :erlang.error(:badarith) end, timeout: 1_000) end)
      assert {:down, {:badarith, [_ | _]}} = answer()
      refute log =~ "[error]", log

      log = logged(fn -> Bounded.run(fn -> throw(:x) end, timeout: 1_000) end)
      assert {:down, {{:nocatch, :x}, [_ | _]}} = answer()
      refute log =~ "[error]", log
    end

    @tag verifies: "conformance-errors"
    test "a source raising in the conformance kit is a finding, with no error logged" do
      log = logged(fn -> Conformance.check(:errors, Broken.new(:raises), []) end)

      assert [{:errors, {:raised, {:fetch, {:unreadable, _}}, {%ArgumentError{}, _}}} | _] =
               answer()

      refute log =~ "[error]", log
    end
  end

  describe "liveness: a call loading code is never hung (spec/02 §6.4; macaw_data#421)" do
    # Not async (the module is not), and this matters here: the code server is suspended
    # while a test runs, so every other process's first call of a module waits for it too.

    # A module on a code path of the test's own and not loaded: a call of it waits on the
    # code server, through `:error_handler.undefined_function/3`.
    defp unloaded(dir) do
      name = Module.concat(__MODULE__, "Unloaded#{System.unique_integer([:positive])}")
      [{module, beam}] = Code.compile_string("defmodule #{inspect(name)}, do: def(f, do: :f)")
      :code.purge(module)
      true = :code.delete(module)
      :code.purge(module)
      File.write!(Path.join(dir, "#{module}.beam"), beam)
      true = Code.prepend_path(dir)

      on_exit(fn ->
        Code.delete_path(dir)
        :code.purge(module)
        :code.delete(module)
      end)

      false = :code.is_loaded(module)
      module
    end

    # `thunk` under `Bounded.run/2` in a runner of its own, held until `:go`: its outcome
    # is sent as `{:outcome, runner, outcome}`.
    defp runner(thunk, opts) do
      me = self()

      spawn_link(fn ->
        receive do: (:go -> send(me, {:outcome, self(), Bounded.run(thunk, opts)}))
      end)
    end

    # A trace session on `runner`'s readings of its call, `Process.info(pid, [:status,
    # :reductions])`: one message each, from the moment it is on.
    defp readings(runner) do
      session = :trace.session_create(__MODULE__, self(), [])
      readings = [{[:_, [:status, :reductions]], [], []}]
      1 = :trace.function(session, {:erlang, :process_info, 2}, readings, [:global])
      on_exit(fn -> :trace.session_destroy(session) end)
      fn -> :trace.process(session, runner, true, [:call]) end
    end

    defp wait_on_code_server(pid) do
      case Process.info(pid, :current_function) do
        {:current_function, {:code_server, :call, 1}} -> :ok
        _other -> wait_on_code_server(pid)
      end
    end

    defp reading(runner) do
      receive do
        {:trace, ^runner, :call, {:erlang, :process_info, [_pid, [:status, :reductions]]}} ->
          :ok

        {:outcome, ^runner, outcome} ->
          flunk("stopped while loading code: #{inspect(outcome)}")
      end
    end

    # Readings are 10 ms apart at least (a `receive ... after` never times out early), so
    # with a bound of 5 ms any two readings of a call blocked between them span the bound:
    # a call read as blocked is stopped by the second such reading, and a third is never
    # taken. Three readings while it waits on the code server, and its answer once the
    # server runs, show the wait read as working, whatever the host's load.
    @tag :tmp_dir
    @tag verifies: "derived-runner-loading"
    test "a capped call waiting on the code server outlasts its timeout and answers", %{
      tmp_dir: dir
    } do
      module = unloaded(dir)
      me = self()

      call =
        runner(
          fn ->
            send(me, {:calling, self()})
            apply(module, :f, [])
          end,
          reductions: 100_000_000,
          timeout: 5
        )

      trace = readings(call)
      code_server = Process.whereis(:code_server)
      # Suspended by this process, so resumed by its exit too, should an assertion fail.
      true = :erlang.suspend_process(code_server)
      send(call, :go)
      callee = receive do: ({:calling, pid} -> pid)
      wait_on_code_server(callee)
      1 = trace.()
      for _ <- 1..3, do: reading(call)
      true = :erlang.resume_process(code_server)

      assert_receive {:outcome, ^call, {:ok, :f, _spent}}, 30_000
    end

    @tag verifies: "derived-runner-loading"
    test "a capped call blocked in a plain receive is still hung at the same timeout" do
      call =
        runner(fn -> receive(do: (:never_sent -> :ok)) end,
          reductions: 100_000_000,
          timeout: 5
        )

      send(call, :go)
      assert_receive {:outcome, ^call, :hung}, 30_000

      # And over several readings: each asks a waiting call's current function, which the
      # call pays for with a reduction of its own, and the asking is never taken for work.
      call =
        runner(fn -> receive(do: (:never_sent -> :ok)) end,
          reductions: 100_000_000,
          timeout: 50
        )

      send(call, :go)
      assert_receive {:outcome, ^call, :hung}, 30_000
    end
  end
end
