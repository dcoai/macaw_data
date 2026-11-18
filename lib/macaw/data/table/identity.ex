defmodule Macaw.Data.Table.Identity do
  @moduledoc false
  # Rows found by their identity (spec/01 §1.4, §4.2, macaw_data#324): a row's identity as
  # a key, the rows of a chunk holding one, and a holding's index from each identity to the
  # chunks that hold it, so a retraction is a lookup and not a scan of what is held.
  #
  # A key is `Schema.identity/2`'s value with its numbers normalized: two values are `==`
  # exactly when their keys are the same term, so an integer and the float equal to it
  # share one, as a retraction's `==` match has them do. One identity field's key is its
  # value's; several fields' is the list of their values' keys in the fields' order. A row
  # missing a value for one has no key (`nil`), and is found by a scan.
  #
  # The index is `%{key => [chunk id]}`, one entry per row: a chunk's id each time the
  # chunk holds a row of that identity. It is built once from a table's identity columns,
  # read where they lie, and kept in step with every change to the table. Only a table
  # whose chunks keep their ids across a change is indexed: one with a source's origin
  # laid by row count (spec/01 §1.1.1). One laid in event time finds a retraction's chunk
  # by its slot instead, and a table of no origin names its chunks by their digests.

  alias Macaw.Data.Table
  alias Macaw.Data.Table.{Bitmap, Chunk, Column}

  @typedoc "An identity's key: a value's, or several values' in the fields' order."
  @type key :: term()

  @typedoc "Each identity's key to the chunk ids holding a row of it, one per row."
  @type index :: %{key() => [term()]}

  @s64_min -0x8000000000000000
  @s64_max 0x7FFFFFFFFFFFFFFF
  # A float64 holds every integer within ±2^53 exactly.
  @exact 0x20000000000000

  @doc false
  # A value's key: a float equal to an integer is that integer, so `==` values share one.
  @spec key(term()) :: term()
  def key(value) when is_float(value) do
    whole = trunc(value)
    if whole == value, do: whole, else: value
  end

  def key(value), do: value

  @doc false
  # The key of `row` under the identity `fields` (each read by either spelling), or `nil`
  # where it lacks a value for one.
  @spec row_key([term()], map()) :: key() | nil
  def row_key([field], row) do
    case Table.get(row, field) do
      nil -> nil
      value -> key(value)
    end
  end

  def row_key(fields, row) do
    keys = Enum.map(fields, &Table.get(row, &1))
    if nil in keys, do: nil, else: Enum.map(keys, &key/1)
  end

  # -- the index ----------------------------------------------------------------------------

  @doc false
  # The index of a table's rows: each row's key to its chunk's id. Each view's run of its
  # chunk is read from the identity columns where they lie (`fold/6`).
  @spec build(Table.t(), [term()]) :: index()
  def build(table, fields) do
    Enum.reduce(Table.chunks(table), %{}, fn {chunk, first, count}, index ->
      add(index, chunk, fields, first, count)
    end)
  end

  @doc false
  # The keys of the run of `count` rows from `first` of `chunk` added under its id.
  @spec add(index(), Chunk.t(), [term()], non_neg_integer(), non_neg_integer()) :: index()
  def add(index, _chunk, _fields, _first, 0), do: index

  def add(index, chunk, fields, first, count) do
    id = Chunk.id(chunk)
    fold(chunk, fields, first, count, index, &put(&2, &1, id))
  end

  @doc false
  # The keys of the run of `count` rows from `first` of `chunk` taken from under its id.
  @spec remove(index(), Chunk.t(), [term()], non_neg_integer(), non_neg_integer()) :: index()
  def remove(index, _chunk, _fields, _first, 0), do: index

  def remove(index, chunk, fields, first, count) do
    id = Chunk.id(chunk)
    fold(chunk, fields, first, count, index, &delete(&2, &1, id))
  end

  @doc false
  # One row of `key` held in the chunk `id`; a row with no key is not indexed.
  @spec put(index(), key() | nil, term()) :: index()
  def put(index, nil, _id), do: index
  def put(index, key, id), do: Map.update(index, key, [id], &[id | &1])

  @doc false
  # One row of `key` no longer held in the chunk `id`.
  @spec delete(index(), key() | nil, term()) :: index()
  def delete(index, nil, _id), do: index

  def delete(index, key, id) do
    case Map.fetch(index, key) do
      {:ok, [^id]} -> Map.delete(index, key)
      {:ok, ids} -> Map.put(index, key, List.delete(ids, id))
      :error -> index
    end
  end

  @doc false
  # The chunk ids holding a row of `key`, each once.
  @spec chunks(index(), key()) :: [term()]
  def chunks(index, key) do
    case Map.get(index, key, []) do
      [_one] = ids -> ids
      ids -> Enum.uniq(ids)
    end
  end

  # -- reading a chunk's identity -------------------------------------------------------------

  @doc false
  # `fun.(key, acc)` folded over the keys of the run of `count` rows from `first`, in order,
  # a row with no key giving `nil`. One identity field of the int64 or float64 form is read
  # from its buffer where it lies, no list of its values made; any other, and several
  # fields, from its values (`Chunk.values/4`).
  @spec fold(Chunk.t(), [term()], non_neg_integer(), non_neg_integer(), acc, (term(), acc ->
                                                                                acc)) :: acc
        when acc: term()
  def fold(chunk, [field], first, count, acc, fun) do
    case Chunk.storage(chunk, field, first, count) do
      {form, data, validity} when form in [:int64, :float64] ->
        if Bitmap.all?(validity, count),
          do: fold_buffer(form, data, acc, fun),
          else: fold_gaps(form, data, validity, 0, acc, fun)

      column ->
        column |> Column.values(count) |> Enum.reduce(acc, &fun.(nil_or_key(&1), &2))
    end
  end

  def fold(chunk, fields, first, count, acc, fun) do
    fields
    |> Enum.map(&Chunk.values(chunk, &1, first, count))
    |> Enum.zip_with(fn values -> if nil in values, do: nil, else: Enum.map(values, &key/1) end)
    |> Enum.reduce(acc, fun)
  end

  defp fold_buffer(:int64, data, acc, fun) do
    for <<v::signed-little-64 <- data>>, reduce: acc, do: (acc -> fun.(v, acc))
  end

  defp fold_buffer(:float64, data, acc, fun) do
    for <<v::float-little-64 <- data>>, reduce: acc, do: (acc -> fun.(key(v), acc))
  end

  defp fold_gaps(_form, <<>>, _validity, _i, acc, _fun), do: acc

  defp fold_gaps(form, <<slot::binary-size(8), rest::binary>>, validity, i, acc, fun) do
    key =
      case {Bitmap.at(validity, i), form, slot} do
        {0, _form, _slot} -> nil
        {1, :int64, <<v::signed-little-64>>} -> v
        {1, :float64, <<v::float-little-64>>} -> key(v)
      end

    fold_gaps(form, rest, validity, i + 1, fun.(key, acc), fun)
  end

  defp nil_or_key(nil), do: nil
  defp nil_or_key(value), do: key(value)

  @doc false
  # The rows of `chunk`, as read, whose key under `fields` is `key`: their indexes, in
  # order. One identity field of the int64 form, or of the float64 form, is searched in its
  # buffer as it lies for the eight bytes the key packs as (both zeros for a zero), each
  # hit on a slot's boundary and present; one of a dictionary with no booleans beside it,
  # for the four bytes of the key's code, looked up once in its strings (macaw_data#342);
  # any other, and several fields, by their values.
  @spec find(Chunk.t(), [term()], key()) :: [non_neg_integer()]
  def find(chunk, fields, key) do
    size = Chunk.size(chunk)

    case {fields, Chunk.storage(chunk, hd(fields), 0, size)} do
      {[_one], {form, data, validity}} when form in [:int64, :float64] ->
        case patterns(form, key) do
          :scan -> scan(chunk, fields, key, size)
          patterns -> patterns |> Enum.flat_map(&hits(data, &1, validity, 0)) |> Enum.sort()
        end

      {[_one], {:dictionary, codes, validity, dictionary, nil}} ->
        case is_binary(key) &&
               Enum.find_index(Column.dictionary_strings(dictionary), &(&1 == key)) do
          code when is_integer(code) -> coded(codes, <<code::little-32>>, validity, 0)
          _none -> []
        end

      _other ->
        scan(chunk, fields, key, size)
    end
  end

  # The bytes a value of `key` is held as in a column of the form, `[]` for a key no slot
  # of it holds, or `:scan` where the bytes don't say.
  defp patterns(:int64, key) when is_integer(key) and key >= @s64_min and key <= @s64_max,
    do: [<<key::signed-little-64>>]

  defp patterns(:int64, _key), do: []

  defp patterns(:float64, 0), do: [<<0.0::float-little-64>>, <<-0.0::float-little-64>>]

  defp patterns(:float64, key) when is_integer(key) and key >= -@exact and key <= @exact,
    do: [<<key / 1::float-little-64>>]

  defp patterns(:float64, key) when is_float(key), do: [<<key::float-little-64>>]
  defp patterns(:float64, key) when is_integer(key), do: :scan
  defp patterns(:float64, _key), do: []

  # Each slot holding `pattern`: a match on a slot's boundary whose slot is present (a
  # missing slot holds zeros); a match across two slots moves the search to the next.
  defp hits(data, pattern, validity, from) do
    case :binary.match(data, pattern, scope: {from, byte_size(data) - from}) do
      :nomatch ->
        []

      {at, 8} when rem(at, 8) == 0 ->
        i = div(at, 8)
        rest = hits(data, pattern, validity, at + 8)
        if Bitmap.at(validity, i) == 1, do: [i | rest], else: rest

      {at, 8} ->
        next = (div(at, 8) + 1) * 8
        if next < byte_size(data), do: hits(data, pattern, validity, next), else: []
    end
  end

  # Each slot of a dictionary's int32 codes holding `pattern`: a match on a slot's boundary
  # whose slot is present (a missing slot holds code 0).
  defp coded(codes, pattern, validity, from) do
    case :binary.match(codes, pattern, scope: {from, byte_size(codes) - from}) do
      :nomatch ->
        []

      {at, 4} when rem(at, 4) == 0 ->
        i = div(at, 4)
        rest = coded(codes, pattern, validity, at + 4)
        if Bitmap.at(validity, i) == 1, do: [i | rest], else: rest

      {at, 4} ->
        next = (div(at, 4) + 1) * 4
        if next < byte_size(codes), do: coded(codes, pattern, validity, next), else: []
    end
  end

  defp scan(chunk, fields, key, size) do
    {found, _i} =
      fold(chunk, fields, 0, size, {[], 0}, fn k, {found, i} ->
        if k === key, do: {[i | found], i + 1}, else: {found, i + 1}
      end)

    Enum.reverse(found)
  end
end
