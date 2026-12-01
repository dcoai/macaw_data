# Boots a minimal adopter app from this library's Hex package, without Rustler, as an
# adopter's default configuration would (macaw_data#76):
#
#     elixir ci/adopter_boot.exs [--ref REF] [--work DIR]
#
# - The package is `mix hex.build --unpack` of the working tree, or, with `--ref`, of
#   `git archive REF` (its dependencies fetched first), as a release is checked. While a
#   family dependency is pinned by git until the family's release (macaw_base and
#   macaw_units, dco-tek/macaw/macaw#478), Hex refuses to build a package, so the package is the files
#   `package()` names, its exclude patterns applied, as Hex would unpack them; the adopter
#   then fetches the git dependencies as an adopter of the release would fetch it from Hex.
# - The package must hold the kernels' crate (its manifest, lockfile, build script and
#   sources), so an adopter with a cargo builds the kernels from source, and no build output
#   of it (`target/`), which a lint or test run in the crate writes (macaw_data#482).
# - The adopter depends on the package by path and lists no rustler, so the native kernels
#   are not built. It is compiled and started with `mix run`, which prints `loaded?`.
# - It fails on any `[error]` line in the build or the start, on a `loaded?` other than
#   false, on `:telemetry` present or the telemetry source missing or starting, and on any
#   command that fails. Every command's whole output is printed.
#
# Work goes under `--work DIR`, default a fresh directory in the system's temporary one.

defmodule AdopterBoot do
  # The kernels unloaded, and the optional `:telemetry` absent: the telemetry source's
  # module present all the same, its collector answering `{:error, :no_telemetry}`
  # (spec/00 §3, macaw_data#250).
  @probe ~S|IO.puts("macaw_data loaded?: #{inspect(Macaw.Data.Native.loaded?())}"); IO.puts("telemetry: #{inspect({Code.ensure_loaded?(:telemetry), Code.ensure_loaded?(Macaw.Data.Source.Telemetry), Macaw.Data.Source.Telemetry.start_link(metrics: [])})}")|

  # The adopter is a fresh Mix project: nothing of this project's build reaches it.
  @clean_env [
    {"MIX_ENV", nil},
    {"MIX_BUILD_PATH", nil},
    {"MIX_BUILD_ROOT", nil},
    {"MIX_DEPS_PATH", nil},
    {"MIX_LOCKFILE", nil},
    {"MIX_EXS", nil},
    {"MACAW_DATA_NATIVE", nil},
    {"MACAW_DATA_BREADCRUMBS", nil}
  ]

  def main(argv) do
    {opts, [], []} = OptionParser.parse(argv, strict: [ref: :string, work: :string])
    work = Path.expand(opts[:work] || fresh_dir())
    File.mkdir_p!(work)
    IO.puts("adopter boot: working in #{work}")

    source = source(opts[:ref], work)
    pkg = Path.join(work, "pkg")
    File.rm_rf!(pkg)
    package(source, pkg)

    faults = crate(pkg) ++ boot(pkg, Path.join(work, "adopter"))

    case faults do
      [] ->
        IO.puts(
          "adopter boot OK: no error logged, loaded? false, no :telemetry and its source answering :no_telemetry, the crate packaged without its target/"
        )

      _ ->
        Enum.each(faults, &IO.puts("adopter boot FAILED: " <> &1))
        System.halt(1)
    end
  end

  defp fresh_dir,
    do: Path.join(System.tmp_dir!(), "adopter_boot_#{System.unique_integer([:positive])}")

  # The working tree, or `git archive REF` with its dependencies fetched.
  defp source(nil, _work), do: File.cwd!()

  defp source(ref, work) do
    dir = Path.join(work, "src")
    tar = Path.join(work, "src.tar")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    run!("git archive", File.cwd!(), ["archive", "--format=tar", "-o", tar, ref], [], "git")
    :ok = :erl_tar.extract(String.to_charlist(tar), [{:cwd, String.to_charlist(dir)}])
    run!("deps.get (source)", dir, ["deps.get"], @clean_env)
    dir
  end

  # Hex's package, unpacked; or, while Hex refuses only because a dependency is not on Hex
  # (a git pin before the family's release), the same files copied as Hex selects them.
  defp package(source, pkg) do
    case run("hex.build", source, ["hex.build", "--unpack", "-o", pkg], @clean_env) do
      {_out, 0} ->
        :ok

      {out, status} ->
        if out =~ "only Hex packages can be dependencies" do
          IO.puts("\n==> a dependency is not on Hex yet: the package's files copied instead")
          copy_package(source, pkg)
        else
          IO.puts("adopter boot FAILED: hex.build exited #{status}")
          System.halt(1)
        end
    end
  end

  # `package()`'s `files:`, every file under each (dotfiles too), less its
  # `exclude_patterns:`, as Hex expands them.
  defp copy_package(source, pkg) do
    Mix.start()

    package =
      Mix.Project.in_project(:macaw_data, source, fn _ -> Mix.Project.config()[:package] end)

    excluded = Keyword.get(package, :exclude_patterns, [])

    for entry <- Keyword.fetch!(package, :files),
        path <- [
          Path.join(source, entry)
          | Path.wildcard(Path.join([source, entry, "**"]), match_dot: true)
        ],
        File.regular?(path),
        relative = Path.relative_to(path, source),
        not Enum.any?(excluded, &Regex.match?(&1, relative)) do
      target = Path.join(pkg, relative)
      File.mkdir_p!(Path.dirname(target))
      File.cp!(path, target)
    end
  end

  # The crate's own files packaged, and none of its build output.
  @crate "native/macaw_data_kernels"
  @crate_files ~w(Cargo.toml Cargo.lock build.rs src/lib.rs)

  defp crate(pkg) do
    missing =
      for file <- @crate_files,
          not File.regular?(Path.join([pkg, @crate, file])),
          do: "the package lacks #{@crate}/#{file}"

    built =
      pkg
      |> Path.join("#{@crate}/target")
      |> List.wrap()
      |> Enum.filter(&File.exists?/1)
      |> Enum.map(&"the package holds #{Path.relative_to(&1, pkg)}")

    missing ++ built
  end

  defp boot(pkg, app) do
    File.rm_rf!(app)
    File.mkdir_p!(app)

    File.write!(Path.join(app, "mix.exs"), """
    defmodule Adopter.MixProject do
      use Mix.Project

      def project do
        [app: :adopter, version: "0.1.0", elixir: "~> 1.18", deps: [{:macaw_data, path: #{inspect(pkg)}}]]
      end

      def application, do: [extra_applications: [:logger]]
    end
    """)

    run!("deps.get (adopter)", app, ["deps.get"], @clean_env)
    compiled = run!("compile (adopter)", app, ["compile"], @clean_env)
    booted = run!("run (adopter)", app, ["run", "-e", @probe], @clean_env)

    errors =
      for out <- [compiled, booted],
          line <- String.split(out, "\n"),
          line =~ "[error]",
          do: "an error was logged: #{line}"

    loaded =
      case Regex.run(~r/^macaw_data loaded\?: (.*)$/m, booted) do
        [_, "false"] -> []
        [_, other] -> ["loaded? is #{other}, not false, without rustler"]
        nil -> ["the start printed no loaded?"]
      end

    telemetry =
      case Regex.run(~r/^telemetry: (.*)$/m, booted) do
        [_, "{false, true, {:error, :no_telemetry}}"] -> []
        [_, other] -> ["telemetry is #{other}, not {false, true, {:error, :no_telemetry}}"]
        nil -> ["the start printed no telemetry"]
      end

    errors ++ loaded ++ telemetry
  end

  # A command's whole output, printed, and its exit status.
  defp run(label, dir, args, env, exe \\ "mix") do
    IO.puts("\n==> #{label}: #{exe} #{Enum.join(args, " ")} (in #{dir})")

    {out, status} =
      System.cmd(System.find_executable(exe), args, cd: dir, env: env, stderr_to_stdout: true)

    IO.write(out)
    {out, status}
  end

  # A command's whole output; a failed command fails the check at once.
  defp run!(label, dir, args, env, exe \\ "mix") do
    {out, status} = run(label, dir, args, env, exe)

    if status != 0 do
      IO.puts("adopter boot FAILED: #{label} exited #{status}")
      System.halt(1)
    end

    out
  end
end

AdopterBoot.main(System.argv())
