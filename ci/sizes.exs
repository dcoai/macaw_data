# sizes.exs — no tracked file is too large to push, and surfex's open log segment is broken
# before it gets there (macaw_data#311, spec/00 §3).
#
#     elixir ci/sizes.exs              # checks the files git tracks in this checkout
#     elixir ci/sizes.exs DIR          # the same in the checkout at DIR
#     elixir ci/sizes.exs --self-test  # planted files over each bound must fail
#
# Two bounds, in MiB, the unit GitHub's limits are in:
#
# - **Any tracked file: 40 MiB.** GitHub warns on a file past 50 MiB and refuses one past
#   100 MiB, and GitLab accepts both, so a file can grow past them unseen until a release's
#   push to github. The bound leaves a margin under the warning.
# - **surfex's open segment, `.surfex/surfex.log`: 20 MiB.** The relation log only grows,
#   and it is the one tracked file that does on nearly every commit. Past this bound it is
#   broken: `MIX_ENV=test mix surfex.log --break` closes it as the next `surfex_N.log` and
#   starts a new one, and a closed segment never grows again. A break leaves 20 MiB of
#   headroom under the general bound for the branches in flight.
#
# A file is measured as it is in the working tree; a tracked file deleted from it is
# skipped. Untracked and ignored files are not measured. The size is the file's own, not
# what git stores compressed, since that is what GitHub judges.
#
# Exit 0 when every file is within its bound, 1 with one line per file past it, 2 on bad
# arguments.

defmodule Sizes do
  @mib 1024 * 1024
  @bound 40 * @mib
  @open_segment ".surfex/surfex.log"
  @segment_bound 20 * @mib

  @doc "The bound on any tracked file, in bytes."
  def bound, do: @bound

  @doc "The bound on surfex's open segment, in bytes."
  def segment_bound, do: @segment_bound

  @doc """
  One line for each file past its bound, in path order. `sizes` is a list of
  `{path, bytes}`, each path relative to the checkout's root.
  """
  def problems(sizes) do
    sizes
    |> Enum.sort()
    |> Enum.flat_map(fn {path, bytes} -> problem(path, bytes) end)
  end

  defp problem(path, bytes) when bytes > @bound,
    do: [
      "#{path} is #{mib(bytes)}, past the #{mib(@bound)} bound on a tracked file#{too_large(path)}"
    ]

  defp problem(@open_segment, bytes) when bytes > @segment_bound,
    do: [
      "#{@open_segment} is #{mib(bytes)}, past the #{mib(@segment_bound)} bound on surfex's open segment: break it with `MIX_ENV=test mix surfex.log --break`"
    ]

  defp problem(_path, _bytes), do: []

  # A break alone would only rename a segment this large, so its lines are spread over
  # segments under the bound, each closed by a break, as macaw_data#311 did.
  defp too_large(".surfex/" <> _),
    do:
      ": spread its lines over segments under the bound, closing each with `MIX_ENV=test mix surfex.log --break` (macaw_data#311)"

  defp too_large(_path), do: ""

  defp mib(bytes), do: :erlang.float_to_binary(bytes / @mib, decimals: 2) <> " MiB"

  @doc """
  `{:ok, [{path, bytes}]}` for every file git tracks in the checkout at `dir` that is in
  its working tree, or `{:error, why}` when git can't list them.
  """
  def tracked(dir) do
    case System.cmd("git", ["-C", dir, "ls-files", "-z"], stderr_to_stdout: true) do
      {out, 0} ->
        sizes =
          for path <- String.split(out, <<0>>, trim: true),
              {:ok, %File.Stat{type: :regular, size: size}} <- [File.stat(Path.join(dir, path))],
              do: {path, size}

        {:ok, sizes}

      {out, status} ->
        {:error, "git ls-files in #{dir} exited #{status}: #{String.trim(out)}"}
    end
  end

  @doc "Every problem in the checkout at `dir`, one line each, or `[]`."
  def check(dir) do
    case tracked(dir) do
      {:ok, sizes} -> problems(sizes)
      {:error, why} -> [why]
    end
  end

  @doc """
  The check's own cases, run against files planted in a fresh git repository under
  `tmp`: `[]` when every case holds, else one line per failure.
  """
  def self_test(tmp) do
    repo = Path.join(tmp, "sizes_self_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(repo, ".surfex"))
    {_, 0} = System.cmd("git", ["-C", repo, "init", "-q"])

    plant = fn path, bytes ->
      {:ok, file} = File.open(Path.join(repo, path), [:write, :binary])
      # Sparse: the size is set by writing the last byte only.
      if bytes > 0, do: :ok = :file.pwrite(file, bytes - 1, <<0>>)
      :ok = File.close(file)
    end

    plant.("at_bound.bin", @bound)
    plant.("past_bound.bin", @bound + 1)
    plant.("untracked.bin", @bound + 1)
    plant.(".surfex/surfex.log", @segment_bound + 1)
    plant.(".surfex/surfex_1.log", @segment_bound + 1)
    plant.("deleted.bin", 1)

    tracked = ~w(at_bound.bin past_bound.bin .surfex/surfex.log .surfex/surfex_1.log deleted.bin)
    {_, 0} = System.cmd("git", ["-C", repo, "add", "--" | tracked])
    File.rm!(Path.join(repo, "deleted.bin"))

    found = check(repo)
    File.rm_rf!(repo)

    cases = [
      {"a tracked file past the bound fails, named with its size",
       "past_bound.bin is 40.00 MiB, past the 40.00 MiB bound on a tracked file" in found},
      {"the open segment past its bound fails, naming the break",
       Enum.any?(
         found,
         &String.starts_with?(
           &1,
           ".surfex/surfex.log is 20.00 MiB, past the 20.00 MiB bound on surfex's open segment: break it"
         )
       )},
      {"only those two fail: a file at the bound, a closed segment, an untracked file and a deleted one pass",
       length(found) == 2},
      {"a segment past the general bound fails once, naming how to spread it",
       match?(
         [
           ".surfex/surfex.log is 41.00 MiB, past the 40.00 MiB bound on a tracked file: spread its lines" <>
             _,
           ".surfex/surfex_2.log is 41.00 MiB, past the 40.00 MiB bound on a tracked file: spread its lines" <>
             _
         ],
         problems([{@open_segment, 41 * @mib}, {".surfex/surfex_2.log", 41 * @mib}])
       )},
      {"a checkout git can't read fails", match?([_], check(Path.join(tmp, "no_such_checkout")))}
    ]

    for {name, false} <- cases, do: "self-test failed: #{name}"
  end

  def main(argv) do
    case argv do
      ["--self-test"] ->
        case self_test(System.tmp_dir!()) do
          [] -> IO.puts("sizes.exs self-test: ok")
          failures -> report(failures)
        end

      [] ->
        run(".")

      [dir] ->
        run(dir)

      _ ->
        IO.puts(:stderr, "usage: elixir ci/sizes.exs [DIR] | --self-test")
        System.halt(2)
    end
  end

  defp run(dir) do
    case tracked(dir) do
      {:ok, sizes} ->
        case problems(sizes) do
          [] ->
            IO.puts(
              "sizes: #{length(sizes)} tracked files, each within #{mib(@bound)} and the open segment within #{mib(@segment_bound)}"
            )

          problems ->
            report(problems)
        end

      {:error, why} ->
        report([why])
    end
  end

  defp report(problems) do
    Enum.each(problems, &IO.puts(:stderr, "sizes: " <> &1))
    System.halt(1)
  end
end

unless Application.get_env(:ci, :ci_no_main), do: Sizes.main(System.argv())
