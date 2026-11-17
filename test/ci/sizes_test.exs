defmodule SizesTest do
  @moduledoc """
  The size guard, `ci/sizes.exs` (spec/00 §3, macaw_data#311): no tracked file is too large
  to push, and surfex's open segment is broken before it gets there. CI's `sizes` job runs
  it over this repository after its self-test.
  """
  use ExUnit.Case, async: true

  Application.put_env(:ci, :ci_no_main, true)
  Code.require_file("ci/sizes.exs")

  @moduletag :tmp_dir

  @tag verifies: "data-dependencies-sizes"
  test "every file this library tracks is within its bound" do
    assert {:ok, [_ | _]} = Sizes.tracked(File.cwd!())
    assert Sizes.check(File.cwd!()) == []
  end

  @tag verifies: "data-dependencies-sizes"
  test "planted files past each bound fail, and a file at the bound, a closed segment, an untracked file and a deleted one pass",
       %{tmp_dir: dir} do
    assert Sizes.self_test(dir) == []
  end

  @tag verifies: "data-dependencies-sizes"
  test "a file past a bound is named with its size and the remedy" do
    mib = 1024 * 1024

    assert Sizes.problems([
             {"big.bin", 41 * mib},
             {".surfex/surfex.log", 21 * mib},
             {".surfex/surfex_1.log", 21 * mib},
             {"small.bin", 1}
           ]) == [
             ".surfex/surfex.log is 21.00 MiB, past the 20.00 MiB bound on surfex's open segment: break it with `MIX_ENV=test mix surfex.log --break`",
             "big.bin is 41.00 MiB, past the 40.00 MiB bound on a tracked file"
           ]
  end
end
