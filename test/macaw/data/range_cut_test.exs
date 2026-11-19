defmodule Macaw.Data.RangeCutTest do
  @moduledoc """
  A range replacement's edges in an open chunk are a bisection cut (macaw_data#379,
  spec/01 §1.1.4, §4.2): for generated holdings in slots and by row count, open, and
  replacements of every reach (inside one chunk, straddling chunks, whole slots, empty
  ranges, with and without identities), every chunk `Table.apply/2` builds is byte for
  byte the one the frozen reference builds, faults and unheld counts alike.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Table.Chunk
  alias Macaw.Data.Test.{ApplyReference, AsRead}

  @schema Schema.new!(%{
            "id" => %{type: :number, identity: true},
            "t" => %{type: :number, window: true},
            "s" => %{type: :text},
            "v" => %{type: :number}
          })

  @header [{"id", :number}, {"s", :text}, {"t", :number}, {"v", :number}]

  defp row(id, t), do: %{"id" => id, "t" => t, "s" => "r#{rem(id, 5)}", "v" => rem(id * 7, 11)}

  defp table(rows, span) do
    rows = Enum.sort_by(rows, & &1["t"])
    columns = for {name, type} <- @header, do: {name, type, Enum.map(rows, & &1[name])}
    Table.new!(columns, origin: %{source: "s", resolution: 1, window: "t", span: span})
  end

  defp whole(table),
    do: for({chunk, 0, n} <- Table.chunks(table), n == Chunk.size(chunk), do: chunk)

  defp same!(held, change) do
    state = %{header: @header, origin: Table.origin(held), chunks: whole(held), next: held.next}
    {chunks, _next, faults, unheld} = ApplyReference.run(state, change)
    chunks = Enum.reject(chunks, &(Chunk.size(&1) == 0))
    {applied, faults_now, unheld_now} = Table.apply(held, change)
    assert AsRead.chunks(whole(applied), chunks) == chunks
    assert {faults_now, unheld_now} == {faults, unheld}
  end

  @tag verifies: "range-cut"
  property "a replacement of any reach into open chunks builds every chunk as the reference does" do
    check all(
            span <- member_of([5, 10, 25, nil]),
            ts <- list_of(integer(0..60), min_length: 1, max_length: 60),
            ranges <-
              list_of(
                {integer(0..60), integer(0..30), boolean(),
                 list_of(integer(0..30), max_length: 4)},
                min_length: 1,
                max_length: 2
              )
          ) do
      rows = for {t, id} <- Enum.with_index(ts), do: row(id, t)
      held = table(rows, span)

      replace =
        ranges
        |> Enum.sort()
        |> Enum.reduce({[], -1}, fn {from, w, ids?, new}, {acc, last} ->
          from = max(from, last + 1)
          to = from + w
          identities = if ids?, do: Enum.take_every(0..60, 3) |> Enum.to_list()

          news =
            for {k, j} <- Enum.with_index(new),
                w > 0,
                do: row(if(ids?, do: 3 * j, else: 1_000 + 10 * from + j), from + rem(k, w))

          {acc ++ [%{from: from, to: to, identities: identities, rows: news}], to}
        end)
        |> elem(0)

      change = %{
        insert: [],
        retract: [],
        replace: replace,
        schema: @schema,
        settled: nil,
        thinned: false
      }

      same!(held, change)
    end
  end
end
