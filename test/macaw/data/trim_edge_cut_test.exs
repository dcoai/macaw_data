defmodule Macaw.Data.TrimEdgeCutTest do
  @moduledoc """
  A trimmed table's partial edge chunk is made whole by a cut (macaw_data#381, spec/01
  §1.1.1): a change applied to a table whose first view starts inside its chunk writes the
  view as a chunk of its own, each column's run cut where it lies, and that chunk is byte
  for byte the one packing the view's rows builds (`Chunk.of_rows/3`), id and digest
  alike, which is how the view was made whole before.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.Table
  alias Macaw.Data.Table.Chunk

  @t0 ~U[2026-01-01 00:00:00.000000Z]
  @zones [{"Etc/UTC", "UTC", 0, 0}, {"Europe/Paris", "CET", 3600, 0}]

  defp zoned(%DateTime{} = utc, {tz, abbr, offset, std}) do
    wall = DateTime.add(utc, offset + std, :second)
    %{wall | time_zone: tz, zone_abbr: abbr, utc_offset: offset, std_offset: std}
  end

  # Every form a column packs as, and a generator of its values; `nil` throughout.
  @forms %{
    "int" => :number,
    "float" => :number,
    "integral" => :number,
    "txt" => :text,
    "bin" => :text,
    "cat" => :category,
    "cat_b" => :category,
    "utc" => :time,
    "utc_mixed" => :time,
    "naive" => :time,
    "zoned" => :time,
    "date" => :time,
    "col" => :color,
    "pt" => :point,
    "trm" => :term
  }

  defp utc(precisions),
    do:
      map({integer(0..50), member_of(precisions)}, fn {s, p} ->
        %{DateTime.add(@t0, s) | microsecond: {0, p}}
      end)

  defp value("int"), do: integer(-5..5)
  defp value("float"), do: float(min: -1.0, max: 1.0)
  defp value("integral"), do: one_of([integer(0..9), map(integer(0..9), &(&1 + 0.5))])
  defp value("txt"), do: member_of(["a", "é", "", "xyz", "host-12"])
  defp value("bin"), do: member_of(["a", <<255>>, "", <<0b10000000, ?a>>])
  defp value("cat"), do: member_of(["a", "b", "c"])
  defp value("cat_b"), do: member_of(["a", "b", true, false])
  defp value("utc"), do: utc([6])
  defp value("utc_mixed"), do: utc([0, 3, 6])
  defp value("naive"), do: map(utc([6]), &DateTime.to_naive/1)
  defp value("zoned"), do: map({utc([6]), member_of(@zones)}, fn {t, z} -> zoned(t, z) end)
  defp value("date"), do: map(integer(0..30), &Date.add(~D[2026-01-01], &1))
  defp value("col"), do: member_of([{:color, :red}, {:series, 3}, {:series, 1}])
  defp value("pt"), do: tuple({integer(0..3), integer(-2..2)})
  defp value("trm"), do: member_of([1, :a, {1, 2}, [3], "s"])

  defp gappy(name), do: one_of([value(name), constant(nil)])

  defp case_gen do
    gen all(
          names <-
            map(list_of(member_of(Map.keys(@forms)), min_length: 1, max_length: 4), &Enum.uniq/1),
          rows <-
            list_of(fixed_map(Map.new(names, &{&1, gappy(&1)})), min_length: 2, max_length: 40),
          first <- integer(0..(length(rows) - 1)),
          count <- integer(1..(length(rows) - first))
        ) do
      {names, rows, first, count}
    end
  end

  @tag verifies: "trim-edge-cut"
  property "a view cut from its chunk is the chunk packing the view's rows builds" do
    check all({names, rows, first, count} <- case_gen(), id <- member_of([nil, {:s, 1, 0}])) do
      header = for name <- Enum.sort(names), do: {name, Map.fetch!(@forms, name)}
      {:ok, chunk} = Chunk.of_rows(header, rows, {:s, 1, 0})
      {:ok, expected} = Chunk.of_rows(header, Enum.slice(rows, first, count), id)

      assert {:ok, cut} = Chunk.cut(chunk, first, count, id)
      assert cut == expected
    end
  end

  @tag verifies: "trim-edge-cut"
  property "a trimmed table, changed, makes its edge whole as packing its rows does" do
    check all(
            n <- integer(2..60),
            k <- integer(1..(n - 1)),
            texts <- list_of(member_of(["a", "é", "", "xyz"]), length: n)
          ) do
      table =
        Table.new!([
          {"id", :number, Enum.to_list(1..n)},
          {"host", :text, texts}
        ])

      trimmed = Table.trim(table, k)
      [{edge, ^k, _count} | _] = Table.chunks(trimmed)
      assert Chunk.size(edge) == n

      change = %{insert: [%{"id" => 0, "host" => "new"}], schema: nil}
      {applied, [], 0} = Table.apply(trimmed, change)

      kept = Enum.zip_with(Enum.drop(1..n, k), Enum.drop(texts, k), &%{"id" => &1, "host" => &2})
      {:ok, expected} = Chunk.of_rows(Chunk.header(edge), kept ++ [hd(change.insert)], nil)
      assert [{whole, 0, size}] = Table.chunks(applied)
      assert size == n - k + 1
      assert whole == expected
    end
  end

  test "a chunk a cut repacks, or a run past it, is refused" do
    {:ok, chunk} = Chunk.of_rows([{"n", :number}], [%{"n" => 1}, %{"n" => 2}], nil)
    assert Chunk.cut(chunk, 1, 2, nil) == :repack
    assert Chunk.cut(chunk, 0, 0, nil) == :repack
    assert {:ok, one} = Chunk.cut(chunk, 1, 1, nil)
    assert Chunk.size(one) == 1
  end
end
