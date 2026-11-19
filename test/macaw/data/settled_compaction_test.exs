defmodule Macaw.Data.SettledCompactionTest do
  @moduledoc """
  A settled chunk is compacted by its delta's effect, and a warm one whose delta holds a
  predicate on write (macaw_data#376, spec/01 §1.1.4): over generated sequences of range
  replacements, retractions and late rows into settled chunks, every chunk reads as the
  rows the changes leave, its id kept and its digest the one packing those rows gives,
  and no warm chunk carries a predicate from one increment to the next.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Table.Chunk

  @schema Schema.new!(%{
            "t" => %{type: :number, window: true},
            "id" => %{type: :number, identity: true},
            "s" => %{type: :text}
          })

  defp row(id, t), do: %{"t" => t, "id" => id, "s" => "s#{rem(id, 5)}"}

  defp change(fields),
    do:
      Map.merge(
        %{insert: [], retract: [], replace: [], schema: @schema, settled: 30, thinned: false},
        Map.new(fields)
      )

  defp step_gen do
    one_of([
      map({integer(0..29), integer(1..8), list_of(integer(0..7), max_length: 4)}, fn {f, w, ts} ->
        {:replace, f, w, ts}
      end),
      map(list_of(integer(0..200), min_length: 1, max_length: 4), &{:retract, &1}),
      map(list_of(integer(0..29), min_length: 1, max_length: 3), &{:late, &1})
    ])
  end

  # The model: the rows the changes leave, in no order.
  defp model(rows, {:replace, from, w, ts}, k) do
    kept = Enum.reject(rows, &(&1["t"] >= from and &1["t"] < from + w))
    kept ++ for({t, i} <- Enum.with_index(ts), do: row(10_000 * k + i, from + rem(t, w)))
  end

  defp model(rows, {:retract, picks}, _k) do
    gone = for n <- picks, rows != [], uniq: true, do: Enum.at(rows, rem(n, length(rows)))
    rows -- gone
  end

  defp model(rows, {:late, ts}, k),
    do: rows ++ for({t, i} <- Enum.with_index(ts), do: row(20_000 * k + i, t))

  defp fields(_rows, {:replace, from, w, ts}, k) do
    new = for {t, i} <- Enum.with_index(ts), do: row(10_000 * k + i, from + rem(t, w))
    [replace: [%{from: from, to: from + w, identities: nil, rows: new}]]
  end

  defp fields(rows, {:retract, picks}, _k),
    do: [
      retract: for(n <- picks, rows != [], uniq: true, do: Enum.at(rows, rem(n, length(rows))))
    ]

  defp fields(_rows, {:late, ts}, k),
    do: [insert: for({t, i} <- Enum.with_index(ts), do: row(20_000 * k + i, t))]

  defp sorted(rows), do: Enum.sort_by(rows, &{&1["t"], &1["id"]})

  @tag verifies: "settled-compaction"
  property "repeated changes to settled chunks read as the rows they leave, no predicate kept" do
    check all(
            ts <- list_of(integer(0..29), min_length: 1, max_length: 40),
            steps <- list_of(step_gen(), min_length: 1, max_length: 8)
          ) do
      rows = for {t, i} <- Enum.with_index(ts), do: row(i, t)

      columns =
        for {n, ty} <- [{"t", :number}, {"id", :number}, {"s", :text}],
            do: {n, ty, Enum.map(Enum.sort_by(rows, & &1["t"]), & &1[n])}

      table = Table.new!(columns, origin: %{source: "s", resolution: 1, window: "t", span: 10})

      steps
      |> Enum.with_index(1)
      |> Enum.reduce({table, rows}, fn {step, k}, {table, rows} ->
        {table, [], 0} = Table.apply(table, change(fields(rows, step, k)))
        rows = model(rows, step, k)
        assert sorted(Table.rows!(table)) == sorted(rows)

        for {chunk, 0, n} <- Table.chunks(table) do
          refute match?(%{predicates: [_ | _]}, chunk.delta),
                 "a predicate kept in #{inspect(Chunk.id(chunk))}"

          read = for {r, _ref} <- Chunk.read(chunk), do: r
          {:ok, rebuilt} = Chunk.of_rows(Chunk.header(chunk), read, Chunk.id(chunk))
          assert Chunk.digest(chunk) == Chunk.digest(rebuilt) and Chunk.size(chunk) == n
        end

        {table, rows}
      end)
    end
  end
end
