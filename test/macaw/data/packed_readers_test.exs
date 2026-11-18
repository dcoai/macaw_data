defmodule Macaw.Data.PackedReadersTest do
  @moduledoc """
  The readers that read packed columns where they lie (macaw_data#343, spec/01 §1.1.6)
  answer what reading every value answered: finishing's series grouped by a category's
  codes keep the rows the rows' own grouping keeps, `Table.equal?/2` over tables with
  deltas is the comparison of their columns, and a combined source's seam over a table
  part, sorted or not, keeps the rows the same part keeps as rows.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Schema, Source, Table}
  alias Macaw.Data.Source.{Combined, Description, Finish, Request, Static}

  @now ~U[2026-11-18 00:00:00Z]

  # -- finishing's series ----------------------------------------------------------------

  # A series schema: a number window, a value, and the category fields named.
  defp series(categories) do
    fields = %{"t" => %{type: :number, window: true}, "v" => %{type: :number}}
    Schema.new!(Enum.reduce(categories, fields, &Map.put(&2, &1, %{type: :category})))
  end

  # A category value: a string of a few, a boolean or an integer (packed beside a
  # dictionary or as terms), or none.
  defp category(kinds) do
    one_of(
      [member_of(["a", "b", "c", "d"]), constant(nil)] ++
        if(:other in kinds, do: [boolean(), integer(0..2)], else: [])
    )
  end

  defp series_rows do
    bind(member_of([[:strings], [:strings, :other]]), fn kinds ->
      list_of(
        fixed_map(%{
          "t" => integer(0..500),
          "host" => category(kinds),
          "zone" => category(kinds),
          "v" => one_of([float(min: -10.0, max: 10.0), constant(nil)])
        }),
        max_length: 120
      )
    end)
  end

  # The rows as a table of chunks of `size` rows.
  defp chunked(rows, size) do
    columns =
      for {name, type} <- [
            {"t", :number},
            {"host", :category},
            {"zone", :category},
            {"v", :number}
          ],
          do: {name, type, Enum.map(rows, & &1[name])}

    tables =
      rows
      |> Enum.chunk_every(size)
      |> Enum.map(fn part ->
        Table.new!(for {name, type, _} <- columns, do: {name, type, Enum.map(part, & &1[name])})
      end)

    case tables do
      [] ->
        Table.new!(columns)

      [first | more] ->
        Enum.reduce(more, first, fn t, acc ->
          {:ok, acc} = Table.append(acc, t)
          acc
        end)
    end
  end

  @tag verifies: "packed-readers"
  property "a budget over a table's series keeps the rows its rows' grouping keeps" do
    check all(
            rows <- series_rows(),
            size <- integer(1..50),
            budget <- integer(1..40),
            categories <- member_of([["host"], ["host", "zone"]])
          ) do
      description = %Description{schema: series(categories)}
      request = Request.new!(now: @now, budget: budget)

      as_rows = Finish.finish(Delivery.new!(rows), description, request)
      as_table = Finish.finish(Delivery.new!(chunked(rows, size)), description, request)

      case {as_rows, as_table} do
        {{:ok, by_rows}, {:ok, by_table}} ->
          assert Table.rows!(by_table.rows) == Delivery.rows!(by_rows)

        {by_rows, by_table} ->
          assert by_rows == by_table
      end
    end
  end

  # -- Table.equal?/2 over deltas --------------------------------------------------------

  @slotted Schema.new!(%{
             "id" => %{type: :category, identity: true},
             "t" => %{type: :number, window: true},
             "v" => %{type: :number}
           })

  defp slotted(rows) do
    Table.new!(
      for(
        {name, type} <- [{"id", :category}, {"t", :number}, {"v", :number}],
        do: {name, type, Enum.map(rows, & &1[name])}
      ),
      origin: %{source: "taps", resolution: 1, window: "t", span: 10}
    )
  end

  defp change(fields),
    do:
      Map.merge(
        %{insert: [], retract: [], replace: [], schema: @slotted, settled: nil, thinned: false},
        Map.new(fields)
      )

  defp held_rows do
    list_of(
      fixed_map(%{
        "id" => member_of(["a", "b", "c"]),
        "t" => integer(0..29),
        "v" => member_of([0, 1, 1.0, -0.0, 0.0])
      }),
      max_length: 40
    )
    |> map(&Enum.sort_by(&1, fn row -> row["t"] end))
  end

  defp changed(table, ids, from, settled) do
    replace = [%{from: from, to: from + 10, identities: ids, rows: []}]
    {table, [], 0} = Table.apply(table, change(settled: settled, replace: replace))
    table
  end

  defp contents(table),
    do: {Table.names(table), for(n <- Table.names(table), do: Table.column(table, n))}

  @tag verifies: "packed-readers"
  property "Table.equal?/2 of tables with deltas is the strict comparison of their columns" do
    check all(
            rows <- held_rows(),
            ids <- list_of(member_of(["a", "b", "c"]), max_length: 3),
            other <- list_of(member_of(["a", "b", "c"]), max_length: 3),
            from <- member_of([0, 10, 20]),
            settled <- member_of([nil, 30])
          ) do
      table = slotted(rows)
      a = changed(table, ids, from, settled)
      b = changed(table, other, from, settled)
      {first, rest} = Enum.split(ids, 1)
      c = table |> changed(first, from, settled) |> changed(rest, from, settled)

      for {x, y} <- [{a, b}, {a, c}, {b, c}, {a, a}, {a, table}] do
        same = Table.size(x) == Table.size(y) and contents(x) === contents(y)
        assert Table.equal?(x, y) == same
        assert Table.equal?(x, y) == (Table.digest(x) == Table.digest(y))
      end
    end
  end

  # -- a combined source's seam ----------------------------------------------------------

  @window Schema.new!(%{"t" => %{type: :number, window: true}, "v" => %{type: :number}})

  defp part(ts, form) do
    rows = Enum.with_index(ts, fn t, i -> %{"t" => t, "v" => i} end)

    case form do
      :rows ->
        Static.new!(rows, schema: @window)

      :table ->
        Static.new!(Table.new!([{"t", :number, ts}, {"v", :number, Enum.map(rows, & &1["v"])}]),
          schema: @window
        )

      :sorted ->
        table = Table.new!([{"t", :number, ts}, {"v", :number, Enum.map(rows, & &1["v"])}])

        {:ok, sorted} =
          Table.from_chunks([{"t", :number}, {"v", :number}], Table.chunks(table), sorted: "t")

        Static.new!(sorted, schema: @window)
    end
  end

  defp fetched(parts, window) do
    {:ok, combined} = Combined.new(parts)
    {:ok, description} = Source.describe(combined, nil)
    Source.fetch(combined, description, Request.new!(window: window, now: @now))
  end

  defp answer({:ok, delivery}), do: {:ok, Delivery.rows!(delivery), delivery.served}
  defp answer(error), do: error

  @tag verifies: "packed-readers"
  property "a seam over a table part, sorted or not, keeps what the part as rows keeps" do
    check all(
            fresh <- list_of(one_of([integer(0..60), constant(nil)]), max_length: 30),
            old <- list_of(one_of([integer(0..60), constant(nil)]), max_length: 30),
            from <- one_of([constant(nil), integer(0..60)]),
            to <- one_of([constant(nil), integer(0..60)])
          ) do
      window = [from, to]
      sorted_old = Enum.sort_by(old, &if(&1 == nil, do: {1, 0}, else: {0, &1}))
      by_rows = answer(fetched([part(fresh, :rows), part(old, :rows)], window))
      assert answer(fetched([part(fresh, :rows), part(old, :table)], window)) == by_rows

      sorted_rows = answer(fetched([part(fresh, :rows), part(sorted_old, :rows)], window))

      assert answer(fetched([part(fresh, :rows), part(sorted_old, :sorted)], window)) ==
               sorted_rows
    end
  end
end
