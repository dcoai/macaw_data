defmodule Macaw.Data.DetectorFilesTest do
  @moduledoc """
  The file change detector (macaw_data#409, #399, spec/01 §4.5.1): each file's mtime and
  size, a new, changed or removed file a notice of what it holds.
  """
  use ExUnit.Case, async: true

  alias Macaw.Data.Source.{Change, Detector}
  alias Macaw.Data.Source.Detector.Files

  defp detect(d) do
    {:ok, notices, d} = Detector.detect(d, [])
    {notices |> Enum.map(& &1.what) |> Enum.sort(), d}
  end

  # Each file holds the hour its name says: day-3.log holds [3, 4).
  defp hour(path),
    do: path |> Path.basename(".log") |> String.split("-") |> List.last() |> String.to_integer()

  defp range(path), do: {:range, hour(path), hour(path) + 1}

  @tag :tmp_dir
  @tag verifies: ["detector-files", "sources-detectors-files"]
  test "a new, rewritten, touched and removed file is each a notice of what it holds", %{
    tmp_dir: dir
  } do
    for h <- [1, 2, 3], do: File.write!(Path.join(dir, "day-#{h}.log"), "rows #{h}\n")

    {:ok, d} =
      Detector.new(Files, :logs, nil, name: :logs, glob: Path.join(dir, "*.log"), map: &range/1)

    assert Detector.sees(d) == :all

    assert {[:all], d} = detect(d)
    assert {[], d} = detect(d)

    File.write!(Path.join(dir, "day-4.log"), "rows 4\n")
    File.write!(Path.join(dir, "day-1.log"), "rows one, longer\n")
    File.touch!(Path.join(dir, "day-2.log"), System.os_time(:second) + 3_600)
    File.rm!(Path.join(dir, "day-3.log"))
    assert {[{:range, 1, 2}, {:range, 2, 3}, {:range, 3, 4}, {:range, 4, 5}], d} = detect(d)
    assert {[], _d} = detect(d)
  end

  @tag :tmp_dir
  @tag verifies: ["detector-files", "sources-detectors-files"]
  test "by default a change is all, one notice; identities come through; a file that can't be stated is removed",
       %{tmp_dir: dir} do
    for n <- ["a", "b"], do: File.write!(Path.join(dir, "#{n}.csv"), n)
    glob = Path.join(dir, "*.csv")
    {:ok, d} = Detector.new(Files, :csv, nil, name: :csv, glob: glob)
    {[:all], d} = detect(d)
    for n <- ["a", "b"], do: File.write!(Path.join(dir, "#{n}.csv"), n <> n)
    assert {:ok, [%Change{source: :csv, what: :all}], _d} = Detector.detect(d, [])

    stat = fn path, opts ->
      if String.ends_with?(path, "b.csv"), do: {:error, :eacces}, else: File.stat(path, opts)
    end

    map = fn path -> {:identities, [Path.basename(path)]} end
    {:ok, d} = Detector.new(Files, :csv, nil, name: :csv, glob: glob, map: map, stat: stat)
    {[:all], d} = detect(d)
    assert {[], _d} = detect(d)

    {:ok, d} = Detector.new(Files, :csv, nil, name: :csv, glob: glob, map: map)
    {[:all], d} = detect(d)
    File.rm!(Path.join(dir, "b.csv"))
    assert {[{:identities, ["b.csv"]}], _d} = detect(d)

    assert Detector.new(Files, :csv, nil, []) ==
             {:error, [{[:name], :required}, {[:glob], :required}]}
  end
end
