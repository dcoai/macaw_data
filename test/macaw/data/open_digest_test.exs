defmodule Macaw.Data.OpenDigestTest do
  @moduledoc """
  An open chunk's digest is carried on, not computed again, as rows are appended
  (macaw_data#377, spec/01 §1.1.2, §1.1.4): the digest's stream contexts are kept by the
  holder and extended by each append's rows alone, and every chunk so built is byte for
  byte the one packing all its rows builds, digest included. Contexts for another chunk,
  or for an earlier state of this one, are never used.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Table.Chunk

  @t0 ~U[2026-01-01 00:00:00.000000Z]

  @forms %{
    "int" => :number,
    "float" => :number,
    "txt" => :text,
    "bin" => :text,
    "cat" => :category,
    "utc" => :time,
    "naive" => :time,
    "date" => :time,
    "col" => :color,
    "pt" => :point,
    "trm" => :term
  }

  defp value("int"), do: integer(-5..5)
  defp value("float"), do: float(min: -1.0, max: 1.0)
  defp value("txt"), do: member_of(["a", "é", "", "xyz"])
  defp value("bin"), do: member_of(["a", <<255>>, ""])
  defp value("cat"), do: member_of(["a", "b", "c"])
  defp value("utc"), do: map(integer(0..50), &DateTime.add(@t0, &1))
  defp value("naive"), do: map(integer(0..50), &DateTime.to_naive(DateTime.add(@t0, &1)))
  defp value("date"), do: map(integer(0..30), &Date.add(~D[2026-01-01], &1))
  defp value("col"), do: member_of([{:color, :red}, {:series, 3}])
  defp value("pt"), do: tuple({integer(0..3), integer(-2..2)})
  defp value("trm"), do: member_of([1, :a, {1, 2}])

  defp row_gen(names), do: fixed_map(Map.new(names, &{&1, one_of([value(&1), constant(nil)])}))

  @tag verifies: "open-digest"
  property "a chunk appended to with its digest's contexts is the chunk packing all its rows builds" do
    check all(
            names <-
              map(
                list_of(member_of(Map.keys(@forms)), min_length: 1, max_length: 4),
                &Enum.uniq/1
              ),
            first <- list_of(row_gen(names), min_length: 1, max_length: 20),
            appends <-
              list_of(list_of(row_gen(names), min_length: 1, max_length: 6), max_length: 6)
          ) do
      header = for name <- Enum.sort(names), do: {name, Map.fetch!(@forms, name)}
      {:ok, chunk} = Chunk.of_rows(header, first, {:s, 1, 0})

      Enum.reduce(appends, {chunk, nil, first}, fn rows, {chunk, contexts, held} ->
        held = held ++ rows
        {:ok, expected} = Chunk.of_rows(header, held, {:s, 1, 0})

        case Chunk.appended(chunk, rows, nil, contexts) do
          {:ok, appended, contexts} ->
            assert appended == expected
            # Carried on from nothing, the same contexts and chunk.
            assert {:ok, ^appended, _} = Chunk.appended(chunk, rows, nil, nil)
            {appended, contexts, held}

          :repack ->
            {expected, nil, held}
        end
      end)
    end
  end

  defp schema,
    do:
      Schema.new!(%{
        "t" => %{type: :number, window: true},
        "id" => %{type: :number, identity: true},
        "s" => %{type: :text}
      })

  defp row(i), do: %{"t" => i, "id" => i, "s" => "s#{rem(trunc(i), 9)}"}

  defp change(rows),
    do: %{insert: rows, retract: [], replace: [], schema: schema(), settled: nil, thinned: false}

  @tag verifies: "open-digest"
  property "a holder handing the contexts back builds every chunk apply/2 builds" do
    check all(
            n <- integer(1..40),
            steps <- list_of(tuple({integer(0..6), boolean()}), min_length: 1, max_length: 8)
          ) do
      table =
        Table.new!(
          [
            {"t", :number, Enum.to_list(0..(n - 1))},
            {"id", :number, Enum.to_list(0..(n - 1))},
            {"s", :text, Enum.map(0..(n - 1), &"s#{rem(&1, 9)}")}
          ],
          origin: %{source: "s", resolution: 1, window: "t", span: 16}
        )

      Enum.reduce(steps, {table, %{}, n}, fn {k, late?}, {table, hashing, next} ->
        rows = for i <- next..(next + k - 1)//1, do: row(i)

        rows =
          if late? and next > 2, do: [%{row(next - 3) | "t" => next - 2.5} | rows], else: rows

        change = change(rows)
        {plain, [], 0} = Table.apply(table, change)

        {tracked, [], 0, nil, changes} =
          Table.apply_tracked(table, Map.put(change, :hashing, hashing), nil)

        assert Table.chunks(tracked) == Table.chunks(plain)
        # A foreign chunk's contexts under this id are never used.
        foreign = Map.new(changes.hashing, fn {id, {_d, c}} -> {id, {"not its digest", c}} end)

        {again, [], 0, nil, _} =
          Table.apply_tracked(table, Map.put(change, :hashing, foreign), nil)

        assert Table.chunks(again) == Table.chunks(plain)
        {plain, changes.hashing, next + k}
      end)
    end
  end
end
