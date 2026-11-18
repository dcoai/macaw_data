defmodule Macaw.Data.Table.Apply do
  @moduledoc false
  # One increment's changes applied to a table's chunks (spec/01 §1.1.4), in §4.2's order:
  # row retractions, then range retractions, then insertions. Each lands where its slot is:
  # in an open chunk's new contents, or in a settled chunk's delta, its base untouched. The
  # changes come already judged (lateness, overlaps, conflicts: `Push.Changes`); matching a
  # retraction against what is held is done here, in the chunk of its slot, and never
  # guesses.

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Table.{Chunk, Column, Delta, Identity, Origin}

  @doc false
  # `{chunks, next, faults, unheld, index}`: the table's whole chunks after the change, the
  # source position after its last row, the faults in order, the retractions a thinned
  # holding lacks, and the holding's identity index kept in step (`Table.Identity`),
  # `nil` for a table not indexed. `change.index` is that index of the chunks given, or
  # `nil`; only a table laid by row count under a source's origin is indexed.
  def run(%{header: header, origin: origin, chunks: chunks, next: next}, change) do
    schema = change.schema

    ctx = %{
      header: header,
      columns: columns(header),
      origin: origin,
      windowed?: Origin.windowed?(origin),
      schema: schema,
      time: (origin && origin.window) || (schema && Schema.window_field(schema)),
      identity: if(schema, do: Schema.identity(schema), else: []),
      settled: change.settled,
      thinned?: change.thinned,
      indexed?: Map.get(change, :index) != nil
    }

    {retract, keys} = Enum.map_reduce(change.retract, %{}, &edge(&1, &2, ctx))

    {replace, keys} =
      Enum.map_reduce(change.replace, keys, fn range, keys ->
        {rows, keys} = Enum.map_reduce(range.rows, keys, &edge(&1, &2, ctx))
        {%{range | rows: rows}, keys}
      end)

    {inserted, _keys} = Enum.map_reduce(change.insert, keys, &edge(&1, &2, ctx))
    insert = Enum.flat_map(replace, & &1.rows) ++ inserted

    case packs(insert, ctx) do
      {:ok, packed} ->
        state = %{
          chunks: chunks,
          next: next,
          faults: [],
          unheld: 0,
          touched: MapSet.new(),
          index: Map.get(change, :index)
        }

        state = Enum.reduce(retract, state, &retract(&1, &2, ctx))
        state = Enum.reduce(replace, state, &range(&1, &2, ctx))
        state = insert(insert, state, Map.put(ctx, :packed, packed))
        chunks = Enum.map(state.chunks, &compacted(&1, state.touched))
        {chunks, state.next, Enum.reverse(state.faults), state.unheld, state.index}

      {:error, faults} ->
        {chunks, next, [{:table, faults}], 0, Map.get(change, :index)}
    end
  end

  # Rows given as the edge reads them, as `Delivery.table/2` packs: a time column's ISO
  # strings, dates and naive times as `DateTime`s, a category's atom as its string. Each
  # raw key's column is looked up once per change and kept in `keys` (macaw_data#344), so
  # a key is spelled once, not once a row.
  defp edge(%_{} = row, keys, ctx), do: row |> Map.from_struct() |> edge(keys, ctx)

  defp edge(row, keys, ctx) do
    {pairs, keys} =
      Enum.map_reduce(row, keys, fn {key, value}, keys ->
        {column, keys} = keyed(key, keys, ctx)

        case column do
          {name, type} -> {{name, Table.at_edge(type, value)}, keys}
          nil -> {{key, value}, keys}
        end
      end)

    {Map.new(pairs), keys}
  end

  defp keyed(key, keys, ctx) do
    case keys do
      %{^key => column} ->
        {column, keys}

      _new ->
        column = column(key, ctx)
        {column, Map.put(keys, key, column)}
    end
  end

  # The header mapped once per increment (macaw_data#215): each column's spelling to its
  # `{name, type}`, the first column of a spelling winning, so a row key finds its column
  # by one lookup, not a scan of the header. A name that is `nil` or `false` is no column,
  # as the scan never answered it.
  defp columns(header) do
    for {name, _type} = column <- Enum.reverse(header),
        name not in [nil, false],
        into: %{},
        do: {key_spelling(name), column}
  end

  # The column a row key spells, `{name, type}`, or `nil`. A key that spells nothing is
  # compared with each name by `==`, as a term that is no map key's spelling.
  defp column(key, ctx) when is_atom(key) or is_binary(key) or is_number(key),
    do: Map.get(ctx.columns, key_spelling(key))

  defp column(key, ctx) do
    Enum.find(ctx.header, fn {name, _type} ->
      name not in [nil, false] and key_spelling(name) == key
    end)
  end

  # A row key as a name's spelling: a key that spells nothing (a row map's keys are its
  # own) is itself, and is no column.
  defp key_spelling(key) when is_atom(key) or is_binary(key) or is_number(key),
    do: to_string(key)

  defp key_spelling(key), do: key

  # The rows to be inserted packed, each column a canonical chunk's run of them at a time
  # as `Table.new/2` packs a table of them, its faults as it answers them; none applies if
  # any (macaw_data#204). `{:ok, columns}`, the columns by name where the rows are one run
  # (`nil` where they are none or several), which an insertion of exactly these rows in
  # this order holds as they are; or `{:error, faults}`.
  defp packs([], _ctx), do: {:ok, nil}

  defp packs(rows, ctx) do
    runs = Enum.chunk_every(rows, Table.chunk_rows())

    {columns, faults} =
      Enum.reduce(ctx.header, {%{}, []}, fn {name, type}, {columns, faults} ->
        {pieces, faults, _at} =
          Enum.reduce(runs, {[], faults, 0}, fn run, {pieces, faults, at} ->
            case Column.piece(type, Enum.map(run, &Map.get(&1, name)), name, at) do
              {:ok, column} -> {[column | pieces], faults, at + length(run)}
              {:error, more} -> {pieces, more ++ faults, at + length(run)}
            end
          end)

        {Map.put(columns, name, pieces), faults}
      end)

    case {faults, runs} do
      {[], [_one]} -> {:ok, Map.new(columns, fn {name, [column]} -> {name, column} end)}
      {[], _several} -> {:ok, nil}
      # Each value's fault is its own path, so the order is Table.new/2's.
      _faults -> {:error, Enum.sort_by(faults, &elem(&1, 0))}
    end
  end

  # -- row retractions (spec/01 §4.2) ---------------------------------------------------------

  # A retraction naming a whole identity is found by it (macaw_data#324): in the chunks
  # the holding's index names for it, or the chunk of its slot, or else every chunk, and
  # in each chunk only the rows its identity columns hold it at, read where they lie
  # (`Identity.find/3`). One naming no identity, or under a schema declaring none, reads
  # the rows of those chunks (of every chunk without a slot) and matches each, as it did.
  # Either way the rows matched are the same, in the same order.
  defp retract(retraction, state, ctx) do
    key = if ctx.identity != [], do: Identity.row_key(ctx.identity, retraction)
    candidates = candidates(retraction, key, state, ctx)

    named =
      for {chunk, k} <- candidates,
          {row, i} <- held(chunk, key, ctx),
          names?(retraction, row, ctx),
          do: {row, k, i}

    case Enum.uniq_by(named, &normal(elem(&1, 0))) do
      [_one] ->
        [{row, k, i} | _] = named
        delete(state, k, i, row, ctx)

      [] when ctx.thinned? ->
        %{state | unheld: state.unheld + 1}

      [] ->
        same = same(retraction, key, candidates, state, ctx)

        %{
          state
          | faults: [{:retract, missing(retraction, same, ctx), retraction} | state.faults]
        }

      _several ->
        %{state | faults: [{:retract, :ambiguous, retraction} | state.faults]}
    end
  end

  # The chunks a retraction can be held in, each with its place: the chunk of its slot in
  # event time; the chunks the index names for its identity; else every chunk.
  defp candidates(retraction, _key, state, %{windowed?: true} = ctx) do
    slot = Origin.slot_of(ctx.origin, ctx.time && Table.get(retraction, ctx.time))
    for {chunk, k} <- Enum.with_index(state.chunks), slot_of(chunk) == slot, do: {chunk, k}
  end

  defp candidates(_retraction, key, state, %{indexed?: true}) when key != nil do
    case Identity.chunks(state.index, key) do
      [] ->
        []

      ids ->
        for {chunk, k} <- Enum.with_index(state.chunks), Chunk.id(chunk) in ids, do: {chunk, k}
    end
  end

  defp candidates(_retraction, _key, state, _ctx), do: Enum.with_index(state.chunks)

  # A chunk's rows that may match, each with its index in the chunk as read: those holding
  # the identity `key`, found where the identity columns lie; every row with no key.
  defp held(chunk, nil, _ctx),
    do: chunk |> Chunk.read() |> Enum.with_index(fn {row, _ref}, i -> {row, i} end)

  defp held(chunk, key, ctx) do
    for i <- Identity.find(chunk, ctx.identity, key), do: {hd(Chunk.rows(chunk, i, 1)), i}
  end

  # The held rows of the retraction's identity, for telling a moved row from one not held:
  # all of them, wherever they are. The index names every chunk holding one; a slot names
  # only its own, so in event time every chunk is searched, as every row was read before.
  defp same(_retraction, nil, _candidates, _state, _ctx), do: []

  defp same(_retraction, key, candidates, state, ctx) do
    chunks = if ctx.windowed?, do: Enum.with_index(state.chunks), else: candidates
    for {chunk, _k} <- chunks, {row, _i} <- held(chunk, key, ctx), do: row
  end

  # One held row withdrawn, row `i` of chunk `k` as read: from a settled chunk's delta, or
  # an open chunk written again, its slots cut where they lie (`Chunk.without/2`) or its
  # rows packed again. The index forgets it.
  defp delete(state, k, i, row, ctx) do
    chunk = Enum.at(state.chunks, k)
    state = unindex(state, row, chunk, ctx)

    if settled?(chunk, ctx) do
      delta = chunk.delta || %Delta{window: ctx.time}

      delta =
        case Chunk.ref(chunk, i) do
          {:base, i} -> %{delta | deleted: MapSet.put(delta.deleted, i)}
          {:side, j} -> %{delta | side: List.delete_at(delta.side, j)}
        end

      put(state, k, Chunk.with_delta(chunk, delta))
    else
      case Chunk.without(chunk, i) do
        {:ok, cut} when cut.size > 0 ->
          %{state | chunks: List.replace_at(state.chunks, k, cut)}

        _repack ->
          ref = Chunk.ref(chunk, i)
          rows = for {row, r} <- Chunk.read(chunk), r != ref, do: row
          rewrite(state, k, chunk, rows, ctx)
      end
    end
  end

  defp unindex(%{index: nil} = state, _row, _chunk, _ctx), do: state

  defp unindex(state, row, chunk, ctx),
    do: %{
      state
      | index: Identity.delete(state.index, Identity.row_key(ctx.identity, row), Chunk.id(chunk))
    }

  defp index(%{index: nil} = state, _row, _id, _ctx), do: state

  defp index(state, row, id, ctx),
    do: %{state | index: Identity.put(state.index, Identity.row_key(ctx.identity, row), id)}

  # With identity declared, every field the retraction names equals the row's, the window
  # field compared as instants; without, the whole row.
  defp names?(retraction, row, ctx) do
    case ctx.identity do
      [] ->
        normal(retraction) == normal(row)

      _fields ->
        Enum.all?(retraction, fn {field, value} ->
          held = Table.get(row, field)
          if key_spelling(field) == ctx.time, do: same_time?(held, value), else: held == value
        end)
    end
  end

  # Held only at another window value is a moved row; else it is not held. `same` is
  # every held row of the retraction's identity.
  defp missing(retraction, same, ctx) do
    time = ctx.time && Table.get(retraction, ctx.time)

    if ctx.time != nil and same != [] and
         not Enum.any?(same, &same_time?(Table.get(&1, ctx.time), time)),
       do: :moved,
       else: :not_held
  end

  defp same_time?(a, b), do: a == b or (pos(a) != nil and pos(a) == pos(b))

  defp normal(row), do: Map.new(row, fn {k, v} -> {key_spelling(k), v} end)

  # -- range retractions ----------------------------------------------------------------------

  defp range(%{} = r, state, ctx) do
    predicate = %{
      from: r.from,
      to: r.to,
      identities: identities(r.identities),
      schema: ctx.schema
    }

    {chunks, touched, index} =
      Enum.reduce(state.chunks, {[], state.touched, state.index}, fn chunk,
                                                                     {chunks, touched, index} ->
        cond do
          not reaches?(chunk, r, ctx) ->
            {[chunk | chunks], touched, index}

          # Replaced outright: its slot holds exactly the replacement's rows, inserted next.
          whole?(chunk, r, ctx) ->
            {chunks, touched, unindexed(index, chunk, ctx)}

          settled?(chunk, ctx) ->
            # The predicate reads the base on read; the side chunk, in memory and inserted
            # before it, is filtered now, so a later insertion is never taken by it.
            delta = chunk.delta || %Delta{window: ctx.time}
            side = Enum.reject(delta.side, &Delta.matches?(&1, predicate, ctx.time))
            predicates = delta.predicates ++ [predicate]
            changed = Chunk.with_delta(chunk, %{delta | predicates: predicates, side: side})

            {[changed | chunks], MapSet.put(touched, Chunk.id(chunk)), index}

          true ->
            {gone, rows} =
              chunk
              |> Chunk.read()
              |> Enum.map(&elem(&1, 0))
              |> Enum.split_with(&Delta.matches?(&1, predicate, ctx.time))

            index = Enum.reduce(gone, index, &forget(&2, &1, Chunk.id(chunk), ctx))
            {rewritten(chunk, rows, ctx) ++ chunks, touched, index}
        end
      end)

    %{state | chunks: Enum.reverse(chunks), touched: touched, index: index}
  end

  # The index without a chunk's rows, or one row of a chunk.
  defp unindexed(nil, _chunk, _ctx), do: nil

  defp unindexed(index, chunk, ctx),
    do: Identity.remove(index, chunk, ctx.identity, 0, Chunk.size(chunk))

  defp forget(nil, _row, _id, _ctx), do: nil

  defp forget(index, row, id, ctx),
    do: Identity.delete(index, Identity.row_key(ctx.identity, row), id)

  defp identities(nil), do: nil
  defp identities(ids), do: MapSet.new(ids, &spelled/1)

  defp spelled(v) when is_atom(v) and not is_boolean(v) and v != nil, do: Atom.to_string(v)
  defp spelled(v), do: v

  # Whether a range can reach a chunk's rows: by its slot's span in event time, every
  # chunk otherwise.
  defp reaches?(chunk, %{from: from, to: to}, %{windowed?: true} = ctx) do
    case slot_of(chunk) do
      nil ->
        from == nil and to == nil

      slot ->
        {start, stop} = span(slot, ctx)
        (from == nil or pos(from) < stop) and (to == nil or start < pos(to))
    end
  end

  defp reaches?(_chunk, _range, _ctx), do: true

  # A chunk wholly inside an unrestricted replacement: every identity, its whole span.
  defp whole?(chunk, %{from: from, to: to, identities: nil}, %{windowed?: true} = ctx) do
    case slot_of(chunk) do
      nil ->
        from == nil and to == nil

      slot ->
        {start, stop} = span(slot, ctx)
        (from == nil or pos(from) <= start) and (to == nil or stop <= pos(to))
    end
  end

  defp whole?(_chunk, %{from: nil, to: nil, identities: nil}, _ctx), do: true
  defp whole?(_chunk, _range, _ctx), do: false

  # -- insertions -----------------------------------------------------------------------------

  defp insert([], state, _ctx), do: state

  # Each row's window value is read once (macaw_data#215): its slot key groups the rows,
  # each group's slot term is built once from one of its values, and its position keys the
  # group's sort. The groups and their order are the ones grouping by `Origin.slot_of/2`
  # gives, and each group's rows the ones sorting it by `key/2` gives.
  defp insert(rows, state, %{windowed?: true} = ctx) do
    rows
    |> keyed(ctx)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {_key, [{_sort, row} | _] = group} ->
      {Origin.slot_of(ctx.origin, Table.get(row, ctx.time)), group}
    end)
    |> Enum.sort_by(fn {slot, _group} -> order(slot) end)
    |> Enum.reduce(state, fn {slot, keyed}, state ->
      case Enum.find_index(state.chunks, &(slot_of(&1) == slot)) do
        nil ->
          id = {ctx.origin.source, ctx.origin.resolution, slot}
          {_keyed, group} = sorted(keyed)

          chunk =
            case packed(group, rows, ctx) do
              nil ->
                {:ok, chunk} = Chunk.of_rows(ctx.header, group, id)
                chunk

              columns ->
                Chunk.build(ctx.header, columns, length(group), id)
            end

          at =
            Enum.find_index(state.chunks, &(order(slot_of(&1)) > order(slot))) ||
              length(state.chunks)

          %{state | chunks: List.insert_at(state.chunks, at, chunk)}

        k ->
          chunk = Enum.at(state.chunks, k)

          if settled?(chunk, ctx) do
            # A side chunk holds its rows in the order they came; reading sorts them.
            group = Enum.map(keyed, &elem(&1, 1))
            delta = chunk.delta || %Delta{window: ctx.time}
            put(state, k, Chunk.with_delta(chunk, %{delta | side: delta.side ++ group}))
          else
            {keyed, group} = sorted(keyed)
            written = written(chunk, keyed, group, rows, ctx)
            %{state | chunks: List.replace_at(state.chunks, k, written)}
          end
      end
    end)
  end

  # Aligned by row count: appended to the last chunk, filling its slot before starting new
  # ones. With a window field, the rows stay in its order: a row before the last held is
  # placed in the chunk that spans it, which is written again.
  defp insert(rows, state, %{time: time} = ctx) when time != nil do
    last = last_key(state.chunks, ctx)
    {late, in_order} = Enum.split_with(ordered(rows, ctx), &(key(&1, ctx) < last))
    state = Enum.reduce(late, state, &place(&1, &2, ctx))
    append(in_order, state, rows, ctx)
  end

  defp insert(rows, state, ctx), do: append(rows, state, rows, ctx)

  # An open chunk with `group` inserted, kept in the window field's order, a held row
  # first among equal values (spec/01 §1.1.4) (macaw_data#204). Only the group is sorted.
  # The held rows up to the first one later than the group's earliest are kept as they
  # lie; only those after it are read, merged with the group and packed, and joined after
  # them (`Chunk.written_from/4`): a group starting at or after the last row is appended,
  # nothing read. A chunk the split can't be found in (a delta, a window column of
  # another form) and any column the join can't keep exact is written again from all its
  # rows. Either way the chunk is the one packing its rows in order gives.
  # `keyed` is the sorted group beside each row's order key, `group` its rows.
  defp written(chunk, [{first, _row} | _] = keyed, group, rows, ctx) do
    with false <- Chunk.delta?(chunk) or Chunk.size(chunk) == 0,
         at when is_integer(at) <- split(chunk, first, ctx),
         {:ok, chunk} <- moved(chunk, at, keyed, group, rows, ctx) do
      chunk
    else
      _rewrite ->
        rows = for({row, _} <- Chunk.read(chunk), do: row) ++ group
        {:ok, chunk} = Chunk.of_rows(ctx.header, ordered(rows, ctx), Chunk.id(chunk))
        chunk
    end
  end

  # The increment's packed columns (`packs/2`) where `group`, sorted, is every row it
  # inserts in the order they came, so they are this group's as packed; else `nil`.
  defp packed(group, rows, %{packed: packed}) when packed != nil and group == rows, do: packed
  defp packed(_group, _rows, _ctx), do: nil

  # A late row into the first chunk whose last row comes after it.
  defp place(row, state, ctx) do
    k = Enum.find_index(state.chunks, &(last_key([&1], ctx) > key(row, ctx)))
    chunk = Enum.at(state.chunks, k)
    rows = for({held, _} <- Chunk.read(chunk), do: held) ++ [row]
    state |> rewrite(k, chunk, ordered(rows, ctx), ctx) |> index(row, Chunk.id(chunk), ctx)
  end

  # The order key of the last held row, nothing held before everything: read from the
  # window column's last slot alone (macaw_data#233), or from the last row as read where
  # the chunk holds no window column.
  defp last_key([], _ctx), do: {-1, 0}

  defp last_key(chunks, ctx) do
    chunk = List.last(chunks)

    if List.keymember?(ctx.header, ctx.time, 0),
      do: held_key(chunk, ctx),
      else: chunk |> Chunk.read() |> List.last() |> elem(0) |> key(ctx)
  end

  # The held rows from `at` merged with the group, packed and joined after the rest.
  defp moved(chunk, at, keyed, group, rows, ctx) do
    case Chunk.size(chunk) - at do
      0 ->
        Chunk.written_from(chunk, at, group, packed(group, rows, ctx))

      n ->
        tail = for row <- Chunk.rows(chunk, at, n), do: {key(row, ctx), row}
        Chunk.written_from(chunk, at, merged(tail, keyed, []), nil)
    end
  end

  # Two runs in the window field's order, each row beside its order key, merged into rows,
  # the held row first among equals: the order a stable sort of the held rows and then
  # the group gives.
  defp merged([], group, acc), do: :lists.reverse(acc, Enum.map(group, &elem(&1, 1)))
  defp merged(held, [], acc), do: :lists.reverse(acc, Enum.map(held, &elem(&1, 1)))

  defp merged([{hk, h} | held] = hs, [{gk, g} | group] = gs, acc) do
    if hk <= gk,
      do: merged(held, gs, [h | acc]),
      else: merged(hs, group, [g | acc])
  end

  # Where the group goes: the index of the first held row later than its earliest
  # (`first`, an order key), so every row before it stays where it lies; the chunk's size
  # when none is, read from its last row alone. Found by binary search over the window
  # column's packed positions, which are in its order (spec/01 §1.5); `nil` for a column
  # whose form holds no position to search.
  defp split(chunk, first, ctx) do
    size = Chunk.size(chunk)

    cond do
      held_key(chunk, ctx) <= first ->
        size

      probe = probe(Chunk.packed(chunk, ctx.time)) ->
        search(probe, first, 0, size)

      true ->
        nil
    end
  end

  # The first index in [lo, hi) whose key is after `first`, every key before it not.
  defp search(_probe, _first, lo, lo), do: lo

  defp search(probe, first, lo, hi) do
    mid = div(lo + hi, 2)

    if probe.(mid) > first,
      do: search(probe, first, lo, mid),
      else: search(probe, first, mid + 1, hi)
  end

  # The order key of row i, read from the window column's buffer as it lies: a time's
  # instant (`Origin.position/1`'s microseconds), a number itself. A chunk of a slot holds
  # a value in every row, so validity is not read.
  defp probe({form, us, _validity, _precision}) when form in [:utc, :naive], do: int64(us)
  defp probe({:zoned, us, _validity, _precision, _zones, _codes}), do: int64(us)
  defp probe({:int64, data, _validity}), do: int64(data)

  defp probe({:date, days, _validity}) do
    fn i ->
      <<d::signed-little-32>> = binary_part(days, i * 4, 4)
      {0, d * 86_400_000_000}
    end
  end

  defp probe({:float64, data, _validity}) do
    fn i ->
      <<v::float-little-64>> = binary_part(data, i * 8, 8)
      {0, v}
    end
  end

  defp probe(_column), do: nil

  defp int64(data) do
    fn i ->
      <<v::signed-little-64>> = binary_part(data, i * 8, 8)
      {0, v}
    end
  end

  # The order key of a chunk's last row, read from its window column alone.
  defp held_key(chunk, ctx),
    do: value_key(Chunk.at(chunk, ctx.time, Chunk.size(chunk) - 1))

  defp key(row, ctx), do: value_key(Table.get(row, ctx.time))

  # A group's rows beside their order keys, sorted stably by them as `ordered/2` sorts
  # rows, and the rows alone.
  defp sorted(keyed) do
    keyed = List.keysort(keyed, 0)
    {keyed, Enum.map(keyed, &elem(&1, 1))}
  end

  # Each row's slot key and, beside the row, its order key (`key/2`), from one reading of
  # its window value. Where the increment was packed as one run (`packs/2`) and its window
  # column is a time column in one kind, every position is read from that column
  # (`Column.instants/2`), which packing computed: the instant is not read again.
  defp keyed(rows, ctx) do
    case packed_instants(rows, ctx) do
      {kind, positions} ->
        Enum.zip_with(rows, positions, fn row, p ->
          {slot, p} = Origin.time_key(ctx.origin, kind, p)
          {slot, {position_key(p), row}}
        end)

      nil ->
        Enum.map(rows, fn row ->
          {slot, p} = Origin.slot_key(ctx.origin, Table.get(row, ctx.time))
          {slot, {position_key(p), row}}
        end)
    end
  end

  defp packed_instants(rows, %{packed: %{} = packed, time: time}) do
    with column when is_tuple(column) <- Map.get(packed, time),
         kind when kind != nil <- time_kind(elem(column, 0)),
         positions when is_list(positions) <- Column.instants(column, length(rows)) do
      {kind, positions}
    else
      _general -> nil
    end
  end

  defp packed_instants(_rows, _ctx), do: nil

  defp time_kind(form) when form in [:utc, :zoned], do: DateTime
  defp time_kind(:naive), do: NaiveDateTime
  defp time_kind(:date), do: Date
  defp time_kind(_form), do: nil

  defp value_key(value), do: position_key(Origin.position(value))

  defp position_key(p) when is_number(p), do: {0, p}
  defp position_key(_none), do: {1, 0}

  # Rows in order after every held row (macaw_data#233): the last chunk filled to its
  # room and the rest laid in new chunks. The rows filling it are packed by themselves
  # and joined after its held rows as they lie (`Chunk.written_from/4`), nothing held
  # read; a column the join can't keep exact writes the chunk again from all its rows.
  # Either way the chunk is the one packing its rows in order gives. `inserted` is every
  # row the increment inserts in the order it came, which `ctx.packed` packs.
  defp append([], state, _inserted, _ctx), do: state

  defp append(rows, state, inserted, ctx) do
    {kept, last} =
      case state.chunks do
        [] -> {[], []}
        chunks -> {Enum.drop(chunks, -1), [List.last(chunks)]}
      end

    {laid, next, state} =
      case {ctx.origin, last} do
        {nil, []} ->
          {lay(rows, [], ctx), state.next, state}

        # Without an origin the chunks are aligned from the first row, each named by its
        # digest: the last one filled to a whole chunk, the rest laid after it.
        {nil, [chunk]} ->
          {into, after_} = Enum.split(rows, max(Table.chunk_rows() - Chunk.size(chunk), 0))
          filled = fill(chunk, into, inserted, ctx)
          {[%{filled | id: Chunk.digest(filled)} | lay(after_, [], ctx)], state.next, state}

        {origin, last} ->
          start =
            case last do
              [chunk] -> elem(Chunk.id(chunk), 2)
              [] -> state.next
            end

          room = if last == [], do: 0, else: max(start + Table.chunk_rows() - state.next, 0)
          {into, after_} = Enum.split(rows, room)
          head = for chunk <- last, do: fill(chunk, into, inserted, ctx)
          new = lay(after_, [origin: Map.put(origin, :offset, state.next + length(into))], ctx)
          state = state |> appended(head, into, ctx) |> appended(new, after_, ctx)
          {head ++ new, state.next + length(rows), state}
      end

    %{state | chunks: kept ++ laid, next: next}
  end

  # The rows appended indexed under the chunks they went to, in order: `into` the one chunk
  # it filled, or laid in new chunks, each chunk's size the next run of them.
  defp appended(%{index: nil} = state, _chunks, _rows, _ctx), do: state

  defp appended(state, chunks, rows, ctx) do
    {state, []} =
      Enum.reduce(chunks, {state, rows}, fn chunk, {state, rows} ->
        {mine, rest} = Enum.split(rows, Chunk.size(chunk))
        {Enum.reduce(mine, state, &index(&2, &1, Chunk.id(chunk), ctx)), rest}
      end)

    state
  end

  # The last chunk with `rows` after its held rows: joined, or written again whole.
  defp fill(chunk, rows, inserted, ctx) do
    case Chunk.written_from(chunk, Chunk.size(chunk), rows, packed(rows, inserted, ctx)) do
      {:ok, chunk} ->
        chunk

      :repack ->
        held = for {row, _} <- Chunk.read(chunk), do: row
        {:ok, chunk} = Chunk.of_rows(ctx.header, held ++ rows, Chunk.id(chunk))
        chunk
    end
  end

  defp lay([], _opts, _ctx), do: []

  defp lay(rows, opts, ctx) do
    columns = for {name, type} <- ctx.header, do: {name, type, Enum.map(rows, &Map.get(&1, name))}
    {:ok, table} = Table.new(columns, opts)
    for {chunk, _first, _count} <- Table.chunks(table), do: chunk
  end

  # -- chunks ---------------------------------------------------------------------------------

  defp put(state, k, chunk),
    do: %{
      state
      | chunks: List.replace_at(state.chunks, k, chunk),
        touched: MapSet.put(state.touched, Chunk.id(chunk))
    }

  # An open chunk written again with `rows`: the same id, new contents, a new digest; no
  # chunk when no row is left.
  defp rewrite(state, k, chunk, rows, ctx),
    do: %{
      state
      | chunks: List.replace_at(state.chunks, k, rewritten(chunk, rows, ctx)) |> List.flatten()
    }

  defp rewritten(_chunk, [], _ctx), do: []

  defp rewritten(chunk, rows, ctx) do
    {:ok, chunk} = Chunk.of_rows(ctx.header, rows, Chunk.id(chunk))
    [chunk]
  end

  # A changed settled chunk whose delta has reached a quarter of its base, compacted.
  defp compacted(chunk, touched) do
    if MapSet.member?(touched, Chunk.id(chunk)) and Chunk.due?(chunk),
      do: Chunk.compact(chunk),
      else: chunk
  end

  defp settled?(chunk, %{windowed?: true} = ctx),
    do: Origin.settled?(ctx.origin, slot_of(chunk), ctx.settled)

  defp settled?(_chunk, _ctx), do: false

  defp slot_of(chunk) do
    case Chunk.id(chunk) do
      {_source, _resolution, slot} -> slot
      _other -> :none
    end
  end

  defp span(slot, ctx) do
    start = pos(slot)
    {start, start + span_size(ctx.origin.span)}
  end

  defp span_size(span) when is_number(span), do: span
  defp span_size(span), do: Origin.span_us(span)

  # A slot's place: by its start, the slot `nil` last.
  defp order(nil), do: {1, 0}
  defp order(slot), do: {0, pos(slot)}

  defp ordered(rows, %{time: nil}), do: rows
  defp ordered(rows, ctx), do: Enum.sort_by(rows, &key(&1, ctx))

  defp pos(nil), do: nil

  defp pos(value) do
    case Origin.position(value) do
      :invalid -> nil
      p -> p
    end
  end
end
