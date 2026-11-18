defmodule Macaw.Data.ChunkCutFormsTest do
  @moduledoc """
  An open chunk's cut gathers every column form (macaw_data#362, spec/01 §1.1.4): the
  rows a drain withdraws are cut from each column where it lies, so no form packs the
  chunk again, and the chunk cut is byte for byte the one packing the rows left builds
  (`Chunk.of_rows/3`), its id and digest alike, for each form alone and mixed, with cuts
  at the start, the middle and the end.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.Table.Chunk

  @utc {"Etc/UTC", "UTC", 0, 0}
  @zones [@utc, {"America/Denver", "MST", -25_200, 0}, {"Europe/Paris", "CET", 3600, 0}]
  @t0 ~U[2026-01-01 00:00:00.000000Z]

  defp zoned(%DateTime{} = utc, {time_zone, zone_abbr, utc_offset, std_offset}) do
    wall = DateTime.add(utc, utc_offset + std_offset, :second)

    %{
      wall
      | time_zone: time_zone,
        zone_abbr: zone_abbr,
        utc_offset: utc_offset,
        std_offset: std_offset
    }
  end

  # A time at a precision of 0, 3 or 6, so a column's precision is shared or mixed.
  defp precise(%{microsecond: {_us, _p}} = t, p), do: %{t | microsecond: {0, p}}

  defp utc,
    do:
      map({integer(0..50), member_of([0, 3, 6])}, fn {s, p} ->
        precise(DateTime.add(@t0, s), p)
      end)

  # Each form a cut used to pack again, and a generator of its values; `nil` throughout.
  @forms %{
    "zoned" => :time,
    "mixed_utc" => :time,
    "mixed_naive" => :time,
    "bin" => :text,
    "pt" => :point,
    "pt_f" => :point,
    "col" => :color,
    "trm" => :term,
    "mixed_kinds" => :time,
    "cat_b" => :category,
    "n" => :number
  }

  defp value("zoned"), do: map({utc(), member_of(@zones)}, fn {t, z} -> zoned(t, z) end)
  defp value("mixed_utc"), do: utc()
  defp value("mixed_naive"), do: map(utc(), &DateTime.to_naive/1)
  defp value("bin"), do: member_of(["a", "é", <<255>>, <<0b10000000, ?a>>, "", "xyz"])
  defp value("pt"), do: tuple({integer(0..3), integer(-2..2)})
  defp value("pt_f"), do: tuple({float(min: 0.0, max: 1.0), float(min: -1.0, max: 1.0)})
  defp value("col"), do: member_of([{:color, :red}, {:series, 3}, {:series, 1}])
  defp value("trm"), do: member_of([1, :a, {1, 2}, [3], "s"])
  defp value("mixed_kinds"), do: member_of([@t0, ~D[2026-01-01], ~N[2026-01-01 00:00:00]])
  defp value("cat_b"), do: member_of(["a", "b", true, false])
  defp value("n"), do: integer(0..9)

  defp gappy(name), do: one_of([value(name), constant(nil)])

  defp case_gen do
    gen all(
          names <-
            map(list_of(member_of(Map.keys(@forms)), min_length: 1, max_length: 4), &Enum.uniq/1),
          rows <-
            list_of(fixed_map(Map.new(names, &{&1, gappy(&1)})), min_length: 2, max_length: 40),
          where <- member_of([:start, :middle, :end, :scattered]),
          k <- integer(1..max(length(rows) - 1, 1)),
          picks <- list_of(integer(0..(length(rows) - 1)), min_length: 1, max_length: k)
        ) do
      n = length(rows)

      gone =
        case where do
          :start -> Enum.to_list(0..(k - 1))
          :end -> Enum.to_list((n - k)..(n - 1))
          :middle -> Enum.to_list(div(n - k, 2)..(div(n - k, 2) + k - 1))
          :scattered -> Enum.uniq(picks)
        end

      {names, rows, Enum.filter(gone, &(&1 < n - 0)) |> Enum.take(n - 1)}
    end
  end

  @tag verifies: "chunk-cut-forms"
  property "a cut of every form gathers its columns, the chunk packing the rows left builds" do
    check all({names, rows, gone} <- case_gen(), max_runs: 400) do
      header = for name <- Enum.sort(names), do: {name, Map.fetch!(@forms, name)}
      {:ok, chunk} = Chunk.of_rows(header, rows, "c")
      kept = for {row, i} <- Enum.with_index(rows), i not in gone, do: row
      {:ok, expected} = Chunk.of_rows(header, kept, "c")

      assert {:ok, cut} = Chunk.without_rows(chunk, gone)
      assert cut == expected
    end
  end
end
