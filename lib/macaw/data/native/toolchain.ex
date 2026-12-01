defmodule Macaw.Data.Native.Toolchain do
  @moduledoc false
  # Whether this build can compile the native kernels of its backend (spec/04 §1.7), decided
  # at compile time. Until every kernel is in Rust (macaw_data#476), a build compiles one of
  # two backends, `native_backend: :zig | :rust` (`Macaw.Data.Native.Kernels.Build`):
  #
  # - **Zig:** Zigler among the dependencies and a Zig of the version it targets. Zig is
  #   asked through `zig env`, which names its real executable: a version manager's shim
  #   (asdf's) resolves its version from the working directory, and Zigler builds in a
  #   staging directory outside the project, so Zigler is handed the executable itself.
  #   Where a Zig is looked for, in order, as Zigler looks: `ZIG_EXECUTABLE_PATH`; the
  #   archive `ZIG_ARCHIVE_PATH` names; Zigler's own cache (`mix zig.get`); the `PATH`.
  # - **Rust:** Rustler among the dependencies, the crate in this build's sources (the package
  #   carries none while it ships the Zig kernels, macaw_data#476), and a `cargo` on the
  #   `PATH`, as Rustler runs it, whose `rustc` is at least the crate's `rust-version`.

  # Zig is Zigler's, an optional dependency: called only once it is loaded. Rustler is
  # only asked whether it is loaded.
  @compile {:no_warn_undefined, Zig}

  @typedoc "The toolchain found: `{:ok, executable}`, or `{:absent, why}`, a sentence."
  @type t :: {:ok, Path.t()} | {:absent, String.t()}

  @typedoc "The backends a build compiles its kernels from."
  @type backend :: :zig | :rust

  # The Rust crate, at the project's root: four levels above this file.
  @crate Path.expand("../../../../native/macaw_data_kernels", __DIR__)

  @doc false
  @spec crate() :: Path.t()
  def crate, do: @crate

  @doc false
  @spec detect(backend() | term()) :: t()
  def detect(:zig) do
    if Code.ensure_loaded?(Zig) do
      want = Zig.version()

      case candidate(want) do
        nil -> {:absent, "no Zig executable was found (Zigler targets Zig #{want})"}
        exe -> ask(exe, want)
      end
    else
      {:absent, "Zigler is not among the dependencies"}
    end
  end

  def detect(:rust), do: detect_rust(@crate)

  def detect(backend),
    do:
      {:absent,
       "native_backend: #{inspect(backend)} is not :zig or :rust (spec/04 §1.7), so no " <>
         "toolchain is asked"}

  @doc false
  # The Rust toolchain for the crate at `crate`, apart for the test of each answer.
  @spec detect_rust(Path.t()) :: t()
  def detect_rust(crate) do
    manifest = Path.join(crate, "Cargo.toml")

    cond do
      not Code.ensure_loaded?(Rustler) ->
        {:absent, "Rustler is not among the dependencies"}

      not File.regular?(manifest) ->
        {:absent, "the Rust kernels' crate is not in this build (#{manifest})"}

      true ->
        case System.find_executable("cargo") do
          nil -> {:absent, "no cargo was found on the PATH"}
          cargo -> rustc(cargo, crate, rust_version(File.read!(manifest)))
        end
    end
  end

  @doc false
  # As `decide/2`, for the backend the build selected: any other than `:zig` or `:rust` fails
  # the build, as an unknown `native:` setting does.
  @spec decide(term(), t(), term()) :: :build | {:skip, String.t()} | {:fail, String.t()}
  def decide(backend, toolchain, mode) when backend in [:zig, :rust], do: decide(toolchain, mode)

  def decide(backend, _toolchain, _mode),
    do:
      {:fail,
       "macaw_data: config :macaw_data, native_backend: #{inspect(backend)} is not :zig or " <>
         ":rust (spec/04 §1.7)"}

  @doc false
  # What the build does with the toolchain under the `native:` setting: `:build`; `{:skip,
  # warning}`, the Elixir path and a warning printed; `{:fail, message}`, the build fails.
  @spec decide(t(), term()) :: :build | {:skip, String.t()} | {:fail, String.t()}
  def decide({:ok, _exe}, mode) when mode in [:optional, :required], do: :build

  def decide({:absent, why}, :optional),
    do:
      {:skip,
       "macaw_data: the native kernels are not built, so every step runs its Elixir path " <>
         "(spec/04 §1.7): #{why}"}

  def decide({:absent, why}, :required),
    do:
      {:fail,
       "macaw_data: config :macaw_data, native: :required, but the native kernels can't " <>
         "be built: #{why}"}

  def decide(_toolchain, mode),
    do:
      {:fail,
       "macaw_data: config :macaw_data, native: #{inspect(mode)} is not :optional or " <>
         ":required (spec/04 §1.7)"}

  @doc false
  # Where Zigler stages this build's modules: `ZIGLER_STAGING_ROOT` where the environment
  # sets it, else `zigler/` in the build's own path. Zigler's default is the system's temp
  # directory, one `/tmp/<module>` for every checkout, worktree and build path on the host,
  # so two builds at once wrote each other's build.zig and module.zig (macaw_data#72).
  @spec staging_root(Path.t(), String.t() | nil) :: Path.t()
  def staging_root(_build_path, root) when is_binary(root) and root != "", do: root
  def staging_root(build_path, _root), do: Path.join(build_path, "zigler")

  @doc false
  # Where cargo writes this build's crate: `cargo/` in the build's own path, as Zigler's
  # staging is (macaw_data#72), never the crate's own `target/`, shared by every build path.
  @spec cargo_target(Path.t()) :: Path.t()
  def cargo_target(build_path), do: Path.join(build_path, "cargo")

  @doc false
  # The `rust-version` a Cargo.toml names, `nil` where it names none.
  @spec rust_version(String.t()) :: String.t() | nil
  def rust_version(manifest) do
    case Regex.run(~r/^rust-version\s*=\s*"([0-9.]+)"/m, manifest) do
      [_, version] -> version
      nil -> nil
    end
  end

  @doc false
  # Whether a `rustc --version` line is at least `floor`: `:ok`, or `{:absent, why}`.
  @spec rustc_at_least(String.t(), String.t() | nil) :: :ok | {:absent, String.t()}
  def rustc_at_least(_line, nil), do: :ok

  def rustc_at_least(line, floor) do
    with [_, found] <- Regex.run(~r/^rustc (\d+\.\d+\.\d+)/, line),
         :lt <- Version.compare(found, full(floor)) do
      {:absent, "rustc #{found} is older than the crate's rust-version #{floor}"}
    else
      nil -> {:absent, "rustc answered #{inspect(String.trim(line))}, no version"}
      _at_least -> :ok
    end
  end

  defp full(version) do
    case String.split(version, ".") do
      [major, minor] -> "#{major}.#{minor}.0"
      _three -> version
    end
  end

  # The `rustc` that `cargo` runs in the crate's directory: rustup's proxy resolves it there,
  # as Rustler's build does.
  defp rustc(cargo, crate, floor) do
    case System.find_executable("rustc") do
      nil ->
        {:absent, "no rustc was found on the PATH beside #{cargo}"}

      rustc ->
        case System.cmd(rustc, ["--version"], cd: crate, stderr_to_stdout: true) do
          {line, 0} ->
            with :ok <- rustc_at_least(line, floor), do: {:ok, cargo}

          {out, _status} ->
            {:absent, "#{rustc} --version failed: #{out |> String.split("\n") |> hd()}"}
        end
    end
  end

  defp candidate(want) do
    Enum.find_value(
      [
        System.get_env("ZIG_EXECUTABLE_PATH", ""),
        archived(System.get_env("ZIG_ARCHIVE_PATH", ""), want),
        archived(:filename.basedir(:user_cache, "zigler") |> to_string(), want),
        System.find_executable("zig") || ""
      ],
      fn path -> if path != "" and File.regular?(path), do: path end
    )
  end

  defp archived("", _want), do: ""

  defp archived(dir, want) do
    case Path.wildcard(Path.join(dir, "zig-*-#{want}/zig")) do
      [path | _] -> path
      [] -> ""
    end
  end

  # `zig env` prints the executable and its version (ZON since Zig 0.15, JSON before).
  defp ask(exe, want) do
    case System.cmd(exe, ["env"], stderr_to_stdout: true) do
      {out, 0} ->
        case {field(out, "zig_exe"), field(out, "version")} do
          {real, ^want} when is_binary(real) -> {:ok, real}
          {_real, nil} -> {:absent, "#{exe} env names no version"}
          {_real, other} -> {:absent, "#{exe} is Zig #{other}; Zigler targets Zig #{want}"}
        end

      {out, _status} ->
        {:absent, "#{exe} env failed: #{out |> String.split("\n") |> hd()}"}
    end
  end

  defp field(out, name) do
    case Regex.run(~r/^\s*\.?"?#{name}"?\s*[=:]\s*"([^"]*)"/m, out) do
      [_, value] -> value
      nil -> nil
    end
  end
end
