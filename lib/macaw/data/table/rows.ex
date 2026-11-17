defmodule Macaw.Data.Table.Rows do
  @moduledoc false
  # A table's row view (spec/01 §1.1): `Macaw.Data.Table.rows/1` of a table or any
  # source, `row/2`, and `rows_at/2` gathering many rows by index in one pass. The public
  # functions are `Macaw.Data.Table`'s, which delegate here.

  import Macaw.Data.Lists, only: [is_proper_list: 1]

  alias Macaw.Data.Table
  alias Macaw.Data.Table.{Edge, Read, Reshape, Subset}

  def rows(%Table{} = table), do: {:ok, table_rows(table)}
  def rows(source), do: Edge.rows(source)

  def table_rows(%Table{size: nil} = table), do: table |> Reshape.warm() |> table_rows()

  def table_rows(%Table{names: names} = table) do
    case names do
      [] ->
        List.duplicate(%{}, table.size)

      _ ->
        transpose(names, Enum.map(names, &Read.column(table, &1)), [])
    end
  end

  # One row a step: the heads of every column under the names, then the tails.
  defp transpose(_names, [[] | _], acc), do: :lists.reverse(acc)

  defp transpose(names, columns, acc) do
    {heads, tails} = heads_tails(columns, [], [])
    transpose(names, tails, [:maps.from_list(:lists.zip(names, heads)) | acc])
  end

  defp heads_tails([[head | tail] | columns], heads, tails),
    do: heads_tails(columns, [head | heads], [tail | tails])

  defp heads_tails([], heads, tails), do: {:lists.reverse(heads), :lists.reverse(tails)}

  def row(%Table{size: nil} = table, i), do: table |> Reshape.warm() |> row(i)
  def row(%Table{size: size}, i) when i >= size, do: nil

  def row(%Table{names: names} = table, i) when is_integer(i) and i >= 0,
    do: Map.new(names, &{&1, hd(Read.column(Reshape.slice(table, i, 1), &1))})

  def rows_at(%Table{} = table, indexes) when is_proper_list(indexes) do
    case index_faults(indexes, 0, []) do
      [] -> {:ok, gathered_rows(table, indexes)}
      faults -> {:error, faults}
    end
  end

  def rows_at(%Table{}, _indexes), do: {:error, [{[], {:type, :indexes}}]}

  defp index_faults([], _k, faults), do: :lists.reverse(faults)

  defp index_faults([i | rest], k, faults) when is_integer(i) and i >= 0,
    do: index_faults(rest, k + 1, faults)

  defp index_faults([_i | rest], k, faults),
    do: index_faults(rest, k + 1, [{[k], {:type, :non_neg_integer}} | faults])

  # The rows inside the table gathered in one pass (`Table.Subset.at/2`, the path `Finish`
  # and `Derived.Last` take), then read as the row view; past the end, `nil` in place.
  defp gathered_rows(_table, []), do: []

  defp gathered_rows(%Table{size: nil} = table, indexes),
    do: table |> Reshape.warm() |> gathered_rows(indexes)

  defp gathered_rows(%Table{size: size} = table, indexes) do
    case Enum.filter(indexes, &(&1 < size)) do
      [] -> List.duplicate(nil, length(indexes))
      ^indexes -> subset_rows(table, indexes)
      inside -> in_place(indexes, subset_rows(table, inside), size, [])
    end
  end

  defp subset_rows(table, indexes),
    do: table |> Subset.ready() |> Subset.at(indexes) |> table_rows()

  defp in_place([], [], _size, acc), do: :lists.reverse(acc)

  defp in_place([i | rest], rows, size, acc) when i >= size,
    do: in_place(rest, rows, size, [nil | acc])

  defp in_place([_i | rest], [row | rows], size, acc), do: in_place(rest, rows, size, [row | acc])
end
