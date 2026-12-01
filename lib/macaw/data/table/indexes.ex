defmodule Macaw.Data.Table.Indexes do
  @moduledoc false
  # Row indexes as the gathers read them (spec/04 §4.1.1, macaw_data#484), in either of two
  # forms, each read where it lies:
  #
  # - **packed**: one binary of little-endian u32, 4 bytes an index, as the native filter
  #   answers its rows. The kernels and the Elixir path read it in place with a `base`
  #   added to each index, so a view's indexes are gathered from its chunk with no pass to
  #   rebase them and no list cell an index;
  # - **a list**, as a step whose indexes come from an Elixir computation (a sort's order, a
  #   reducer's picks, a splice's slots) holds them, already counted from the chunk's first
  #   slot (`base` 0). Packing it would add an Elixir pass costing more reductions than the
  #   kernel's walk of it (a 50,000-row reorder's gather, `Subset.at/2`, within 700,000
  #   reductions as a list, reached 1,080,170 packed first), so it is read as it is.

  @typedoc "Indexes packed (4 bytes an index, little-endian), or a list."
  @type t :: binary() | [non_neg_integer()]

  @doc false
  # `indexes` packed, `base` added to each.
  @spec pack(t(), non_neg_integer()) :: binary()
  def pack(indexes, base \\ 0)
  def pack(indexes, 0) when is_binary(indexes), do: indexes

  def pack(indexes, base) when is_binary(indexes),
    do: for(<<i::little-32 <- indexes>>, into: <<>>, do: <<i + base::little-32>>)

  def pack(indexes, base) when is_list(indexes),
    do: for(i <- indexes, into: <<>>, do: <<i + base::little-32>>)

  @doc false
  @spec count(t()) :: non_neg_integer()
  def count(indexes) when is_binary(indexes), do: div(byte_size(indexes), 4)
  def count(indexes) when is_list(indexes), do: length(indexes)

  @doc false
  @spec empty?(t()) :: boolean()
  def empty?(indexes), do: indexes == <<>> or indexes == []

  @doc false
  # The indexes as a list, `base` added to each: for a form gathered value by value (a
  # `:list` column's terms), which reads them one at a time either way.
  @spec to_list(t(), non_neg_integer()) :: [non_neg_integer()]
  def to_list(indexes, 0) when is_list(indexes), do: indexes
  def to_list(indexes, base) when is_list(indexes), do: for(i <- indexes, do: i + base)
  def to_list(indexes, base), do: for(<<i::little-32 <- indexes>>, do: i + base)

  @doc false
  # The indexes as runs of consecutive ones, `{first, count}` with `base` added, in order.
  @spec runs(t(), non_neg_integer()) :: [{non_neg_integer(), pos_integer()}]
  def runs(indexes, base) when is_list(indexes), do: indexes |> to_list(base) |> list_runs()
  def runs(<<>>, _base), do: []
  def runs(<<i::little-32, rest::binary>>, base), do: runs(rest, i, 1, base, [])

  defp runs(<<j::little-32, rest::binary>>, first, n, base, acc) when j == first + n,
    do: runs(rest, first, n + 1, base, acc)

  defp runs(<<j::little-32, rest::binary>>, first, n, base, acc),
    do: runs(rest, j, 1, base, [{first + base, n} | acc])

  defp runs(<<>>, first, n, base, acc), do: :lists.reverse([{first + base, n} | acc])

  defp list_runs([]), do: []
  defp list_runs([i | rest]), do: list_runs(rest, i, 1, [])

  defp list_runs([j | rest], first, n, acc) when j == first + n,
    do: list_runs(rest, first, n + 1, acc)

  defp list_runs([j | rest], first, n, acc), do: list_runs(rest, j, 1, [{first, n} | acc])
  defp list_runs([], first, n, acc), do: :lists.reverse([{first, n} | acc])
end
