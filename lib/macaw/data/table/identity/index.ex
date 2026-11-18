defmodule Macaw.Data.Table.Identity.Index do
  @moduledoc false
  # A holding's identity index held packed, off the process heap (macaw_data#373, spec/01
  # §4.2): each identity's key to the chunk ids holding a row of it, one entry a row, as
  # `Table.Identity`'s index always was, but in binaries a heap holds by reference.
  #
  # - `keys`: the distinct keys' encodings (`:erlang.term_to_binary/2`, deterministic),
  #   sorted as binaries, end to end; `offsets`: an int32 per key and one past the last,
  #   where each starts in `keys`. Two keys share an encoding exactly when they are the same
  #   term, as two map keys are one, so a lookup bisects the sorted encodings.
  # - `starts`: an int32 per key and one past the last, where its entries start in
  #   `entries`; `entries`: an int32 a row, the ordinal of its chunk's id in `ids`.
  # - `ids`: the distinct chunk ids, a tuple, one a chunk: the chunk references a holding
  #   holds anyway.
  #
  # Changes since the index was packed are held beside it, `added` and `removed`, each a
  # key's chunk ids, one a row, and read with it; once they hold an eighth of its entries,
  # or 64, they are packed in, so a change costs a constant share of a repacking.

  defstruct keys: <<>>,
            offsets: <<0::32>>,
            starts: <<0::32>>,
            entries: <<>>,
            ids: {},
            size: 0,
            added: %{},
            removed: %{},
            changes: 0

  @type t :: %__MODULE__{}

  @doc false
  # The index of `{key, id}` pairs, one a row.
  @spec pack([{term(), term()}]) :: t()
  def pack(pairs) do
    {ids, ordinals} =
      pairs
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()
      |> then(fn ids -> {List.to_tuple(ids), ids |> Enum.with_index() |> Map.new()} end)

    sorted =
      pairs
      |> Enum.map(fn {key, id} -> {encode(key), Map.fetch!(ordinals, id)} end)
      |> Enum.sort()

    {keys, offsets, starts, entries, _at, _n, _last} =
      Enum.reduce(sorted, {[], [<<0::32>>], [<<0::32>>], [], 0, 0, nil}, fn
        {bytes, o}, {keys, offsets, starts, entries, at, n, bytes} ->
          {keys, offsets, starts, [<<o::32>> | entries], at, n + 1, bytes}

        {bytes, o}, {keys, offsets, starts, entries, at, n, last} ->
          # A new key: the last one's entries end here.
          starts = if last == nil, do: starts, else: [<<n::32>> | starts]
          at = at + byte_size(bytes)

          {[bytes | keys], [<<at::32>> | offsets], starts, [<<o::32>> | entries], at, n + 1,
           bytes}
      end)

    n = length(sorted)
    starts = if sorted == [], do: starts, else: [<<n::32>> | starts]

    %__MODULE__{
      keys: binary(keys),
      offsets: binary(offsets),
      starts: binary(starts),
      entries: binary(entries),
      ids: ids,
      size: n
    }
  end

  defp binary(reversed), do: reversed |> :lists.reverse() |> IO.iodata_to_binary()

  defp encode(key), do: :erlang.term_to_binary(key, [:deterministic])

  @doc false
  # The chunk ids holding a row of `key`, one a row.
  @spec ids(t(), term()) :: [term()]
  def ids(%__MODULE__{} = index, key) do
    held = packed_ids(index, key) ++ Map.get(index.added, key, [])
    Enum.reduce(Map.get(index.removed, key, []), held, &List.delete(&2, &1))
  end

  defp packed_ids(%__MODULE__{size: 0}, _key), do: []

  defp packed_ids(index, key) do
    case find(index, encode(key), 0, div(byte_size(index.offsets), 4) - 2) do
      nil ->
        []

      d ->
        from = int(index.starts, d)
        to = int(index.starts, d + 1)

        for <<o::32 <- binary_part(index.entries, from * 4, (to - from) * 4)>>,
          do: elem(index.ids, o)
    end
  end

  defp find(_index, _bytes, lo, hi) when lo > hi, do: nil

  defp find(index, bytes, lo, hi) do
    mid = div(lo + hi, 2)
    at = int(index.offsets, mid)
    probe = binary_part(index.keys, at, int(index.offsets, mid + 1) - at)

    cond do
      probe == bytes -> mid
      probe < bytes -> find(index, bytes, mid + 1, hi)
      true -> find(index, bytes, lo, mid - 1)
    end
  end

  defp int(binary, i) do
    <<v::32>> = binary_part(binary, i * 4, 4)
    v
  end

  @doc false
  # One row of `key` held in the chunk `id`.
  @spec put(t(), term(), term()) :: t()
  def put(index, key, id) do
    case Map.get(index.removed, key, []) do
      [_ | _] = gone ->
        if id in gone,
          do: changed(%{index | removed: shrink(index.removed, key, gone, id)}),
          else: changed(%{index | added: Map.update(index.added, key, [id], &[id | &1])})

      [] ->
        changed(%{index | added: Map.update(index.added, key, [id], &[id | &1])})
    end
  end

  @doc false
  # One row of `key` no longer held in the chunk `id`; nothing where none is.
  @spec delete(t(), term(), term()) :: t()
  def delete(index, key, id) do
    added = Map.get(index.added, key, [])

    cond do
      id in added ->
        changed(%{index | added: shrink(index.added, key, added, id)})

      id in ids(index, key) ->
        changed(%{index | removed: Map.update(index.removed, key, [id], &[id | &1])})

      true ->
        index
    end
  end

  defp shrink(map, key, ids, id) do
    case List.delete(ids, id) do
      [] -> Map.delete(map, key)
      ids -> Map.put(map, key, ids)
    end
  end

  # A change counted, and the changes packed in once they are an eighth of the entries.
  defp changed(%{changes: c, size: n} = index) when c + 1 < max(64, div(n, 8)),
    do: %{index | changes: c + 1}

  defp changed(index), do: index |> pairs() |> pack()

  @doc false
  # Every `{key, id}` the index holds, one a row, the changes read in: what packing it
  # again reads, and what a test compares.
  @spec pairs(t()) :: [{term(), term()}]
  def pairs(%__MODULE__{} = index) do
    held = packed_pairs(index) ++ for({key, ids} <- index.added, id <- ids, do: {key, id})
    removed = for {key, ids} <- index.removed, id <- ids, do: {key, id}
    held -- removed
  end

  defp packed_pairs(%__MODULE__{size: 0}), do: []

  # Each key decoded once, then its entries; bound in the body, since a binding among a
  # comprehension's filters filters out a key of `false` or `nil`.
  defp packed_pairs(index) do
    Enum.flat_map(0..(div(byte_size(index.offsets), 4) - 2), fn d ->
      at = int(index.offsets, d)

      key =
        :erlang.binary_to_term(binary_part(index.keys, at, int(index.offsets, d + 1) - at), [
          :safe
        ])

      from = int(index.starts, d)
      run = binary_part(index.entries, from * 4, (int(index.starts, d + 1) - from) * 4)
      for <<o::32 <- run>>, do: {key, elem(index.ids, o)}
    end)
  end
end
