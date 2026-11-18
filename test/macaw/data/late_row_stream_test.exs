defmodule Macaw.Data.LateRowStreamTest do
  @moduledoc """
  Late rows placed as side rows (macaw_data#356, spec/01 §1.1.4) build the same table
  however they arrive: a stream of rows into a holding laid by row count, late at any
  depth, with ties and with no window value, among rows in order, applied one row an
  increment, in batches, or all at once, gives every chunk byte for byte as read, its id
  and digest alike; and each increment one row at a time is the reference's, which writes
  the chunk again whole (`Macaw.Data.Test.ApplyReference`).
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Table.Chunk
  alias Macaw.Data.Test.{ApplyReference, AsRead}

  @t0 ~U[2026-01-01 00:00:00Z]

  @header [
    {"id", :number},
    {"t", :number},
    {"s", :text},
    {"c", :category},
    {"b", :category},
    {"u", :time},
    {"day", :time},
    {"k", :color},
    {"v", :number}
  ]

  @schema Schema.new!(%{
            "id" => %{type: :number, identity: true},
            "t" => %{type: :number, window: true},
            "s" => %{type: :text},
            "c" => %{type: :category},
            "b" => %{type: :category},
            "u" => %{type: :time},
            "day" => %{type: :time},
            "k" => %{type: :color},
            "v" => %{type: :number}
          })

  # Each column's values come in a mode, so the held rows and the late ones often share a
  # form (they are spliced in) and sometimes don't (the chunk is written again).
  defp value("s", :plain), do: member_of(["x", "yy", "é", "", nil])
  defp value("s", :other), do: member_of(["zzz", nil])
  defp value("c", :plain), do: member_of(["a", "b", "c", nil])
  defp value("c", :other), do: member_of(["d", "a", nil])
  defp value("b", :plain), do: member_of(["a", nil])
  defp value("b", :other), do: one_of([boolean(), constant("a")])
  defp value("u", :plain), do: map(integer(0..5), &DateTime.add(@t0, &1 * 60))
  defp value("u", :other), do: member_of([DateTime.add(@t0, 1, :microsecond), nil])
  defp value("day", :plain), do: map(integer(0..5), &Date.add(~D[2026-01-01], &1))
  defp value("day", :other), do: constant(nil)
  defp value("k", :plain), do: member_of([{:color, :red}, nil])
  defp value("k", :other), do: member_of([{:series, 3}, nil])
  defp value("v", :plain), do: one_of([integer(0..3), constant(nil)])
  defp value("v", :other), do: float(min: -1.0, max: 1.0)

  @columns ~w(s c b u day k v)

  defp modes,
    do: fixed_map(for c <- @columns, into: %{}, do: {c, member_of([:plain, :plain, :other])})

  defp row(t, modes) do
    fixed_map(
      for c <- @columns,
          into: %{"id" => integer(0..15), "t" => constant(t)},
          do: {c, value(c, modes[c])}
    )
  end

  defp rows(ts, modes), do: ts |> Enum.map(&row(&1, modes)) |> fixed_list()

  defp order_key(nil), do: {1, 0}
  defp order_key(t), do: {0, t}

  defp case_gen do
    gen all(
          names <- list_of(member_of(@columns), max_length: 4),
          held_modes <- modes(),
          late_modes <- modes(),
          held_at <-
            list_of(one_of([integer(0..40), constant(nil)]), min_length: 1, max_length: 40),
          held <- rows(Enum.sort_by(held_at, &order_key/1), held_modes),
          # Mostly late: before the last held row, at it, or after it, or with none.
          stream_at <-
            list_of(
              frequency([
                {6, integer(0..40)},
                {1, integer(40..50)},
                {1, constant(nil)}
              ]),
              min_length: 1,
              max_length: 20
            ),
          stream <- rows(stream_at, late_modes),
          sizes <- list_of(integer(1..5), min_length: 1, max_length: 20)
        ) do
      header = for {name, _type} = column <- @header, name in ["id", "t" | names], do: column
      %{header: header, held: held, stream: stream, sizes: sizes}
    end
  end

  defp table(rows, header) do
    Table.new!(
      for({name, type} <- header, do: {name, type, Enum.map(rows, & &1[name])}),
      origin: %{source: "s", resolution: 1, window: "t", span: nil}
    )
  end

  defp change(rows),
    do: %{insert: rows, retract: [], replace: [], schema: @schema, settled: nil, thinned: false}

  defp chunks(table), do: for({chunk, 0, _n} <- Table.chunks(table), do: chunk)

  # The stream applied in increments of `batches`, each through the reference too where
  # `check?`: the same chunks as read, faults and next position.
  defp streamed(held, header, batches, check?) do
    Enum.reduce(batches, held, fn batch, table ->
      change = change(batch)
      {applied, [], 0} = Table.apply(table, change)

      if check? do
        state = %{
          header: header,
          origin: Table.origin(table),
          chunks: chunks(table),
          next: table.next
        }

        {reference, next, [], 0} = ApplyReference.run(state, change)
        reference = Enum.reject(reference, &(Chunk.size(&1) == 0))
        assert AsRead.chunks(chunks(applied), reference) == reference
        assert applied.next == next
      end

      applied
    end)
  end

  # A table's chunks as read: any holding late rows as side rows merged into its base.
  defp as_read(table) do
    for chunk <- chunks(table),
        do: if(Chunk.delta?(chunk), do: AsRead.merged(chunk), else: chunk)
  end

  defp batches([], _sizes), do: []

  defp batches(rows, sizes) do
    [size | sizes] = if sizes == [], do: [1], else: sizes
    {batch, rest} = Enum.split(rows, size)
    [batch | batches(rest, sizes ++ [size])]
  end

  @tag verifies: "late-row-stream"
  property "late rows build the same table one at a time, in batches or all at once" do
    check all(c <- case_gen(), max_runs: 200) do
      held = table(c.held, c.header)
      singles = streamed(held, c.header, Enum.map(c.stream, &[&1]), true)
      batched = streamed(held, c.header, batches(c.stream, c.sizes), false)
      whole = streamed(held, c.header, [c.stream], false)

      assert as_read(batched) == as_read(singles)
      assert as_read(whole) == as_read(singles)
    end
  end

  @tag verifies: "late-row-stream"
  test "late rows stay side rows of the chunk's delta until they reach a quarter of its base, or the chunk is next written" do
    held =
      table(
        for(t <- 0..39, do: %{"id" => t, "t" => t * 10, "s" => "r#{t}"}),
        Enum.take(@header, 3)
      )

    late = for t <- 0..9, do: %{"id" => 100 + t, "t" => t * 10 + 5, "s" => "l#{t}"}

    {table, sides} =
      Enum.reduce(late, {held, []}, fn row, {table, sides} ->
        {table, [], 0} = Table.apply(table, change([row]))
        [chunk] = chunks(table)
        {table, [Chunk.delta?(chunk) | sides]}
      end)

    # Nine side rows are under a quarter of the 40 held; the tenth reaches it, and they
    # are merged into the base.
    assert Enum.reverse(sides) == List.duplicate(true, 9) ++ [false]
    assert [chunk] = chunks(table)
    read = for {row, {:base, _i}} <- Chunk.read(chunk), do: {row["t"], row["s"]}

    assert read ==
             Enum.sort(
               for row <-
                     chunks(held)
                     |> hd()
                     |> Chunk.read()
                     |> Enum.map(&elem(&1, 0))
                     |> Kernel.++(late),
                   do: {row["t"], row["s"]}
             )

    # A chunk next written otherwise, here by a row in order, has its side rows merged
    # into its base first, and the row joined after them.
    {table, [], 0} = Table.apply(held, change(Enum.take(late, 3)))
    assert [%{} = chunk] = chunks(table)
    assert Chunk.delta?(chunk)

    # A combining step's inverse update reads the side rows as inserted, nothing removed
    # (spec/04 §1.5), each where it reads.
    changes = Chunk.changes(chunk)
    assert {_removed, 0, 0} = changes.removed
    assert {inserted, 0, 3} = changes.inserted
    assert Chunk.values(inserted, "s", 0, 3) == ["l0", "l1", "l2"]
    assert changes.side == {1, 3, 5}
    {table, [], 0} = Table.apply(table, change([%{"id" => 1, "t" => 1_000, "s" => "z"}]))
    assert [chunk] = chunks(table)
    refute Chunk.delta?(chunk)
    assert Chunk.size(chunk) == 44
  end
end
