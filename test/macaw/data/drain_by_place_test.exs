defmodule Macaw.Data.DrainByPlaceTest do
  @moduledoc """
  A drain finds chunks by their place and late rows' chunks by bisection (macaw_data#366,
  spec/01 §1.1.4, §4.2): over holdings of many chunks, in slots and by row count, settled
  and open, indexed and not, with retractions, late rows and rows of new slots mixed, every
  chunk `Table.apply/2` and `Table.apply_indexed/3` build is byte for byte the one
  `Macaw.Data.Test.ApplyReference` builds, id, digest and read view alike, with the same
  faults and unheld count.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Table.{Chunk, Identity}
  alias Macaw.Data.Test.{ApplyReference, AsRead}

  @schema Schema.new!(%{
            "id" => %{type: :number, identity: true},
            "t" => %{type: :number, window: true},
            "s" => %{type: :text},
            "v" => %{type: :number}
          })

  @header [{"id", :number}, {"t", :number}, {"s", :text}, {"v", :number}]

  defp row(id, t), do: %{"id" => id, "t" => t, "s" => "r#{rem(id, 5)}", "v" => rem(id * 7, 11)}

  defp table(rows, span) do
    rows = Enum.sort_by(rows, & &1["t"])
    columns = for {name, type} <- @header, do: {name, type, Enum.map(rows, & &1[name])}
    Table.new!(columns, origin: %{source: "s", resolution: 1, window: "t", span: span})
  end

  defp whole(table),
    do: for({chunk, 0, n} <- Table.chunks(table), n == Chunk.size(chunk), do: chunk)

  defp change(fields),
    do:
      Map.merge(
        %{insert: [], retract: [], replace: [], schema: @schema, settled: nil, thinned: false},
        Map.new(fields)
      )

  # Both paths against the reference, chunks as read, faults and unheld counts, and the
  # index kept where the holding is laid by row count.
  defp same!(held, change) do
    state = %{header: @header, origin: Table.origin(held), chunks: whole(held), next: held.next}
    {chunks, _next, faults, unheld} = ApplyReference.run(state, change)
    chunks = Enum.reject(chunks, &(Chunk.size(&1) == 0))

    {applied, faults_now, unheld_now} = Table.apply(held, change)
    assert AsRead.chunks(whole(applied), chunks) == chunks
    assert {faults_now, unheld_now} == {faults, unheld}

    if Table.origin(held).span == nil do
      index = Identity.build(held, ["id"])
      {indexed, faults_now, unheld_now, index} = Table.apply_indexed(held, change, index)
      assert AsRead.chunks(whole(indexed), chunks) == chunks
      assert {faults_now, unheld_now} == {faults, unheld}
      assert sorted(index) == sorted(Identity.build(indexed, ["id"]))
    end
  end

  defp sorted(index), do: Map.new(index, fn {key, ids} -> {key, Enum.sort(ids)} end)

  @tag verifies: "drain-by-place"
  property "a drain over many chunks in slots builds every chunk as the reference does" do
    check all(
            span <- member_of([1, 2, 3, 5]),
            ts <- list_of(integer(0..60), min_length: 1, max_length: 60),
            settled <- member_of([nil, 5, 15, 30, 61]),
            picks <-
              list_of(tuple({integer(0..1_000), member_of([:row, :identity, :absent])}),
                max_length: 20
              ),
            inserts <- list_of(integer(0..70), max_length: 12)
          ) do
      rows = for {t, id} <- Enum.with_index(ts), do: row(id, t)
      held = table(rows, span)

      retract =
        for {n, how} <- picks do
          r = Enum.at(rows, rem(n, length(rows)))

          case how do
            :row -> r
            :identity -> Map.take(r, ["id", "t"])
            :absent -> %{r | "id" => 999}
          end
        end

      insert = for {t, i} <- Enum.with_index(inserts), do: row(1_000 + i, t)
      same!(held, change(retract: retract, insert: insert, settled: settled))
    end
  end

  @tag verifies: "drain-by-place"
  @tag timeout: 300_000
  test "a drain over a holding of three chunks by row count builds every chunk as the reference does" do
    n = 3 * Table.chunk_rows() - 100
    rows = for id <- 0..(n - 1), do: row(id, id)
    held = table(rows, nil)
    assert length(Table.chunks(held)) == 3

    # Late rows into each chunk, between and on held rows, and retractions in each.
    late =
      for {t, i} <-
            Enum.with_index([5.5, 10, 8_191, 8_191.5, 8_192, 9_000.5, 16_383, 16_384.5, 20_000]),
          do: row(100_000 + i, t)

    retract =
      for id <- [3, 8_190, 8_193, 16_000, 16_384, n - 1], do: Map.take(row(id, id), ["id", "t"])

    same!(held, change(insert: late))
    same!(held, change(retract: retract))
    same!(held, change(retract: retract, insert: late))
  end
end
