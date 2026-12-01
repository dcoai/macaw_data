# breadcrumb.exs — which tests were running when a suite's VM died (macaw_data#472, #457,
# #99).
#
#     elixir ci/breadcrumb.exs DIR          # each trail in DIR: in flight, or ended
#     elixir ci/breadcrumb.exs --self-test  # a suite killed mid-test is named by its trail
#
# CI's Zig `test` job sets MACAW_DATA_BREADCRUMBS to a directory, and the suite's formatter
# `Macaw.Data.Test.Breadcrumb` (test/support/breadcrumb.ex) writes there, as tests start and
# finish, a trail per VM, `breadcrumb-<os pid>.log`. A VM that segfaults reports no test, so
# the job's `after_script` runs this over the directory: each trail's tests started and not
# finished are the ones in flight when it died, several where async modules ran. A trail
# that ended names none. A core the VM left, `core.<pid>` or `core`, is named beside its
# trail when it is in the directory.
#
# The self-test runs a small suite in a VM of its own with the formatter, and kills that VM
# with SIGKILL in its third test, as abruptly as a segfault and without a core: the trail
# must name that test, and only it, as in flight, and the two before it as finished, one
# passed and one failed. A check that checks nothing fails.
#
# Exit 0 after reading (a trail is evidence, not a gate), 1 when the self-test fails, 2 on
# bad arguments.

defmodule Breadcrumb do
  @formatter Path.expand("../test/support/breadcrumb.ex", __DIR__)

  @doc """
  One trail's file read: `%{seed:, os_pid:, in_flight: [{module, name, where}], finished:,
  ended?:}`, the tests in flight in the order they started. A line the VM died writing is
  skipped.
  """
  def read(path) do
    # The text after the last line break is "" or a line the VM died writing.
    lines =
      path
      |> File.read!()
      |> String.split("\n")
      |> Enum.drop(-1)
      |> Enum.map(&String.split(&1, "\t"))

    Enum.reduce(
      lines,
      %{seed: nil, os_pid: nil, started: [], finished: 0, ended?: false},
      &line/2
    )
    |> then(fn trail ->
      trail |> Map.delete(:started) |> Map.put(:in_flight, Enum.reverse(trail.started))
    end)
  end

  defp line(["suite", seed, pid, _at], trail), do: %{trail | seed: seed, os_pid: pid}

  defp line(["S", module, name, where], trail),
    do: %{trail | started: [{module, name, where} | trail.started]}

  defp line(["F", module, name, _outcome], trail),
    do: %{
      trail
      | started: Enum.reject(trail.started, &match?({^module, ^name, _where}, &1)),
        finished: trail.finished + 1
    }

  defp line(["end", _n], trail), do: %{trail | ended?: true}
  defp line(_partial, trail), do: trail

  @doc "What each trail in `dir` says, as lines to print."
  def report(dir) do
    case Path.wildcard(Path.join(dir, "breadcrumb-*.log")) do
      [] -> ["breadcrumb: no trail in #{dir}"]
      paths -> Enum.flat_map(Enum.sort(paths), &describe(&1, dir))
    end
  end

  defp describe(path, dir) do
    trail = read(path)
    head = "breadcrumb: #{Path.basename(path)} (seed #{trail.seed}, os pid #{trail.os_pid})"
    core = core(dir, trail.os_pid)

    body =
      case trail do
        %{ended?: true} ->
          ["  the suite ended: #{trail.finished} tests finished"]

        %{in_flight: []} ->
          ["  the VM stopped after #{trail.finished} tests finished, none in flight"]

        %{in_flight: running} ->
          ["  the VM stopped after #{trail.finished} tests finished, with in flight:"] ++
            for {module, name, where} <- running, do: "    #{module}  #{name}  (#{where})"
      end

    [head | body] ++ core
  end

  defp core(dir, pid) do
    for name <- ["core.#{pid}", "core.#{pid}.gz"],
        File.exists?(Path.join(dir, name)),
        do: "  its core: #{name}"
  end

  @doc """
  The reader's and the formatter's own cases, run in a VM of their own under `tmp`: `[]`
  when every case holds, else one line per failure.
  """
  def self_test(tmp) do
    root = Path.join(tmp, "breadcrumb_self_test_#{System.unique_integer([:positive])}")
    crumbs = Path.join(root, "crumbs")
    File.mkdir_p!(root)
    suite = Path.join(root, "suite.exs")
    File.write!(suite, suite(@formatter))

    {_out, status} =
      System.cmd(System.find_executable("elixir"), [suite],
        cd: root,
        env: [{"MACAW_DATA_BREADCRUMBS", crumbs}],
        stderr_to_stdout: true
      )

    trails = Path.wildcard(Path.join(crumbs, "breadcrumb-*.log"))
    trail = if match?([_], trails), do: read(hd(trails)), else: %{}
    reported = report(crumbs)
    ended = Path.join(root, "ended.log")
    File.write!(ended, "suite\t0\t1\t-\nS\tM\ttest a\tx:1\nF\tM\ttest a\tpassed\nend\t1\n")
    partial = Path.join(root, "partial.log")
    File.write!(partial, "suite\t0\t1\t-\nS\tM\ttest a\tx:1\nF\tM\ttest a\tpas")
    {ended, partial} = {read(ended), read(partial)}
    File.rm_rf!(root)

    cases = [
      {"the suite's VM was killed mid-test (status 137)", status == 137},
      {"the VM wrote one trail, named by its os pid", match?([_], trails)},
      {"the trail names the killed test, and only it, as in flight",
       match?(
         %{in_flight: [{"BreadcrumbSelfTest", "test dies", "suite.exs:" <> _}]},
         trail
       )},
      {"the two tests before it finished", match?(%{finished: 2, ended?: false}, trail)},
      {"the trail records the seed", match?(%{seed: "0"}, trail)},
      {"the report names the killed test",
       Enum.any?(reported, &(&1 =~ "BreadcrumbSelfTest  test dies"))},
      {"a trail that ended names none in flight",
       match?(%{ended?: true, in_flight: [], finished: 1}, ended)},
      {"a line the VM died writing is skipped, its test still in flight",
       match?(%{in_flight: [{"M", "test a", "x:1"}], finished: 0}, partial)}
    ]

    for {name, false} <- cases, do: "self-test failed: #{name}"
  end

  # A suite of three tests, in order (seed 0), the formatter on: one passes, one fails, and
  # the third kills its own VM once its start is written.
  defp suite(formatter) do
    """
    Code.require_file(#{inspect(formatter)})
    ExUnit.start(autorun: false, seed: 0, formatters: [Macaw.Data.Test.Breadcrumb])

    defmodule BreadcrumbSelfTest do
      use ExUnit.Case

      test "passes", do: assert(1 + 1 == 2)
      test "fails", do: assert(1 + 1 == 3)

      test "dies" do
        :ok = Macaw.Data.Test.Breadcrumb.sync()
        :os.cmd(~c"kill -KILL \#{System.pid()}")
      end
    end

    ExUnit.run()
    """
  end

  def main(argv) do
    case argv do
      ["--self-test"] ->
        case self_test(System.tmp_dir!()) do
          [] ->
            IO.puts("breadcrumb.exs self-test: ok")

          failures ->
            Enum.each(failures, &IO.puts(:stderr, "breadcrumb: " <> &1))
            System.halt(1)
        end

      [dir] ->
        Enum.each(report(dir), &IO.puts/1)

      _ ->
        IO.puts(:stderr, "usage: elixir ci/breadcrumb.exs DIR | --self-test")
        System.halt(2)
    end
  end
end

unless Application.get_env(:ci, :ci_no_main), do: Breadcrumb.main(System.argv())
