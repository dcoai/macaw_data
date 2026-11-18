defmodule Macaw.Data.RowsKeptTest do
  @moduledoc """
  A pack never drops a row (spec/01 §1.1, §3, macaw_data#357): `Table.from/2` and
  `Delivery.table/2` answer a table of as many rows as they were given, or a fault.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Table}
  alias Macaw.Data.Test.Gen

  @tag verifies: "delivery-table-unnamed"
  test "tuple rows without names are a fault at the rows' path, never an empty table" do
    tuples = [{1, 4.0}, {2, 5.0}, {3, 6.0}]

    assert Delivery.table(Delivery.new!(tuples)) == {:error, [{[], :unnamed}]}

    assert Delivery.table(Delivery.new!(Nx.tensor([[1, 2], [3, 4]]))) ==
             {:error, [{[], :unnamed}]}

    assert Delivery.table(Delivery.new!(Nx.tensor([1, 2]))) == {:error, [{[], :unnamed}]}

    assert_raise Macaw.Data.Error, ~r/no names to pack columns by/, fn ->
      Delivery.table!(Delivery.new!(tuples))
    end

    assert Delivery.format_error({[], :unnamed}) =~ "have no names"

    # Rows that do not fit their names are the names' fault, as named_rows/1 answers it.
    assert Delivery.table(Delivery.new!(tuples, names: [:x])) ==
             {:error, [{[:names], {:width, 1, 2}}]}

    assert Delivery.table(Delivery.new!(tuples, names: [:x])) ==
             Delivery.named_rows(Delivery.new!(tuples, names: [:x]))

    # With names, every row is packed.
    assert Delivery.table!(Delivery.new!(tuples, names: [:x, :y])) |> Table.size() == 3
  end

  @tag verifies: "table-edge-rows-kept"
  test "from/2 of rows with no names is a fault, and of keyless rows a table of their count" do
    assert Table.from([{1, 2}, {3, 4}]) == {:error, [{[], :unnamed}]}
    assert Table.from(Nx.tensor([[1, 2], [3, 4]])) == {:error, [{[], :unnamed}]}
    assert Table.from(Nx.tensor([1, 2, 3])) == {:error, [{[], :unnamed}]}

    keyless = Table.from!([%{}, %{}, %{}])
    assert {Table.size(keyless), Table.names(keyless)} == {3, []}
    assert Table.rows(keyless) == {:ok, [%{}, %{}, %{}]}
    assert Table.digest(keyless) != Table.digest(Table.new!([]))

    # A delivery is packed by its own names, as Delivery.table/2 packs it.
    named = Delivery.new!([{1, 2}], names: [:a, :b])
    assert Table.from(named) == Delivery.table(named)
    assert Table.rows(Table.from!(named)) == {:ok, [%{a: 1, b: 2}]}
    assert Table.from(Delivery.new!([{1, 2}])) == {:error, [{[], :unnamed}]}
  end

  @names [:a, :b, "c"]

  defp value, do: one_of([integer(), float(), constant(nil), string(:alphanumeric)])

  # Rows of every shape a delivery takes, `{rows, names, given}`: `given` is how many rows
  # they hold.
  defp shaped do
    bind(integer(0..20), fn n ->
      one_of([
        # Row maps, sparse, empty ones among them.
        map(
          list_of(Gen.map_of(member_of(@names), value(), max_length: 3), length: n),
          &{&1, nil, n}
        ),
        # Tuple rows with names, without, and with names of another width.
        bind(integer(1..3), fn w ->
          bind(member_of([nil, w, w + 1]), fn width ->
            map(
              list_of(map(list_of(integer(), length: w), &List.to_tuple/1), length: n),
              fn rows ->
                {rows, width && Enum.take([:x, :y, :z, :u], width), n}
              end
            )
          end)
        end),
        # A map and a keyword list of columns.
        map(list_of(value(), length: n), &{%{a: &1, b: Enum.reverse(&1)}, nil, n}),
        map(list_of(value(), length: n), &{[a: &1, b: &1], nil, n}),
        # A tensor of rank 2 or 1, with names or without.
        bind(member_of([nil, [:x, :y]]), fn names ->
          map(list_of(list_of(integer(), length: 2), length: max(n, 1)), fn rows ->
            {Nx.tensor(rows), names, max(n, 1)}
          end)
        end),
        bind(member_of([nil, [:x]]), fn names ->
          map(list_of(integer(), length: max(n, 1)), &{Nx.tensor(&1), names, max(n, 1)})
        end),
        # A table passes as it is.
        map(list_of(value(), length: n), &{Table.from!(a: &1), nil, n})
      ])
    end)
  end

  @tag verifies: "table-edge-rows-kept"
  property "a pack answers as many rows as it was given, or a fault, never fewer" do
    check all({rows, names, given} <- shaped(), max_runs: 300) do
      delivery = Delivery.new!(rows, names: names)

      for packed <- [Delivery.table(delivery), Table.from(delivery)] do
        case packed do
          {:ok, table} -> assert Table.size(table) == given
          {:error, [_ | _]} -> :ok
        end
      end

      case Table.from(rows) do
        {:ok, table} -> assert Table.size(table) == given
        {:error, [_ | _]} -> assert Table.unnamed?(rows)
      end

      # Rows with names are packed, never refused for want of them.
      if names != nil and Table.unnamed?(rows) and match?({:ok, _}, Delivery.named_rows(delivery)),
        do: assert({:ok, %Table{}} = Delivery.table(delivery))
    end
  end
end
