defmodule BreadcrumbTest do
  @moduledoc """
  The trail a suite leaves of the tests it ran, `Macaw.Data.Test.Breadcrumb` and its reader
  `ci/breadcrumb.exs` (spec/00 §3, macaw_data#472): a VM that dies mid-suite names the tests
  it was running. CI's Zig `test` job runs the self-test before the suite, and the reader
  over the suite's trails after it.
  """
  use ExUnit.Case, async: true

  Application.put_env(:ci, :ci_no_main, true)
  Code.require_file("ci/breadcrumb.exs")

  @moduletag :tmp_dir

  @tag verifies: "data-dependencies-attribution"
  test "a suite killed mid-test leaves a trail naming that test in flight, and the tests before it finished",
       %{tmp_dir: dir} do
    assert Breadcrumb.self_test(dir) == []
  end

  @tag verifies: "data-dependencies-attribution"
  test "the report names each trail's tests in flight, says when a suite ended, and names its core",
       %{tmp_dir: dir} do
    File.write!(Path.join(dir, "breadcrumb-41.log"), """
    suite\t7\t41\t-
    S\tA\ttest one\ta.exs:3
    S\tB\ttest two\tb.exs:9
    F\tA\ttest one\tpassed
    S\tA\ttest three\ta.exs:5
    """)

    File.write!(Path.join(dir, "core.41"), "")
    File.write!(Path.join(dir, "breadcrumb-42.log"), "suite\t8\t42\t-\nend\t0\n")

    assert Breadcrumb.report(dir) == [
             "breadcrumb: breadcrumb-41.log (seed 7, os pid 41)",
             "  the VM stopped after 1 tests finished, with in flight:",
             "    B  test two  (b.exs:9)",
             "    A  test three  (a.exs:5)",
             "  its core: core.41",
             "breadcrumb: breadcrumb-42.log (seed 8, os pid 42)",
             "  the suite ended: 0 tests finished"
           ]

    assert Breadcrumb.report(Path.join(dir, "none")) == [
             "breadcrumb: no trail in #{Path.join(dir, "none")}"
           ]
  end

  @tag verifies: "data-dependencies-attribution"
  test "a test's name is one field: its tabs and line breaks become spaces" do
    assert Macaw.Data.Test.Breadcrumb.field(:"test a\tb\nc") == "test a b c"
  end
end
