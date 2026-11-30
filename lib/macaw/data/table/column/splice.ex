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
  # - a dictionary with no booleans beside it, and a `:term` column's terms: joined, then their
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
  # strings named, in that order. With booleans beside it (macaw_data#362), a boolean's
  # slot holds code 0 and names no string, and the booleans are kept while one is left;
  # booleans and no string left are a bool column, as packing them gives one.
  @doc false
  @spec renumbered(Column.t()) :: {:ok, Column.t()}
  def renumbered({:dictionary, codes, validity, dictionary, nil}),
    do: renumber_dictionary(codes, validity, dictionary, nil, nil)

  def renumbered({:dictionary, codes, validity, dictionary, {kinds, values}}) do
    n = div(byte_size(codes), 4)

    cond do
      not present?(kinds) ->
        renumber_dictionary(codes, validity, dictionary, nil, nil)

      named?(validity, kinds, n) ->
        renumber_dictionary(codes, validity, dictionary, kinds, values)

      true ->
        {:ok, {:bool, values, validity}}
    end
  end

  # A joined terms column (a `:term` column's, `Column.Terms`) as packing its values builds it,
  # numbered as a dictionary is: its terms those named, in the order they first appear.
  def renumbered({:terms, codes, validity, terms}) do
    {codes, named} = first_appearance(codes, validity)
    {:ok, {:terms, codes, validity, named |> Enum.map(&elem(terms, &1)) |> List.to_tuple()}}
  end

  defp renumber_dictionary(codes, validity, dictionary, kinds, values) do
    strings = dictionary |> Column.dictionary_strings() |> List.to_tuple()
    {codes, named} = first_appearance(codes, validity, kinds)

    {offsets, data, _at} =
      Enum.reduce(named, {[<<0::32>>], [], 0}, fn code, {offsets, data, at} ->
        s = elem(strings, code)
        at = at + byte_size(s)
        {[<<at::signed-little-32>> | offsets], [s | data], at}
      end)

    dictionary =
      {IO.iodata_to_binary(Enum.reverse(offsets)), IO.iodata_to_binary(Enum.reverse(data))}

    booleans = if kinds, do: {kinds, values}
    {:ok, {:dictionary, codes, validity, dictionary, booleans}}
  end

  # Whether a present slot holds a string, not a boolean beside the dictionary.
  defp named?(validity, kinds, n),
    do: Enum.any?(0..(n - 1)//1, &(Bitmap.at(validity, &1) == 1 and Bitmap.at(kinds, &1) == 0))

  # Codes numbered again in the order they first appear among the present slots, a
  # missing slot's 0 (and a boolean's, where `kinds` marks them), and the old codes
  # named, in that order.
  defp first_appearance(codes, validity, kinds \\ nil) do
    n = div(byte_size(codes), 4)

    {out, _seen, named, _next} =
      Enum.reduce(0..(n - 1)//1, {[], %{}, [], 0}, fn i, {out, seen, named, next} ->
        <<_::binary-size(^i * 4), code::little-32, _::binary>> = codes

        cond do
          Bitmap.at(validity, i) == 0 or (kinds != nil and Bitmap.at(kinds, i) == 1) ->
            {[<<0::32>> | out], seen, named, next}

          is_map_key(seen, code) ->
            {[<<seen[code]::little-32>> | out], seen, named, next}

          true ->
            {[<<next::little-32>> | out], Map.put(seen, code, next), [code | named], next + 1}
        end
      end)

    {IO.iodata_to_binary(Enum.reverse(out)), Enum.reverse(named)}
  end

  @utc {"Etc/UTC", "UTC", 0, 0}

  @doc false
  # A gathered UTC, naive or zoned column as packing its values builds it
  # (macaw_data#362): its precision the one every present value shares, else a byte a
  # slot, a missing one's 0; a zoned column's zones renumbered in the order the present
  # values first appear, and UTC once only UTC is left; a column with no value present the
  # UTC one of precision 6 packing gives any kind of time.
  @spec packed_time(Column.t()) :: Column.t()
  def packed_time({form, us, validity, precision}) when form in [:utc, :naive] do
    case uniform(validity, precision) do
      :none -> {:utc, us, validity, 6}
      precision -> {form, us, validity, precision}
    end
  end

  def packed_time({:zoned, us, validity, precision, zones, codes}) do
    case uniform(validity, precision) do
      :none ->
        {:utc, us, validity, 6}

      precision ->
        {codes, named} = first_appearance(codes, validity)

        case Enum.map(named, &elem(zones, &1)) do
          [@utc] -> {:utc, us, validity, precision}
          named -> {:zoned, us, validity, precision, List.to_tuple(named), codes}
        end
    end
  end

  # The precision every present slot shares, else the bytes as they are; `:none` when no
  # slot is present.
  defp uniform(validity, precision) do
    cond do
      not present?(validity) -> :none
      is_integer(precision) -> precision
      true -> with :mixed <- shared_byte(precision, validity, 0, nil), do: precision
    end
  end

  defp shared_byte(<<>>, _validity, _i, p), do: p

  defp shared_byte(<<b, rest::binary>>, validity, i, p) do
    cond do
      Bitmap.at(validity, i) == 0 -> shared_byte(rest, validity, i + 1, p)
      p == nil or p == b -> shared_byte(rest, validity, i + 1, b)
      true -> :mixed
    end
  end

  @doc false
  # A gathered binary column as packing its strings builds it (macaw_data#362): text once
  # every string left is valid UTF-8, as packing tells it (no string starting with a
  # continuation byte, and the data valid), else binary.
  @spec packed_strings(Column.t()) :: Column.t()
  def packed_strings({:binary, offsets, data, validity} = column) do
    if String.valid?(data) and not continued?(offsets, data),
      do: {:text, offsets, data, validity},
      else: column
  end

  defp continued?(<<a::signed-little-32, b::signed-little-32, _::binary>> = offsets, data) do
    <<_::binary-size(4), rest::binary>> = offsets

    (b > a and match?(<<0b10::2, _::bitstring>>, binary_part(data, a, 1))) or
      continued?(rest, data)
  end

  defp continued?(_last, _data), do: false

  # Whether a bitmap has a bit set: its padding bits are 0.
  defp present?(validity), do: validity != <<0::size(bit_size(validity))>>
end
