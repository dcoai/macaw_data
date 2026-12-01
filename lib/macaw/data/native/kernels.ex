alias Macaw.Data.Native.Kernels.Build
alias Macaw.Data.Native.Toolchain

# What this build compiles of the native kernels (spec/04 §1.7), read once, from its build
# settings and its toolchain: the one module that reads them, with no NIF. Mix loads every
# module that defines `__mix_recompile__?/0` before it compiles, to ask it: asked of the
# kernels, it loaded the previous build's library, and the rebuilt one, written to the same
# path, then bound that library still (macaw_data#300). So the toolchain is asked here, and
# when it changes this file compiles again; Mix recompiles by file, so the kernels are
# rebuilt all the same.
defmodule Macaw.Data.Native.Kernels.Build do
  @moduledoc false

  # The build settings (spec/04 §1.7, macaw_data#288): each decides what is compiled, and a
  # build has one set of kernels. `native_backend:` is this project's own switch while the
  # kernels move from Zig to Rust (macaw_data#476): the suite runs against either, and Zig
  # stays the default until it is removed (macaw_data#482).
  @backend Application.compile_env(:macaw_data, :native_backend, :zig)
  @mode Application.compile_env(:macaw_data, :native, :optional)
  @probes Application.compile_env(:macaw_data, :native_probes, false)
  @toolchain Toolchain.detect(@backend)

  # Every kernel, by its normal and its dirty scheduler's name, with its arity: each backend
  # runs every one (macaw_data#480).
  @kernels [
    {:ladder, :ladder_dirty, 10},
    {:m4_finish, :m4_finish_dirty, 6},
    {:lttb_finish, :lttb_finish_dirty, 2},
    {:group_sum, :group_sum_dirty, 10},
    {:filter_mask, :filter_mask_dirty, 11},
    {:take, :take_dirty, 4},
    {:take_bits, :take_bits_dirty, 3},
    {:extremes, :extremes_dirty, 5}
  ]

  @sources if(@backend == :rust,
             do: Path.join([Toolchain.crate(), "src", "*.rs"]),
             else: Path.join(__DIR__, "*.zig")
           )
           |> Path.wildcard()
           |> Enum.sort_by(&Path.basename/1)

  @doc false
  def __mix_recompile__?, do: Toolchain.detect(@backend) != @toolchain

  @doc false
  def backend, do: @backend

  @doc false
  def mode, do: @mode

  @doc false
  def probes?, do: @probes

  @doc false
  def toolchain, do: @toolchain

  @doc false
  # `:build`, `{:skip, warning}` or `{:fail, message}` (`Toolchain.decide/3`).
  def decision, do: Toolchain.decide(@backend, @toolchain, @mode)

  @doc false
  def built?, do: decision() == :build

  @doc false
  def kernels, do: @kernels

  @doc false
  # The sources the kernels' digest covers (`digest/0`), in name order: the Zig files beside
  # this one, or the crate's `src/*.rs`.
  def sources, do: @sources
end

# The native kernels (spec/04 §1.7), compiled from kernels.zig or from the Rust crate when
# this build has its backend's toolchain (`Toolchain.detect/1`), else a module of the same
# functions, never called, as `Macaw.Data.Native.loaded?/0` is false. Which one is decided
# at compile time (`Build.decision/0`), and decided again when the toolchain changes.
case {Build.backend(), Build.decision()} do
  {:zig, :build} ->
    {:ok, exe} = Build.toolchain()
    # Zigler runs Zig from a staging directory; it is given the executable itself.
    System.put_env("ZIG_EXECUTABLE_PATH", exe)
    # A staging directory of this build's own (`Toolchain.staging_root/2`, macaw_data#72).
    root = Toolchain.staging_root(Mix.Project.build_path(), System.get_env("ZIGLER_STAGING_ROOT"))
    File.mkdir_p!(root)
    System.put_env("ZIGLER_STAGING_ROOT", root)

    defmodule Macaw.Data.Native.Kernels do
      @moduledoc false

      # kernels.zig imports a file per kernel family; a change to any of them rebuilds.
      for file <- Path.wildcard(Path.join(__DIR__, "*.zig")), do: @external_resource(file)

      # Each `_dirty` kernel is its namesake on a dirty CPU scheduler, for a call past what a
      # normal scheduler takes within 1 ms (`Macaw.Data.Native.scheduler/1`, spec/04 §1.7).
      @kernels [
        abi: [],
        digest: [],
        ladder: [],
        ladder_dirty: [alias: :ladder, concurrency: :dirty_cpu],
        m4_finish: [],
        m4_finish_dirty: [alias: :m4_finish, concurrency: :dirty_cpu],
        lttb_finish: [],
        lttb_finish_dirty: [alias: :lttb_finish, concurrency: :dirty_cpu],
        group_sum: [],
        group_sum_dirty: [alias: :group_sum, concurrency: :dirty_cpu],
        filter_mask: [],
        filter_mask_dirty: [alias: :filter_mask, concurrency: :dirty_cpu],
        take: [],
        take_dirty: [alias: :take, concurrency: :dirty_cpu],
        take_bits: [],
        take_bits_dirty: [alias: :take_bits, concurrency: :dirty_cpu],
        extremes: [],
        extremes_dirty: [alias: :extremes, concurrency: :dirty_cpu]
      ]

      # The allocation probes (spec/04 §1.7, macaw_data#101): each kernel that allocates, run
      # with its allocations counted and the `fail_at`th failed, answering `{answer,
      # allocations, live}`. Built only under `config :macaw_data, native_probes: true`,
      # this project's test configuration; an adopter's build exports none.
      @probes if(Build.probes?(),
                do: [
                  ladder_probe: [],
                  m4_finish_probe: [],
                  lttb_finish_probe: [],
                  group_sum_probe: [],
                  filter_mask_probe: [],
                  take_probe: [],
                  take_bits_probe: [],
                  # The timing probes (macaw_data#297): `{answer, ns}`, the CPU time of
                  # the scheduler thread that ran the call, for the 1 ms rule's tests.
                  ladder_timed: [],
                  m4_finish_timed: [],
                  lttb_finish_timed: [],
                  group_sum_timed: [],
                  filter_mask_timed: [],
                  take_timed: [],
                  take_bits_timed: []
                ],
                else: []
              )

      # Zigler reads `nifs:` as a literal list, so its `use` is evaluated with the list built.
      Code.eval_quoted(
        quote do
          use Zig,
            otp_app: :macaw_data,
            zig_code_path: "kernels.zig",
            optimize: :safe,
            nifs: unquote(@kernels ++ @probes)
        end,
        [],
        __ENV__
      )
    end

  {:rust, :build} ->
    defmodule Macaw.Data.Native.Kernels do
      @moduledoc false
      # The kernels in Rust (native/macaw_data_kernels), built through Rustler with the
      # `cargo` the toolchain check found, in release mode, which keeps every check the Zig
      # kernels' ReleaseSafe keeps (the crate's Cargo.toml). Cargo writes under this build's
      # own path (`Toolchain.cargo_target/1`). The probes are a cargo feature, on under
      # `native_probes: true` as the Zig kernels' are, so the NIFs the library holds are the
      # functions below, which its load requires. `beam` routes every allocation through the
      # BEAM's allocators, as the Zig kernels' (Cargo.toml).
      {:ok, cargo} = Build.toolchain()

      use Rustler,
        otp_app: :macaw_data,
        crate: :macaw_data_kernels,
        path: Toolchain.crate(),
        cargo: {:bin, cargo},
        mode: :release,
        features: if(Build.probes?(), do: ["beam", "probes"], else: ["beam"]),
        env: [{"CARGO_TARGET_DIR", Toolchain.cargo_target(Mix.Project.build_path())}]

      # Each `_dirty` kernel is its namesake on a dirty CPU scheduler (lib.rs), for a call past
      # what a normal scheduler takes within 1 ms (`Macaw.Data.Native.scheduler/1`).

      @doc false
      def abi, do: :erlang.nif_error(:not_loaded)

      @doc false
      def digest, do: :erlang.nif_error(:not_loaded)

      @doc false
      def extremes(_form, _data, _validity, _first, _count), do: :erlang.nif_error(:not_loaded)

      @doc false
      def extremes_dirty(_form, _data, _validity, _first, _count),
        do: :erlang.nif_error(:not_loaded)

      @doc false
      def ladder(_xf, _xd, _xv, _yf, _yd, _yv, _first, _count, _kind, _k),
        do: :erlang.nif_error(:not_loaded)

      @doc false
      def ladder_dirty(_xf, _xd, _xv, _yf, _yd, _yv, _first, _count, _kind, _k),
        do: :erlang.nif_error(:not_loaded)

      @doc false
      def m4_finish(_pieces, _k, _extent, _lo, _hi, _width), do: :erlang.nif_error(:not_loaded)

      @doc false
      def m4_finish_dirty(_pieces, _k, _extent, _lo, _hi, _width),
        do: :erlang.nif_error(:not_loaded)

      @doc false
      def lttb_finish(_pieces, _n), do: :erlang.nif_error(:not_loaded)

      @doc false
      def lttb_finish_dirty(_pieces, _n), do: :erlang.nif_error(:not_loaded)

      @doc false
      def group_sum(_vf, _vd, _vv, _grouped, _cd, _cv, _ncodes, _first, _count, _limit),
        do: :erlang.nif_error(:not_loaded)

      @doc false
      def group_sum_dirty(_vf, _vd, _vv, _grouped, _cd, _cv, _ncodes, _first, _count, _limit),
        do: :erlang.nif_error(:not_loaded)

      @doc false
      def filter_mask(_m, _d, _v, _first, _count, _test, _x, _present, _missing, _pass, _ncodes),
        do: :erlang.nif_error(:not_loaded)

      @doc false
      def filter_mask_dirty(_m, _d, _v, _first, _count, _test, _x, _present, _missing, _pass, _n),
        do: :erlang.nif_error(:not_loaded)

      @doc false
      def take(_data, _width, _indexes, _base), do: :erlang.nif_error(:not_loaded)

      @doc false
      def take_dirty(_data, _width, _indexes, _base), do: :erlang.nif_error(:not_loaded)

      @doc false
      def take_bits(_bitmap, _indexes, _base), do: :erlang.nif_error(:not_loaded)

      @doc false
      def take_bits_dirty(_bitmap, _indexes, _base), do: :erlang.nif_error(:not_loaded)

      # A kernel that panics (probes.rs), for the test that a panic is never silent: Rustler
      # raises it in the caller as `:nif_panicked`.
      if Build.probes?() do
        @doc false
        def panic_probe(_n), do: :erlang.nif_error(:not_loaded)

        # The allocation and timing probes of the kernels that have them (probes.rs).
        @doc false
        def ladder_probe(_fail_at, _xf, _xd, _xv, _yf, _yd, _yv, _first, _count, _kind, _k),
          do: :erlang.nif_error(:not_loaded)

        @doc false
        def ladder_timed(_xf, _xd, _xv, _yf, _yd, _yv, _first, _count, _kind, _k),
          do: :erlang.nif_error(:not_loaded)

        @doc false
        def m4_finish_probe(_fail_at, _pieces, _k, _extent, _lo, _hi, _width),
          do: :erlang.nif_error(:not_loaded)

        @doc false
        def lttb_finish_probe(_fail_at, _pieces, _n), do: :erlang.nif_error(:not_loaded)

        @doc false
        def m4_finish_timed(_pieces, _k, _extent, _lo, _hi, _width),
          do: :erlang.nif_error(:not_loaded)

        @doc false
        def lttb_finish_timed(_pieces, _n), do: :erlang.nif_error(:not_loaded)

        @doc false
        def group_sum_probe(_fail_at, _vf, _vd, _vv, _gr, _cd, _cv, _ncodes, _first, _n, _limit),
          do: :erlang.nif_error(:not_loaded)

        @doc false
        def group_sum_timed(_vf, _vd, _vv, _grouped, _cd, _cv, _ncodes, _first, _count, _limit),
          do: :erlang.nif_error(:not_loaded)

        @doc false
        def filter_mask_probe(_fail_at, _m, _d, _v, _first, _n, _t, _x, _pr, _mi, _pass, _nc),
          do: :erlang.nif_error(:not_loaded)

        @doc false
        def filter_mask_timed(_m, _d, _v, _first, _count, _test, _x, _pr, _mi, _pass, _ncodes),
          do: :erlang.nif_error(:not_loaded)

        @doc false
        def take_probe(_fail_at, _data, _width, _indexes, _base),
          do: :erlang.nif_error(:not_loaded)

        @doc false
        def take_timed(_data, _width, _indexes, _base), do: :erlang.nif_error(:not_loaded)

        @doc false
        def take_bits_probe(_fail_at, _bitmap, _indexes, _base),
          do: :erlang.nif_error(:not_loaded)

        @doc false
        def take_bits_timed(_bitmap, _indexes, _base), do: :erlang.nif_error(:not_loaded)
      end
    end

  {_backend, {:skip, warning}} ->
    # Printed, not a compiler diagnostic: an adopter's `--warnings-as-errors` build without
    # the toolchain is a supported build, not a failed one.
    IO.puts(:stderr, "warning: " <> warning)

    defmodule Macaw.Data.Native.Kernels do
      @moduledoc false

      @doc false
      def abi, do: :erlang.nif_error(:not_built)

      @doc false
      def digest, do: :erlang.nif_error(:not_built)

      @doc false
      def ladder(_xf, _xd, _xv, _yf, _yd, _yv, _first, _count, _kind, _k),
        do: :erlang.nif_error(:not_built)

      @doc false
      def ladder_dirty(_xf, _xd, _xv, _yf, _yd, _yv, _first, _count, _kind, _k),
        do: :erlang.nif_error(:not_built)

      @doc false
      def m4_finish(_pieces, _k, _extent, _lo, _hi, _width), do: :erlang.nif_error(:not_built)

      @doc false
      def m4_finish_dirty(_pieces, _k, _extent, _lo, _hi, _width),
        do: :erlang.nif_error(:not_built)

      @doc false
      def lttb_finish(_pieces, _n), do: :erlang.nif_error(:not_built)

      @doc false
      def lttb_finish_dirty(_pieces, _n), do: :erlang.nif_error(:not_built)

      @doc false
      def group_sum(_vf, _vd, _vv, _grouped, _cd, _cv, _ncodes, _first, _count, _limit),
        do: :erlang.nif_error(:not_built)

      @doc false
      def group_sum_dirty(_vf, _vd, _vv, _grouped, _cd, _cv, _ncodes, _first, _count, _limit),
        do: :erlang.nif_error(:not_built)

      @doc false
      def filter_mask(_m, _d, _v, _first, _count, _test, _x, _present, _missing, _pass, _ncodes),
        do: :erlang.nif_error(:not_built)

      @doc false
      def filter_mask_dirty(_m, _d, _v, _first, _count, _test, _x, _present, _missing, _pass, _n),
        do: :erlang.nif_error(:not_built)

      @doc false
      def take(_data, _width, _indexes, _base), do: :erlang.nif_error(:not_built)

      @doc false
      def take_dirty(_data, _width, _indexes, _base), do: :erlang.nif_error(:not_built)

      @doc false
      def take_bits(_bitmap, _indexes, _base), do: :erlang.nif_error(:not_built)

      @doc false
      def take_bits_dirty(_bitmap, _indexes, _base), do: :erlang.nif_error(:not_built)

      @doc false
      def extremes(_form, _data, _validity, _first, _count), do: :erlang.nif_error(:not_built)

      @doc false
      def extremes_dirty(_form, _data, _validity, _first, _count),
        do: :erlang.nif_error(:not_built)
    end

  {_backend, {:fail, _message}} ->
    # `native: :required` and no toolchain, or a setting refused: the build fails, in the
    # module's own body so the raise is the module's (spec/04 §1.7). A module body sees no
    # variable from outside it, so the decision is read again here.
    defmodule Macaw.Data.Native.Kernels do
      @moduledoc false
      {:fail, message} = Build.decision()

      raise CompileError, description: message
    end
end
