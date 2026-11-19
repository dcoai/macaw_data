defmodule Macaw.Data.Source.Manager.Distinct do
  @moduledoc false
  # A column's distinct values, read where they lie (spec/01 §6.4.5): a dictionary column
  # by its codes, folded into a set from the codes' buffer, each string in use read once
  # and copied out of its chunk; any other column folded into a set. No per-row list.

  import Bitwise

  alias Macaw.Data.Table

  @doc false
  # The distinct values of column `name` of `table`, `nil` among them where a row lacks one.
  @spec values(Table.t(), Table.name()) :: [term()]
  def values(table, name) do
    case Table.packed(table, name) do
      nil ->
        []

      pieces ->
        if Enum.all?(pieces, &dictionary?/1),
          do: pieces |> Enum.reduce(MapSet.new(), &from_codes/2) |> MapSet.to_list(),
          else: table |> Table.fold_column(name, MapSet.new(), &put/2) |> MapSet.to_list()
    end
  end

  defp dictionary?({{:dictionary, _codes, _validity, _dictionary, nil}, _offset, _count}),
    do: true

  defp dictionary?(_piece), do: false

  defp put(value, set), do: if(MapSet.member?(set, value), do: set, else: MapSet.put(set, value))

  # A dictionary piece's values: its codes in use, each named once by its dictionary.
  defp from_codes({{:dictionary, codes, validity, {offsets, data}, nil}, offset, count}, values) do
    {used, missing?} =
      used(binary_part(codes, offset * 4, count * 4), offset, validity, %{}, false)

    values = if missing?, do: put(nil, values), else: values

    Enum.reduce(used, values, fn {c, true}, values ->
      <<a::signed-little-32, b::signed-little-32>> = binary_part(offsets, c * 4, 8)
      put(:binary.copy(binary_part(data, a, b - a)), values)
    end)
  end

  # The codes in use and whether a slot is missing, walking the codes' buffer with nothing
  # allocated a slot: the walk's state is its arguments.
  defp used(<<c::little-32, rest::binary>>, slot, validity, used, missing?) do
    cond do
      not valid?(validity, slot) -> used(rest, slot + 1, validity, used, true)
      is_map_key(used, c) -> used(rest, slot + 1, validity, used, missing?)
      true -> used(rest, slot + 1, validity, Map.put(used, c, true), missing?)
    end
  end

  defp used(<<>>, _slot, _validity, used, missing?), do: {used, missing?}

  defp valid?(validity, slot) when is_binary(validity) and byte_size(validity) > div(slot, 8),
    do: (:binary.at(validity, div(slot, 8)) >>> rem(slot, 8) &&& 1) == 1

  defp valid?(_validity, _slot), do: true
end
