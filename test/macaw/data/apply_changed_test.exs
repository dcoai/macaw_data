defmodule Macaw.Data.ApplyChangedTest do
  @moduledoc """
  `Table.apply_changed/2` answers the chunks a change wrote (macaw_data#378, spec/01
  §1.1.4): for generated holdings in slots, settled and open, by row count and of no
  origin, a trimmed one among them, and changes of retractions, range replacements, late
  rows and rows of new slots, `changed` and `dropped` are exactly the difference between
  the table's `{id, version}` chunks before and after, and the table is the one `apply/2`
  answers.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Table.Chunk

  @schema Schema.new!(%{
            "id" => %{type: :number, identity: true},
            "t" => %{type: :number, window: true},
            "s" => %{type: :text},
            "v" => %{type: :number}
          })

  @header [{"id", :number}, {"t", :number}, {"s", :text}, {"v", :number}]

  defp row(id, t), do: %{"id" => id, "t" => t, "s" => "r#{rem(id, 5)}", "v" => rem(id * 7, 11)}

  defp table(rows, origin) do
    rows = Enum.sort_by(rows, & &1["t"])
    columns = for {name, type} <- @header, do: {name, type, Enum.map(rows, & &1[name])}
    Table.new!(columns, if(origin, do: [origin: origin], else: []))
  end

  defp versions(table),
    do: for({c, _, _} <- Table.chunks(table), do: {Chunk.id(c), Chunk.version(c)})

  # What comparing every chunk before and after finds.
  defp difference(before, after_) do
    {old, new} = {versions(before), versions(after_)}
    ids = MapSet.new(new, &elem(&1, 0))

    %{
      changed: Enum.sort(new -- old),
      dropped:
        old |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.reject(&(&1 in ids)) |> Enum.sort()
    }
  end

  defp change(fields),
    do:
      Map.merge(
        %{insert: [], retract: [], replace: [], schema: @schema, settled: nil, thinned: false},
        Map.new(fields)
      )

  defp agrees!(held, change) do
    {applied, faults, unheld, changes} = Table.apply_changed(held, change)
    assert {applied, faults, unheld} == Table.apply(held, change)

    assert %{changed: Enum.sort(changes.changed), dropped: Enum.sort(changes.dropped)} ==
             difference(held, applied)

    # In the table's order.
    order = Enum.filter(versions(applied), &(&1 in changes.changed))
    assert changes.changed == order
  end

  defp changes_gen do
    gen all(
          ts <- list_of(integer(0..60), min_length: 1, max_length: 60),
          picks <-
            list_of(tuple({integer(0..1_000), member_of([:row, :identity])}), max_length: 10),
          inserts <- list_of(integer(0..70), max_length: 12),
          ranges <-
            list_of(
              tuple({integer(0..60), integer(0..20), member_of([nil, :some]), integer(0..4)}),
              max_length: 2
            )
        ) do
      rows = for {t, id} <- Enum.with_index(ts), do: row(id, t)

      retract =
        for {n, how} <- picks do
          r = Enum.at(rows, rem(n, length(rows)))
          if how == :row, do: r, else: Map.take(r, ["id", "t"])
        end

      insert = for {t, i} <- Enum.with_index(inserts), do: row(1_000 + i, t)

      replace =
        for {{from, width, ids, k}, j} <- Enum.with_index(ranges) do
          to = from + width
          identities = if ids, do: Enum.take(Enum.map(rows, & &1["id"]), 3)
          kept = for i <- 0..(k - 1)//1, do: row(2_000 + 10 * j + i, from + rem(i, max(width, 1)))
          kept = if identities, do: Enum.map(kept, &%{&1 | "id" => hd(identities)}), else: kept

          %{
            from: from,
            to: to,
            identities: identities,
            rows: Enum.take(kept, if(ids, do: 1, else: k))
          }
        end

      {rows, retract, insert, replace}
    end
  end

  @tag verifies: "apply-changed"
  property "in slots, settled and open, changed and dropped are what comparing every chunk finds" do
    check all(
            span <- member_of([1, 2, 3, 5]),
            settled <- member_of([nil, 5, 15, 30, 61]),
            {rows, retract, insert, replace} <- changes_gen(),
            which <- member_of([:retract, :insert, :replace, :all])
          ) do
      held = table(rows, %{source: "s", resolution: 1, window: "t", span: span})

      fields =
        case which do
          :retract -> [retract: retract]
          :insert -> [insert: insert]
          :replace -> [replace: replace]
          :all -> [retract: retract, insert: insert, replace: replace]
        end

      agrees!(held, change([settled: settled] ++ fields))
    end
  end

  @tag verifies: "apply-changed"
  property "by row count and of no origin, trimmed or not, changed and dropped are what comparing every chunk finds" do
    check all(
            origin <- member_of([:row_count, nil]),
            {rows, retract, insert, _replace} <- changes_gen(),
            trim <- integer(0..5)
          ) do
      origin = if origin, do: %{source: "s", resolution: 1, window: "t", span: nil}
      held = table(rows, origin)
      held = Table.trim(held, min(trim, Table.size(held) - 1))
      schema = if origin, do: @schema
      agrees!(held, change(retract: retract, insert: insert, schema: schema))
    end
  end

  test "a change that doesn't pack changes nothing, and an empty one nothing" do
    held = table([row(1, 1), row(2, 2)], %{source: "s", resolution: 1, window: "t", span: 1})
    bad = Map.put(row(3, 3), "v", "not a number")

    assert {^held, [{:table, _}], 0, %{changed: [], dropped: []}} =
             Table.apply_changed(held, change(insert: [bad]))

    assert {_held, [], 0, %{changed: [], dropped: []}} = Table.apply_changed(held, change([]))
  end

  test "a chunk every row of which goes is dropped" do
    held = table([row(1, 1), row(2, 9)], %{source: "s", resolution: 1, window: "t", span: 5})
    [{first, _, _}, _] = Table.chunks(held)

    assert {_t, [], 0, %{changed: [], dropped: [id]}} =
             Table.apply_changed(held, change(retract: [row(1, 1)]))

    assert id == Chunk.id(first)
  end
end
