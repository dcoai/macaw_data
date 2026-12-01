defmodule Macaw.Data.NativeTest do
  # Not async: the panic test starts a second BEAM, whose load would stretch the async
  # tests that trace calls into the window of #37's race.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Macaw.Data.Native
  alias Macaw.Data.Native.Toolchain

  doctest Native, only: [enter: 1]

  # The panicking kernel exists where the build has the toolchain.
  @panics Code.ensure_loaded?(Macaw.Data.Test.NativePanic)

  describe "loading" do
    @tag verifies: "operations-native-loaded"
    test "loaded? is decided at start and held in persistent_term, true exactly when built" do
      assert is_boolean(Native.loaded?())
      assert Native.loaded?() == :persistent_term.get({Native, :loaded?})
      assert Native.loaded?() == Native.built?()
      assert Native.mode() in [:optional, :required]

      # Built under `:required`, as CI's toolchain job is, the kernels must have loaded.
      if Native.mode() == :required, do: assert(Native.loaded?())

      # A start whose probe fails: `:required` refuses, `:optional` runs the Elixir path.
      assert Native.settle({:error, :boom}, :required) == {:error, {:native_kernels, :boom}}
      assert Native.settle({:error, :not_built}, :optional) == :ok
      assert Native.settle(:ok, :required) == :ok
    end

    @tag verifies: "operations-native-stale"
    test "a library built from other sources is refused as stale, and Mix never loads the NIF module to ask about the toolchain" do
      digest = Native.source_digest()
      assert digest in 0..0xFFFF_FFFF

      # The library this run loaded is the one built from these sources.
      if Native.loaded?(), do: assert(Native.Kernels.digest() == digest)

      # The verdict: this build's version and digest, a stale library, an older interface.
      {abi, other} = {8, Bitwise.bxor(digest, 1)}
      assert Native.verdict(abi, digest) == :ok
      assert Native.verdict(abi, other) == {:error, {:stale, digest, other}}
      assert Native.verdict(abi - 1, digest) == {:error, {:abi, abi - 1, abi}}

      assert Native.settle({:error, {:stale, digest, other}}, :required) ==
               {:error, {:native_kernels, {:stale, digest, other}}}

      log =
        capture_log(fn ->
          assert Native.settle({:error, {:stale, digest, other}}, :optional) == :ok
        end)

      assert log =~ "did not load" and log =~ ":stale"

      # The toolchain is asked of a module with no NIF: Mix loads every module defining
      # __mix_recompile__?/0 before it compiles, and the kernels' would load the previous
      # library, which the rebuilt one then bound (macaw_data#300).
      Code.ensure_loaded!(Native.Kernels)
      refute function_exported?(Native.Kernels, :__mix_recompile__?, 0)
      Code.ensure_loaded!(Native.Kernels.Build)
      assert Native.Kernels.Build.__mix_recompile__?() == false
    end
  end

  describe "the native: setting" do
    @tag verifies: "operations-native-config"
    test "the toolchain and the setting decide the build: built, skipped with a warning, or failed" do
      assert Toolchain.decide({:ok, "/zig"}, :optional) == :build
      assert Toolchain.decide({:ok, "/zig"}, :required) == :build

      assert {:skip, warning} = Toolchain.decide({:absent, "no Zig"}, :optional)
      assert warning =~ "Elixir path" and warning =~ "no Zig"

      assert {:fail, message} = Toolchain.decide({:absent, "no Zig"}, :required)
      assert message =~ "native: :required" and message =~ "no Zig"

      assert {:fail, _} = Toolchain.decide({:ok, "/zig"}, :fast)

      # The toolchain this build found answers in the same shape.
      assert match?({:ok, _}, Toolchain.detect()) or match?({:absent, _}, Toolchain.detect())
      assert match?({:ok, _}, Toolchain.detect()) == Native.built?()
    end
  end

  describe "the staging directory" do
    @tag verifies: "operations-native-staged"
    test "a build stages the kernels under its own build path unless ZIGLER_STAGING_ROOT names a root" do
      assert Toolchain.staging_root("/b/_build/test", nil) == "/b/_build/test/zigler"
      assert Toolchain.staging_root("/b/_build/test", "") == "/b/_build/test/zigler"
      assert Toolchain.staging_root("/b/_build/test", "/cache/zigler") == "/cache/zigler"

      # Built with the toolchain, this build staged its kernels in its own path.
      if Native.built?() do
        root =
          Toolchain.staging_root(Mix.Project.build_path(), System.get_env("ZIGLER_STAGING_ROOT"))

        assert File.regular?(Path.join([root, "Elixir.Macaw.Data.Native.Kernels", "build.zig"]))
      end
    end
  end

  describe "the scheduler" do
    @tag verifies: "operations-native-scheduler"
    test "a call over at most sync_rows rows, one canonical chunk, runs on a normal scheduler, a larger one dirty" do
      assert Native.sync_rows() == 8192
      assert Native.scheduler(0) == :normal
      assert Native.scheduler(8192) == :normal
      assert Native.scheduler(8193) == :dirty
      assert Native.scheduler(16_384) == :dirty
    end
  end

  describe "the Elixir path on request" do
    @tag verifies: "operations-native-elixir"
    test "inside elixir/1 no step runs a kernel, so reductions count the step's whole work" do
      assert Native.active?() == Native.loaded?()
      assert Native.elixir(fn -> Native.active?() end) == false
      assert Native.active?() == Native.loaded?()

      table =
        Macaw.Data.Table.new!([
          {"t", :number, Enum.to_list(1..2000)},
          {"v", :number, List.duplicate(1.0, 2000)}
        ])

      [view] = Macaw.Data.Table.chunks(table)
      bound = %{x: "t", y: "v", x_name: "t", y_name: "v", kind: :linear}
      partial = fn -> Macaw.Data.Operations.Transforms.Ladder.partial(view, bound, 3, "m4") end

      {elixir, walked} = Macaw.Data.Test.Work.reductions(partial, native: :elixir)
      {native, answered} = Macaw.Data.Test.Work.reductions(partial)
      assert walked == answered

      # The walk counts a few reductions a row; the kernel, a call.
      assert elixir > 2000
      if Native.loaded?(), do: assert(native < 200), else: assert(native > 2000)
    end
  end

  describe "on normal schedulers on request" do
    @tag verifies: "operations-native-normal-schedulers"
    test "inside normal_schedulers/1 every kernel call is on a normal scheduler, so its count is fixed" do
      big = Native.sync_rows() + 1
      buckets = Native.finish_buckets() + 1

      assert Native.normal_schedulers(fn ->
               {Native.scheduler(big), Native.finish_scheduler(buckets), Native.entry_limit()}
             end) == {:normal, :normal, 0}

      assert {Native.scheduler(big), Native.finish_scheduler(buckets)} == {:dirty, :dirty}
      assert Native.entry_limit() == Native.sync_entries()

      if Native.loaded?() do
        # The bits of a bitmap of `big` bits at every index: a gather past sync_rows/0, made
        # dirty outside the scope. Counted dirty, the call is charged by its time and the
        # count refused; counted inside the scope, it is the gather's plumbing and a call's
        # fixed few reductions, the same every time.
        bitmap = :binary.copy(<<0b10101010>>, div(big, 8) + 1)
        indexes = Enum.to_list(0..(big - 1))
        take = fn -> Macaw.Data.Table.Bitmap.take(bitmap, indexes, nil) end

        assert_raise RuntimeError, ~r/dirty scheduler.*normal_schedulers/, fn ->
          Macaw.Data.Test.Work.reductions(take)
        end

        counted = fn ->
          Macaw.Data.Test.Work.reductions(take, native: :normal_schedulers)
        end

        {once, bits} = counted.()
        assert bits == take.()
        assert for(_ <- 1..5, do: elem(counted.(), 0)) == List.duplicate(once, 5)
        assert once < 1_000, "the gather counted #{once}"
      end
    end
  end

  describe "a scope's exits" do
    # macaw_data#101: each scope put its flag in the caller's dictionary and cleared it after
    # `fun`, so a raise in `fun` that the caller caught left the flag set for the rest of
    # the process's life.
    defp flags do
      big = Native.sync_rows() + 1

      {Native.active?(), Native.scheduler(big),
       Native.finish_scheduler(Native.finish_buckets() + 1), Native.entry_limit()}
    end

    @tag verifies: "operations-native-scopes"
    test "a raise, throw or exit in either scope reaches the caller and leaves its flags as they were" do
      before = flags()

      for scope <- [&Native.elixir/1, &Native.normal_schedulers/1] do
        assert_raise ArgumentError, "inside", fn ->
          scope.(fn -> raise ArgumentError, "inside" end)
        end

        assert flags() == before

        assert catch_throw(scope.(fn -> throw(:inside) end)) == :inside
        assert flags() == before

        assert catch_exit(scope.(fn -> exit(:inside) end)) == :inside
        assert flags() == before
      end

      assert {:error, {:down, {%ArgumentError{message: "inside"}, [_ | _]}}} =
               Native.scope(:elixir, fn -> raise ArgumentError, "inside" end)

      assert Native.scope(:normal_schedulers, fn -> :answered end) == {:ok, :answered}
      assert flags() == before
    end

    @tag verifies: "operations-native-scopes"
    test "the scopes nest, each holding the other's flag, and a raise in the inner leaves the outer's" do
      big = Native.sync_rows() + 1

      assert Native.normal_schedulers(fn ->
               inner = Native.elixir(fn -> {Native.active?(), Native.scheduler(big)} end)

               assert_raise RuntimeError, fn -> Native.elixir(fn -> raise "inner" end) end
               {inner, Native.active?() == Native.loaded?(), Native.scheduler(big)}
             end) == {{false, :normal}, true, :normal}
    end
  end

  describe "a host's counted process" do
    # macaw_data#224: a host counting reductions in a process of its own enters the scope
    # there, as `Macaw.Data.Test.Work` does; `elixir/1` and `normal_schedulers/1` would
    # do the work in another process.
    defp in_process(fun) do
      parent = self()
      tag = make_ref()
      spawn_link(fn -> send(parent, {tag, fun.()}) end)
      receive do: ({^tag, answer} -> answer)
    end

    # A scope the type checker can't see, so the refused call compiles without a warning.
    defp opaque(term), do: :erlang.binary_to_term(:erlang.term_to_binary(term))

    @tag verifies: "operations-native-enter"
    test "enter/1 sets the scope's flag for the rest of a spawned process, never the caller's" do
      big = Native.sync_rows() + 1
      before = flags()

      assert in_process(fn ->
               :ok = Native.enter(:elixir)
               {Native.active?(), Native.scheduler(big)}
             end) == {false, :dirty}

      assert in_process(fn ->
               :ok = Native.enter(:normal_schedulers)

               {Native.active?() == Native.loaded?(), Native.scheduler(big),
                Native.finish_scheduler(Native.finish_buckets() + 1), Native.entry_limit()}
             end) == {true, :normal, :normal, 0}

      assert flags() == before
    end

    @tag verifies: "operations-native-enter"
    test "enter/1 keeps the flag the process already holds, from a scope or an earlier enter/1" do
      big = Native.sync_rows() + 1

      assert in_process(fn ->
               :ok = Native.enter(:elixir)
               :ok = Native.enter(:normal_schedulers)
               {Native.active?(), Native.scheduler(big)}
             end) == {false, :normal}

      assert Native.normal_schedulers(fn ->
               in_process(fn ->
                 :ok = Native.enter(:normal_schedulers)
                 Native.scope!(:elixir, fn -> {Native.active?(), Native.scheduler(big)} end)
               end)
             end) == {false, :normal}

      # Entered inside a scope, the process holds that scope's flag too.
      assert Native.elixir(fn ->
               :ok = Native.enter(:normal_schedulers)
               {Native.active?(), Native.scheduler(big)}
             end) == {false, :normal}
    end

    @tag verifies: "operations-native-enter"
    test "enter/1 refuses a scope outside the type, as scope/2 does, and sets nothing" do
      # On main before #224, `enter(:bogus)` put `{nil, true}` in the dictionary and
      # answered `:ok`, so a host's typo counted on the wrong path with no sign.
      assert in_process(fn ->
               assert_raise FunctionClauseError, fn -> Native.enter(opaque(:bogus)) end
               for {key, _} <- Process.get(), match?({Native, _}, key) or key == nil, do: key
             end) == []
    end
  end

  describe "the start" do
    # macaw_data#76: a build without the kernels was probed all the same, and the stub's
    # raise in the probe's process logged a crash report at every adopter's start.
    @tag verifies: "operations-native-quiet-start"
    test "the application starts, the kernels built or not, with no error logged" do
      log =
        capture_log([level: :debug], fn ->
          assert :ok = Application.stop(:macaw_data)
          assert {:ok, [:macaw_data]} = Application.ensure_all_started(:macaw_data)
          # A process's crash report reaches the handlers through the logger's proxy;
          # asked its state, the proxy has handled every event sent to it before.
          _ = :sys.get_state(:logger_proxy)
        end)

      refute log =~ "[error]"
      refute log =~ "raised an exception"
      assert Native.loaded?() == Native.built?()
    end
  end

  describe "a panic" do
    # The node runs with no core: its abort is deliberate, and where the host dumps cores
    # (CI does, into the working directory), one of about 300 MB would be written on every
    # run and could be taken for the suite's own (spec/00 §3, macaw_data#472).
    @tag verifies: "operations-native-panic"
    test "a kernel's panic takes its node down with the panic's message, never silently" do
      # Without the toolchain there is no kernel to panic: the test kernel isn't built either.
      assert @panics == Native.built?()

      if @panics do
        ebin = Path.dirname(:code.which(Macaw.Data.Test.NativePanic))
        elixir = System.find_executable("elixir")
        call = "Macaw.Data.Test.NativePanic.past(7)"

        no_core = ["-c", ~S|ulimit -c 0 && exec "$@"|, "sh", elixir, "-pa", ebin, "-e", call]
        {out, status} = System.cmd("sh", no_core, stderr_to_stdout: true)

        assert status != 0
        assert out =~ "panic: index out of bounds: index 7, len 3"
      end
    end
  end
end
