defmodule Macaw.Data.Table.Column.Splice do
  @moduledoc false
  # Pieces of one column joined in order exactly as packing their values together would
  # pack them (macaw_data#356): an open chunk's rows as read, sliced where late rows go,
  # and the late rows packed by themselves between them. `{:ok, column}` only where the
  # join is byte for byte `Column.pack/3` of every value, so the chunk read from it is
  # the chunk a full rewrite builds; `:repack` wherever it might not be.
  #
  # - int64, float64 and date of one form, text and binary of one form: joined as they
  #   lie (`Column.concat/1`). Packing their values is the same wherever a value lies.
  # - UTC and naive: joined where every present value shares a precision, a piece with
  #   none present sharing any.
  # - a dictionary with no booleans beside it, and a color's terms: joined, then their
  #   codes numbered again in the order the values first appear (`renumbered/1`), as
  #   packing numbers them, whatever order the pieces' dictionaries were in.
  #
  # Every other form, and pieces of different forms, is repacked.

  alias Macaw.Data.Table.{Bitmap, Column}

  @doc false
  @spec splice([{Column.t(), non_neg_integer()}, ...]) :: {:ok, Column.t()} | :repack
  def splice([{{form, _, _}, _} | _] = pieces) when form in [:int64, :float64, :date],
    do: concat_exact(pieces)

  def splice([{{form, _, data, _}, _} | _] = pieces)
      when form in [:text, :binary] and is_binary(data),
      do: concat_exact(pieces)

  def splice([{{form, _, _, _}, _} | _] = pieces) when form in [:utc, :naive] do
    with {:ok, precision} <- shared_precision(pieces),
         {:ok, {^form, us, validity, _p}} <- concat_exact(pieces) do
      {:ok, {form, us, validity, precision}}
    end
  end

  def splice([{{:dictionary, _, _, _, nil}, _} | _] = pieces) do
    case concat_exact(pieces) do
      {:ok, {:dictionary, _, _, _, nil} = joined} -> renumbered(joined)
      _other -> :repack
    end
  end

  def splice([{{:terms, _, _, _}, _} | _] = pieces) do
    case concat_exact(pieces) do
      {:ok, {:terms, _, _, _} = joined} -> renumbered(joined)
      _other -> :repack
    end
  end

  def splice(_pieces), do: :repack

  defp concat_exact(pieces) do
    case Column.concat(pieces) do
      {:ok, column} -> {:ok, column}
      :general -> :repack
    end
  end

  # The precision every present value shares, packing's `6` where none is present.
  defp shared_precision(pieces) do
    shared =
      for {{_form, _us, validity, precision}, n} <- pieces,
          present?(Bitmap.slice(validity, 0, n)),
          uniq: true,
          do: precision

    case shared do
      [] -> {:ok, 6}
      [p] when is_integer(p) -> {:ok, p}
      _several -> :repack
    end
  end

  # A gathered dictionary as packing its values builds it: each present slot's code the
  # order its string first appears among the kept, a missing slot's 0, the dictionary the
  # strings named, in that order.
  @doc false
  @spec renumbered(Column.t()) :: {:ok, Column.t()}
  def renumbered({:dictionary, codes, validity, dictionary, nil}) do
    strings = dictionary |> Column.dictionary_strings() |> List.to_tuple()
    {codes, named} = first_appearance(codes, validity)

    {offsets, data, _at} =
      Enum.reduce(named, {[<<0::32>>], [], 0}, fn code, {offsets, data, at} ->
        s = elem(strings, code)
        at = at + byte_size(s)
        {[<<at::signed-little-32>> | offsets], [s | data], at}
      end)

    dictionary =
      {IO.iodata_to_binary(Enum.reverse(offsets)), IO.iodata_to_binary(Enum.reverse(data))}

    {:ok, {:dictionary, codes, validity, dictionary, nil}}
  end

  # A joined terms column (a color's, `Column.Terms`) as packing its values builds it,
  # numbered as a dictionary is: its terms those named, in the order they first appear.
  def renumbered({:terms, codes, validity, terms}) do
    {codes, named} = first_appearance(codes, validity)
    {:ok, {:terms, codes, validity, named |> Enum.map(&elem(terms, &1)) |> List.to_tuple()}}
  end

  # Codes numbered again in the order they first appear among the present slots, a
  # missing slot's 0, and the old codes named, in that order.
  defp first_appearance(codes, validity) do
    n = div(byte_size(codes), 4)

    {out, _seen, named, _next} =
      Enum.reduce(0..(n - 1)//1, {[], %{}, [], 0}, fn i, {out, seen, named, next} ->
        <<_::binary-size(^i * 4), code::little-32, _::binary>> = codes

        cond do
          Bitmap.at(validity, i) == 0 ->
            {[<<0::32>> | out], seen, named, next}

          is_map_key(seen, code) ->
            {[<<seen[code]::little-32>> | out], seen, named, next}

          true ->
            {[<<next::little-32>> | out], Map.put(seen, code, next), [code | named], next + 1}
        end
      end)

    {IO.iodata_to_binary(Enum.reverse(out)), Enum.reverse(named)}
  end

  # Whether a bitmap has a bit set: its padding bits are 0.
  defp present?(validity), do: validity != <<0::size(bit_size(validity))>>
end
