defmodule Macaw.Data.Native.Toolchain do
  @moduledoc false
  # Whether this build can compile the native kernels (spec/04 §1.7), decided at compile
  # time: Rustler among the dependencies, the crate (native/macaw_data_kernels) among the
  # build's sources, as this repository and the Hex package both carry it, and a `cargo` on
  # the `PATH`, as Rustler runs it, whose `rustc` is at least the crate's `rust-version`.

  @typedoc "The toolchain found: `{:ok, cargo}`, or `{:absent, why}`, a sentence."
  @type t :: {:ok, Path.t()} | {:absent, String.t()}

  # The crate, at the project's root: four levels above this file.
  @crate Path.expand("../../../../native/macaw_data_kernels", __DIR__)

  @doc false
  @spec crate() :: Path.t()
  def crate, do: @crate

  @doc false
  @spec detect() :: t()
  def detect, do: detect(@crate)

  @doc false
  # The toolchain for the crate at `crate`, apart for the test of each answer.
  @spec detect(Path.t()) :: t()
  def detect(crate) do
    manifest = Path.join(crate, "Cargo.toml")

    cond do
      not Code.ensure_loaded?(Rustler) ->
        {:absent, "Rustler is not among the dependencies"}

      not File.regular?(manifest) ->
        {:absent, "the kernels' crate is not in this build (#{manifest})"}

      true ->
        case System.find_executable("cargo") do
          nil -> {:absent, "no cargo was found on the PATH"}
          cargo -> rustc(cargo, crate, rust_version(File.read!(manifest)))
        end
    end
  end

  @doc false
  # What the build does with the toolchain under the `native:` setting: `:build`; `{:skip,
  # warning}`, the Elixir path and a warning printed; `{:fail, message}`, the build fails.
  @spec decide(t(), term()) :: :build | {:skip, String.t()} | {:fail, String.t()}
  def decide({:ok, _cargo}, mode) when mode in [:optional, :required], do: :build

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
  # Where cargo writes this build's crate: `cargo/` in the build's own path, never the
  # crate's own `target/`, shared by every build path (macaw_data#72).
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
end
