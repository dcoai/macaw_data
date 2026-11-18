defmodule Macaw.Data.ChunkOnceTest do
  @moduledoc """
  A drain writes each touched chunk once (macaw_data#342, spec/01 §1.1.4, §4.2): every
  chunk `Table.apply/2` builds from a change of many retractions, replacements and
  insertions, over columns of every form, is byte for byte the chunk
  `Macaw.Data.Test.ApplyReference` (which writes a chunk again for each row) builds, its
  id, its digest and its read view alike, with the same faults and unheld count.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Table.Chunk
  alias Macaw.Data.Test.{ApplyReference, AsRead}

  @t0 ~U[2026-01-01 00:00:00Z]

  # In `names`, an identity held as a dictionary.
  @named "id:category"

  # The columns a held row may have: the identity and window, and one of each other form.
  @forms [
    {"s", :text},
    {"c", :category},
    {"b", :category},
    {"at", :time},
    {"day", :time},
    {"wall", :time},
    {"col", :color},
    {"p", :point},
    {"v", :number}
  ]

  defp schema(names) do
    fields =
      Map.merge(
        %{
          "id" => %{type: id_type(names), identity: true},
          "t" => %{type: :number, window: true}
        },
        Map.new(for {name, type} <- @forms, name in names, do: {name, %{type: type}})
      )

    Schema.new!(fields)
  end

  defp value("s"), do: one_of([member_of(["x", "yy", "zzz", "é"]), constant(nil)])
  defp value("c"), do: one_of([member_of(["a", "b", "c"]), constant(nil)])
  defp value("b"), do: one_of([boolean(), member_of(["a"]), constant(nil)])

  defp value("at"),
    do: one_of([map(integer(0..5), &DateTime.add(@t0, &1 * 60)), constant(nil)])

  defp value("day"),
    do: one_of([map(integer(0..5), &Date.add(~D[2026-01-01], &1)), constant(nil)])

  defp value("wall"),
    do:
      one_of([
        map(integer(0..5), &NaiveDateTime.add(~N[2026-01-01 00:00:00], &1)),
        constant(nil)
      ])

  defp value("col"), do: one_of([member_of([{:color, :red}, {:series, 3}]), constant(nil)])
  defp value("p"), do: one_of([tuple({integer(0..3), float(min: 0.0, max: 1.0)}), constant(nil)])
  defp value("v"), do: one_of([integer(0..3), float(min: -1.0, max: 1.0), constant(nil)])

  # The identity is a number, or a category held as a dictionary where `names` say so.
  defp id_type(names), do: if(@named in names, do: :category, else: :number)
  defp id(names, i), do: if(@named in names, do: "e#{i}", else: i)

  defp row(names) do
    fixed_map(
      Map.merge(
        %{"id" => map(integer(0..15), &id(names, &1)), "t" => integer(0..39)},
        Map.new(names -- [@named], &{&1, value(&1)})
      )
    )
  end

  defp header(names),
    do:
      [{"id", id_type(names)}, {"t", :number}] ++
        for({n, type} <- @forms, n in names, do: {n, type})

  # A table of `rows` in the window field's order: in slots of 10, or by row count.
  defp table(rows, names, span) do
    rows = Enum.sort_by(rows, & &1["t"])
    columns = for {name, type} <- header(names), do: {name, type, Enum.map(rows, & &1[name])}
    Table.new!(columns, origin: %{source: "s", resolution: 1, window: "t", span: span})
  end

  defp change(schema, fields),
    do:
      Map.merge(
        %{insert: [], retract: [], replace: [], schema: schema, settled: nil, thinned: false},
        Map.new(fields)
      )

  defp case_gen do
    gen all(
          names <- list_of(member_of(Enum.map(@forms, &elem(&1, 0))), max_length: 4),
          named <- boolean(),
          names = if(named, do: [@named | Enum.uniq(names)], else: Enum.uniq(names)),
          rows <- list_of(row(names), min_length: 1, max_length: 40),
          span <- member_of([10, nil]),
          settled <- member_of([nil, 10, 20, 40]),
          picks <-
            list_of(tuple({integer(0..1_000), member_of([:row, :identity, :absent])}),
              max_length: 25
            ),
          inserts <- list_of(row(names), max_length: 8),
          ranges <-
            list_of(
              fixed_map(%{
                from: member_of([nil, 0, 10, 20]),
                to: member_of([nil, 15, 30]),
                identities:
                  one_of([
                    constant(nil),
                    list_of(map(integer(0..15), &id(names, &1)), max_length: 4)
                  ]),
                rows: list_of(row(names), max_length: 2)
              }),
              max_length: 2
            )
        ) do
      %{
        names: names,
        rows: rows,
        span: span,
        settled: settled,
        picks: picks,
        inserts: inserts,
        ranges: ranges
      }
    end
  end

  defp retraction(rows, names, {n, how}) do
    row = Enum.at(rows, rem(n, length(rows)))

    case how do
      :row -> row
      :identity -> Map.take(row, ["id", "t"])
      :absent -> %{row | "id" => id(names, 99)}
    end
  end

  defp whole(table) do
    for {chunk, 0, n} <- Table.chunks(table), n == Chunk.size(chunk), do: chunk
  end

  @tag verifies: "chunk-once"
  property "a change of many rows writes every chunk byte for byte as writing it a row at a time does" do
    check all(c <- case_gen(), max_runs: 200) do
      schema = schema(c.names)
      held = table(c.rows, c.names, c.span)
      retract = Enum.map(c.picks, &retraction(c.rows, c.names, &1))
      # Ranges only in slots, where a range is a span of event time.
      ranges = if c.span, do: c.ranges, else: []
      settled = if c.span, do: c.settled

      change =
        change(schema, retract: retract, replace: ranges, insert: c.inserts, settled: settled)

      state = %{
        header: header(c.names),
        origin: Table.origin(held),
        chunks: whole(held),
        next: held.next
      }

      {chunks, _next, faults, unheld} = ApplyReference.run(state, change)
      {applied, faults_now, unheld_now} = Table.apply(held, change)

      chunks = Enum.reject(chunks, &(Chunk.size(&1) == 0))
      assert AsRead.chunks(whole(applied), chunks) == chunks
      assert faults_now == faults
      assert unheld_now == unheld
    end
  end

  @tag verifies: "chunk-once"
  test "withdrawing many rows of an open chunk cuts its text and dictionary where they lie" do
    names = ["s", "c"]

    rows =
      for i <- 0..39, do: %{"id" => i, "t" => i, "s" => "r#{rem(i, 3)}", "c" => "k#{rem(i, 4)}"}

    held = table(rows, names, nil)
    retract = for row <- rows, rem(row["id"], 3) == 0, do: row
    {applied, [], 0} = Table.apply(held, change(schema(names), retract: retract))

    [{chunk, 0, 26}] = Table.chunks(applied)
    kept = for row <- rows, rem(row["id"], 3) != 0, do: row
    assert {:ok, chunk} == Chunk.of_rows(header(names), kept, Chunk.id(chunk))
    {:dictionary, _codes, _validity, _strings, nil} = chunk.columns["c"]
    {:text, _offsets, _data, _validity} = chunk.columns["s"]
  end
end
