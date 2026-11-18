defmodule Macaw.Data.FinishGroupsTest do
  @moduledoc """
  Finishing groups bool and text categories where they lie, and finishes rows input with
  typed readings (macaw_data#363, spec/01 §1.1.6): a table's series grouped on a bool
  column's bits and a text column's offsets are the groups its decoded values give, in
  the same order, no value decoded; and a budget over rows keeps the rows the same
  budget over their table keeps.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Source.{Description, Finish, Request}
  alias Macaw.Data.Source.Finish.Columns
  alias Macaw.Data.Table.Column
  alias Macaw.Data.Test.Trace

  @now ~U[2026-10-27 00:00:00Z]
  @base ~U[2026-01-01 00:00:00Z]

  # A category column's values, held as text, as bools, as a dictionary or as a dictionary
  # beside booleans, with gaps.
  defp category(:text), do: one_of([member_of(["a", "b", "ab", "", "é"]), constant(nil)])
  defp category(:bool), do: one_of([boolean(), constant(nil)])
  defp category(:dictionary), do: one_of([member_of(["x", "y"]), constant(nil)])
  defp category(:mixed), do: one_of([member_of(["x", "y"]), boolean(), constant(nil)])

  defp type(:text), do: :text
  defp type(_form), do: :category

  # A table of the columns, cut into chunks at `cuts`, so a group spans chunks.
  defp table(columns, cuts) do
    n = columns |> hd() |> elem(2) |> length()

    bounds =
      cuts |> Enum.map(&min(&1, n)) |> Enum.uniq() |> Enum.sort() |> Enum.reject(&(&1 in [0, n]))

    pieces =
      Enum.zip([0 | bounds], bounds ++ [n])
      |> Enum.map(fn {from, to} ->
        Table.new!(
          for {name, type, values} <- columns,
              do: {name, type, Enum.slice(values, from..(to - 1)//1)}
        )
      end)

    Enum.reduce(tl(pieces), hd(pieces), fn piece, held ->
      {:ok, joined} = Table.append(held, piece)
      joined
    end)
  end

  # The groups decoding gives: each row's list of values, grouped as Enum.group_by/3 and
  # Map.values/1 give them.
  defp decoded(table, fields) do
    fields
    |> Enum.map(&Table.column(table, &1))
    |> Enum.zip_with(& &1)
    |> Enum.with_index()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.values()
  end

  @tag verifies: "finish-groups"
  property "bool and text categories group as their decoded values do, in the same order" do
    check all(
            forms <-
              list_of(member_of([:text, :bool, :dictionary, :mixed]),
                min_length: 1,
                max_length: 3
              ),
            n <- integer(1..60),
            values <- fixed_list(for form <- forms, do: list_of(category(form), length: n)),
            cuts <- list_of(integer(0..60), max_length: 3),
            drop <- integer(0..5)
          ) do
      columns =
        for {{form, vs}, k} <- Enum.with_index(Enum.zip(forms, values)),
            do: {"c#{k}", type(form), vs}

      fields = for {name, _type, _vs} <- columns, do: name
      # A view from a row past the first, so a run starts inside its chunk.
      table = table(columns, cuts)
      drop = min(drop, n - 1)
      table = Table.slice(table, drop, n - drop)

      assert Columns.groups(table, fields) == decoded(table, fields)
    end
  end

  @tag verifies: "finish-groups"
  test "a bool or a text category is grouped without decoding a value" do
    n = 200

    table =
      Table.new!([
        {"h", :text, for(i <- 0..(n - 1), do: "h#{rem(i, 7)}")},
        {"up", :category, for(i <- 0..(n - 1), do: rem(i, 3) == 0)}
      ])

    for fields <- [["h"], ["up"], ["h", "up"]] do
      assert Trace.calls({Column, :values, 2}, fn -> Columns.groups(table, fields) end) == []
    end
  end

  @tag verifies: "finish-groups"
  property "a budget over rows keeps the rows the same budget over their table keeps" do
    check all(
            n <- integer(1..80),
            form <- member_of([:text, :bool, :dictionary]),
            cats <- list_of(category(form), length: n),
            steps <- list_of(one_of([integer(0..40), constant(nil)]), length: n),
            vs <-
              list_of(one_of([integer(-4..4), float(min: -2.0, max: 2.0), constant(nil)]),
                length: n
              ),
            budget <- integer(1..12),
            reduce <- member_of(["lttb", "m4"])
          ) do
      schema =
        Schema.new!(%{"t" => %{type: :time}, "c" => %{type: :category}, "v" => %{type: :number}})

      ts = Enum.map(steps, &(&1 && DateTime.add(@base, &1, :second)))
      table = Table.new!([{"t", :time, ts}, {"c", type(form), cats}, {"v", :number, vs}])
      rows = for {t, c, v} <- Enum.zip([ts, cats, vs]), do: %{"t" => t, "c" => c, "v" => v}

      request = Request.new!(now: @now, budget: budget)
      description = Description.new!(schema: schema)
      columnar = Finish.finish!(Delivery.new!(table), description, request, reduce: reduce)
      by_rows = Finish.finish!(Delivery.new!(rows), description, request, reduce: reduce)

      kept = for row <- by_rows.rows, do: {row["t"], row["c"], row["v"]}

      assert kept ==
               Enum.zip([
                 Table.column(columnar.rows, "t"),
                 Table.column(columnar.rows, "c"),
                 Table.column(columnar.rows, "v")
               ])

      assert columnar.served == by_rows.served
    end
  end
end
