defmodule Macaw.Data.Table.Read do
  @moduledoc false
  # Reading a table's columns (spec/01 §1.1, §1.1.6): `Macaw.Data.Table.column/2`
  # decoding every value, and `packed/2`, `window/4`, `fold_column/4`, `extent/2` and
  # `count_valid/2` reading the chunks' own buffers where they lie. The public functions
  # are `Macaw.Data.Table`'s, which delegate here.

  alias Macaw.Data.Table
  alias Macaw.Data.Table.{Chunk, Column, Reshape}

  def column(%Table{size: nil} = table, name), do: table |> Reshape.warm() |> column(name)

  def column(%Table{types: types, chunks: chunks}, name) when is_map_key(types, name),
    do:
      Enum.flat_map(chunks, fn {chunk, first, count} ->
        Chunk.values(chunk, name, first, count)
      end)

  def column(%Table{}, _name), do: nil

  def packed(%Table{size: nil} = table, name), do: table |> Reshape.warm() |> packed(name)

  def packed(%Table{types: types, chunks: chunks}, name) when is_map_key(types, name),
    do: for({chunk, first, count} <- chunks, do: {Chunk.packed(chunk, name), first, count})

  def packed(%Table{}, _name), do: nil

  def window(%Table{} = table, name, first, count) do
    faults =
      for {key, v} <- [first: first, count: count],
          not (is_integer(v) and v >= 0),
          do: {[key], {:type, :non_neg_integer}}

    cond do
      faults != [] -> {:error, faults}
      not is_map_key(table.types, name) -> {:ok, nil}
      true -> {:ok, windowed(Reshape.slice(table, first, count), name)}
    end
  end

  defp windowed(%Table{chunks: chunks}, name) do
    for {chunk, first, count} <- chunks do
      offset = rem(first, 8)
      start = first - offset
      {Column.Read.window(Chunk.packed(chunk, name), start, offset + count), offset, count}
    end
  end

  def fold_column(%Table{} = table, name, acc, fun) when is_function(fun, 2) do
    case packed(table, name) do
      nil ->
        nil

      pieces ->
        Enum.reduce(pieces, acc, fn {column, offset, count}, acc ->
          Column.Read.fold(column, offset, count, acc, fun)
        end)
    end
  end

  def extent(%Table{types: types} = table, name) do
    type = Map.get(types, name)

    if type in [:number, :time, :point] do
      table
      |> packed(name)
      |> Enum.reduce(nil, fn {column, offset, count}, held ->
        Column.Read.combine(type, held, Column.Read.extent(type, column, offset, count))
      end)
      |> extent_values(type)
    end
  end

  defp extent_values(nil, _type), do: nil
  defp extent_values(box, :point), do: box
  defp extent_values({{_, least}, {_, greatest}}, _type), do: {least, greatest}

  def count_valid(%Table{} = table, name) do
    case packed(table, name) do
      nil ->
        nil

      pieces ->
        Enum.reduce(pieces, 0, fn {column, offset, count}, n ->
          n + Column.Read.count_valid(column, offset, count)
        end)
    end
  end
end
