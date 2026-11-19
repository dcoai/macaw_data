defmodule Macaw.Data.Test.ApplyWalked do
  @moduledoc """
  `Macaw.Data.Table.apply/2`'s path as it was before macaw_data#407, frozen: the frame of
  Macaw.Data.Table.Reshape (hidden), every view made whole into a list of chunks and the
  chunks laid as views again, and Macaw.Data.Table.Apply (hidden) as of c12464c, each a
  pass over every chunk held. The byte-equality properties apply a change through both and
  compare every chunk, id, digest and view, the table's size and next position, and what
  the change wrote (`changed`, `dropped`, `before`, the digests kept for hashing), from
  which `Macaw.Data.Source.Push.changed/1` and `Macaw.Data.Source.Push.write_seq/2` are
  learned.
  """

  # The frozen module follows, unchanged but for its name, this moduledoc and the frame.

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Table.{Bitmap, Chunk, Column, Delta, Identity, Origin, Rows}

  @doc false
  # `{chunks, size, next, faults, unheld, index, changes}` as `Reshape.applied/3` laid them.
  def applied(%Table{} = table, change, index) do
    change =
      Map.merge(
        %{insert: [], retract: [], replace: [], schema: nil, settled: nil, thinned: false},
        change
      )

    {chunks, written} = whole_written(table)

    {chunks, next, faults, unheld, index, changes} =
      run(
        %{
          header: Macaw.Data.Table.Reshape.header(table),
          origin: table.origin,
          chunks: chunks,
          next: table.next,
          written: written
        },
        Map.put(change, :index, index)
      )

    views = for chunk <- chunks, Chunk.size(chunk) != 0, do: {chunk, 0, Chunk.size(chunk)}
    counts = Enum.map(views, &elem(&1, 2))
    size = if nil in counts, do: nil, else: Enum.sum(counts)
    {views, size, next, faults, unheld, index, changes}
  end

  defp whole_written(%Table{chunks: views} = table) do
    Enum.map_reduce(views, %{}, fn {chunk, first, count}, written ->
      if first == 0 and count in [nil, Chunk.size(chunk)] do
        {chunk, written}
      else
        whole = made(table, chunk, first, count)
        written = Map.put(written, Chunk.id(chunk), Chunk.version(chunk))
        {whole, Map.put_new(written, Chunk.id(whole), :new)}
      end
    end)
  end

  defp made(%Table{} = table, chunk, first, count) do
    id = if table.origin, do: Chunk.id(chunk)

    case Chunk.cut(chunk, first, count, id) do
      {:ok, chunk} ->
        chunk

      :repack ->
        rows = Rows.table_rows(%Table{table | chunks: [{chunk, first, count}], size: count})
        {:ok, chunk} = Chunk.of_rows(Macaw.Data.Table.Reshape.header(table), rows, id)
        chunk
    end
  end

  @doc false
  # `{chunks, next, faults, unheld, index, changes}`: the table's whole chunks after the
  # change, the source position after its last row, the faults in order, the retractions a
  # thinned holding lacks, the holding's identity index kept in step (`Table.Identity`),
  # `nil` for a table not indexed, and the chunks the change wrote (macaw_data#378):
  # `%{changed: [{id, version}], dropped: [id], before: [{id, version | :new}]}`, `before`
  # each id written with its version before the change. `change.index` is that index of the
  # chunks given, or `nil`; only a table laid by row count under a source's origin is
  # indexed. `written` is the chunks already written before the change, each id with its
  # version before (`Reshape`'s views made whole).
  def run(%{header: header, origin: origin, chunks: chunks, next: next} = table, change) do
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
      indexed?: Map.get(change, :index) != nil,
      hashing: Map.get(change, :hashing, %{})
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
      {:ok, packed, pieces} ->
        state = %{
          chunks: chunks,
          next: next,
          faults: [],
          unheld: 0,
          touched: MapSet.new(),
          written: Map.get(table, :written, %{}),
          hashing: %{},
          hashed: Map.get(change, :hashing, %{}),
          index: Map.get(change, :index),
          gone: %{},
          deltas: %{},
          finders: %{},
          places: nil
        }

        # Each chunk is written once (macaw_data#342): the rows the retractions withdraw
        # are cut together once the last is found, and a settled chunk's delta, composed
        # through every change of the increment, is read into it at the end.
        state = if retract == [], do: state, else: located(state, ctx)
        state = Enum.reduce(retract, state, &retract(&1, &2, ctx))
        state = withdrawn(state, ctx)
        state = Enum.reduce(replace, state, &range(&1, &2, ctx))
        state = insert(insert, state, Map.merge(ctx, %{packed: packed, pieces: pieces}))
        state = with_deltas(state)
        {chunks, changes} = finished(state)
        {chunks, state.next, Enum.reverse(state.faults), state.unheld, state.index, changes}

      {:error, faults} ->
        written = Map.get(table, :written, %{})

        {chunks, changes} =
          finished(%{
            chunks: chunks,
            touched: MapSet.new(),
            written: written,
            hashing: %{},
            hashed: Map.get(change, :hashing, %{})
          })

        {chunks, next, [{:table, faults}], 0, Map.get(change, :index), changes}
    end
  end

  # The chunks compacted where due, and what the change wrote, answered in the same pass
  # (macaw_data#378): each chunk written that is left with rows and a version it didn't have
  # before is changed, with that version; each id written that no chunk left with rows
  # holds is dropped, unless the table didn't hold it before (a chunk laid and then named
  # again, as a chunk of no origin is by its digest). So the answer costs a lookup a chunk
  # beside the compaction's, and
  # the chunks the change wrote.
  # Every chunk compaction can take was written (`touched` is a subset of `written`), so
  # a chunk the change didn't write is passed over after one lookup, and a change that
  # wrote nothing passes over none.
  defp finished(%{written: written} = state) when map_size(written) == 0,
    do: {state.chunks, %{changed: [], dropped: [], before: [], hashing: state.hashed}}

  defp finished(%{written: written} = state) do
    {chunks, {changed, seen}} =
      Enum.map_reduce(state.chunks, {[], %{}}, fn chunk, {changed, seen} = acc ->
        id = Chunk.id(chunk)

        case written do
          %{^id => before} ->
            chunk = compacted(chunk, state.touched)
            {chunk, seen_written(chunk, id, before, changed, seen)}

          _unwritten ->
            {chunk, acc}
        end
      end)

    dropped = for {id, before} <- written, before != :new, not is_map_key(seen, id), do: id

    {chunks,
     %{
       changed: Enum.reverse(changed),
       dropped: dropped,
       before: Map.to_list(written),
       hashing: hashing(state)
     }}
  end

  # The digest contexts a holder keeps for the next change (macaw_data#377): those this
  # change carried on, and those it was given for chunks it didn't write, the rest no
  # longer the chunks'. A chunk's entry is used only while its digest is the chunk's, so
  # one kept past its chunk's next write is never wrong, only idle; past
  # `@hashing_held` entries only this change's are kept.
  @hashing_held 8

  defp hashing(%{hashing: new, hashed: given, written: written}) do
    kept = Map.merge(Map.drop(given, Map.keys(written)), new)
    if map_size(kept) > @hashing_held, do: new, else: kept
  end

  # The stream contexts given for `chunk`'s digest, or `nil`.
  defp contexts(chunk, ctx),
    do: contexts_of(Map.get(ctx.hashing, Chunk.id(chunk)), Chunk.digest(chunk))

  defp contexts_of({digest, contexts}, digest), do: contexts
  defp contexts_of(_entry, _digest), do: nil

  # A chunk written with its digest's contexts carried on, kept for the next change.
  defp hashed(state, _chunk, nil), do: state

  defp hashed(state, chunk, contexts),
    do: %{
      state
      | hashing: Map.put(state.hashing, Chunk.id(chunk), {Chunk.digest(chunk), contexts})
    }

  defp seen_written(chunk, id, before, changed, seen) do
    case Chunk.size(chunk) do
      0 ->
        {changed, seen}

      _rows ->
        version = Chunk.version(chunk)
        changed = if version === before, do: changed, else: [{id, version} | changed]
        {changed, Map.put(seen, id, true)}
    end
  end

  # A chunk the change writes again or drops, recorded by its id with its version before,
  # the first time; a chunk it lays new, by its id alone.
  defp wrote(state, chunk), do: %{state | written: wrote_into(state.written, chunk)}

  defp wrote_into(written, chunk),
    do: Map.put_new(written, Chunk.id(chunk), Chunk.version(chunk))

  defp laid_new(state, chunks),
    do: %{
      state
      | written: Enum.reduce(chunks, state.written, &Map.put_new(&2, Chunk.id(&1), :new))
    }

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
  defp packs([], _ctx), do: {:ok, nil, []}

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
      {[], [_one]} ->
        packed = Map.new(columns, fn {name, [column]} -> {name, column} end)
        {:ok, packed, [{0, length(hd(runs)), packed}]}

      # Every run's pieces are kept, each `{first, count, columns}`, the rows they hold
      # (macaw_data#380): positions are read from them, and a slot's group cut from them.
      {[], _several} ->
        {pieces, _at} =
          runs
          |> Enum.with_index()
          |> Enum.map_reduce(0, fn {run, k}, at ->
            n = length(run)

            {{at, n, Map.new(columns, fn {name, pieces} -> {name, Enum.at(pieces, -1 - k)} end)},
             at + n}
          end)

        {:ok, nil, pieces}

      # Each value's fault is its own path, so the order is Table.new/2's.
      _faults ->
        {:error, Enum.sort_by(faults, &elem(&1, 0))}
    end
  end

  # -- row retractions (spec/01 §4.2) ---------------------------------------------------------

  # A retraction naming a whole identity is found by it (macaw_data#324): in the chunks
  # the holding's index names for it, or the chunk of its slot, or else every chunk, and
  # in each chunk only the rows its identity columns hold it at, read where they lie
  # (`Identity.find/3`), or in the chunk's lookup of its identities, read once a drain
  # (`Identity.finder/2`, macaw_data#361). One naming no identity, or under a schema
  # declaring none, reads the rows of those chunks (of every chunk without a slot) and
  # matches each, as it did. Either way the rows matched are the same, in the same order.
  defp retract(retraction, state, ctx) do
    key = if ctx.identity != [], do: Identity.row_key(ctx.identity, retraction)
    candidates = candidates(retraction, key, state, ctx)
    state = finding(state, candidates, key, ctx)

    named =
      for {chunk, k} <- candidates,
          {row, i} <- held(chunk, k, key, state, ctx),
          names?(retraction, row, ctx),
          do: {row, k, i}

    case Enum.uniq_by(named, &normal(elem(&1, 0))) do
      [_one] ->
        [{row, k, i} | _] = named
        delete(state, k, i, row, ctx)

      [] when ctx.thinned? ->
        %{state | unheld: state.unheld + 1}

      [] ->
        {same, state} = same(retraction, key, candidates, state, ctx)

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
  # Each found by its place, never a walk of the chunks (macaw_data#366): the places of a
  # slot's chunks, and of an id's, are read once a drain (`located/2`).
  defp candidates(retraction, _key, %{places: places}, %{windowed?: true} = ctx) do
    slot = Origin.slot_of(ctx.origin, ctx.time && Table.get(retraction, ctx.time))
    for k <- Map.get(places.by_slot, slot_key(slot), []), do: {elem(places.chunks, k), k}
  end

  defp candidates(_retraction, key, %{places: places} = state, %{indexed?: true})
       when key != nil do
    case Identity.chunks(state.index, key) do
      [] ->
        []

      [id] ->
        for k <- Map.get(places.by_id, id, []), do: {elem(places.chunks, k), k}

      ids ->
        ids
        |> Enum.flat_map(&Map.get(places.by_id, &1, []))
        |> Enum.sort()
        |> Enum.map(&{elem(places.chunks, &1), &1})
    end
  end

  defp candidates(_retraction, _key, state, _ctx), do: state.places.every

  # The chunks as the retractions find them, read once a drain (macaw_data#366): as a
  # tuple, so chunk `k` is `elem/2`; each with its place, in order; the places of each
  # slot's chunks and of each id's, ascending, as walking the chunks finds them. The chunks
  # stand as they are until every retraction is matched (`withdrawn/2`), so these hold.
  defp located(state, ctx) do
    every = Enum.with_index(state.chunks)

    by =
      fn key ->
        every
        |> Enum.reverse()
        |> Enum.reduce(%{}, fn {chunk, k}, by -> Map.update(by, key.(chunk), [k], &[k | &1]) end)
      end

    places = %{
      chunks: List.to_tuple(state.chunks),
      every: every,
      by_slot: if(ctx.windowed?, do: by.(&slot_key(slot_of(&1))), else: %{}),
      by_id: if(ctx.indexed?, do: by.(&Chunk.id/1), else: %{})
    }

    %{state | places: places}
  end

  # A chunk's rows that may match, each with its index in the chunk as read: those holding
  # the identity `key`, found where the identity columns lie; every row with no key. The
  # chunks stand as the increment found them until every retraction is matched
  # (`withdrawn/2`), so a row an earlier retraction withdrew from chunk `k` is passed
  # over: withdrawing rows leaves the others in their order, so what is left, and the
  # order it is found in, is what reading the chunk written after each would give.
  defp held(chunk, k, key, state, ctx) do
    case state.gone do
      %{^k => gone} ->
        for {_row, i} = held <- held_in(chunk, k, key, state.finders, ctx),
            i not in gone,
            do: held

      _none ->
        held_in(chunk, k, key, state.finders, ctx)
    end
  end

  defp held_in(chunk, _k, nil, _finders, _ctx),
    do: chunk |> Chunk.read() |> Enum.with_index(fn {row, _ref}, i -> {row, i} end)

  defp held_in(chunk, k, key, finders, ctx) do
    found =
      case finders do
        %{^k => :direct} -> Identity.find(chunk, ctx.identity, key)
        %{^k => finder} -> Identity.found(finder, key)
      end

    for i <- found, do: {hd(Chunk.rows(chunk, i, 1)), i}
  end

  # How each chunk a retraction of `key` may be held in finds its rows, by its place: read
  # once a drain, the first time a retraction looks in it (`Identity.finder/2`). The chunks
  # stand as the increment found them until every retraction is matched, so each chunk's
  # lookup holds until `withdrawn/2` lays them again.
  defp finding(state, _candidates, nil, _ctx), do: state

  defp finding(state, candidates, _key, ctx) do
    finders =
      Enum.reduce(candidates, state.finders, fn {chunk, k}, finders ->
        if is_map_key(finders, k),
          do: finders,
          else: Map.put(finders, k, Identity.finder(chunk, ctx.identity))
      end)

    %{state | finders: finders}
  end

  # The held rows of the retraction's identity, for telling a moved row from one not held:
  # all of them, wherever they are. The index names every chunk holding one; a slot names
  # only its own, so in event time every chunk is searched, as every row was read before.
  defp same(_retraction, nil, _candidates, state, _ctx), do: {[], state}

  defp same(_retraction, key, candidates, state, ctx) do
    chunks = if ctx.windowed?, do: state.places.every, else: candidates
    state = finding(state, chunks, key, ctx)
    {for({chunk, k} <- chunks, {row, _i} <- held(chunk, k, key, state, ctx), do: row), state}
  end

  # One held row withdrawn, row `i` of chunk `k` as read, kept among the chunk's rows gone
  # until every retraction is matched (`withdrawn/2`). The index forgets it.
  defp delete(state, k, i, row, ctx) do
    state = unindex(state, row, elem(state.places.chunks, k), ctx)
    %{state | gone: Map.update(state.gone, k, MapSet.new([i]), &MapSet.put(&1, i))}
  end

  # Every chunk's withdrawn rows taken out at once (macaw_data#342): a settled chunk's
  # into its delta, which the increment's later changes compose (`with_deltas/1`); an open
  # chunk cut once where its columns lie (`Chunk.without_rows/2`), or its rows left packed
  # again, and dropped when none is left. Each is the chunk withdrawing them one at a time
  # would write: a delta's deleted base rows and side rows are the same whatever order they
  # are taken in, and a chunk packed from the same rows is the same chunk.
  defp withdrawn(%{gone: gone} = state, _ctx) when map_size(gone) == 0,
    do: %{state | finders: %{}, places: nil}

  defp withdrawn(state, ctx) do
    chunks =
      state.chunks
      |> Enum.with_index()
      |> Enum.flat_map(fn {chunk, k} ->
        case state.gone do
          %{^k => gone} -> [{:gone, chunk, Enum.sort(gone)}]
          _held -> [{:held, chunk}]
        end
      end)

    # `n`: how many chunks are laid so far, the place of the next.
    {state, _n} =
      Enum.reduce(chunks, {%{state | chunks: [], gone: %{}, finders: %{}, places: nil}, 0}, fn
        {:held, chunk}, {state, n} ->
          {%{state | chunks: [chunk | state.chunks]}, n + 1}

        {:gone, chunk, gone}, {state, n} ->
          if settled?(chunk, ctx),
            do: {deleted(state, n, chunk, gone, ctx), n + 1},
            else: cut(state, n, chunk, gone, ctx)
      end)

    %{state | chunks: Enum.reverse(state.chunks)}
  end

  # A settled chunk's rows `gone` (indexes as read) in its delta: a base row among the
  # deleted, a side row out of the side chunk. The chunk is laid at `k`.
  defp deleted(state, k, chunk, gone, ctx) do
    delta = delta(state, k, chunk, ctx)
    refs = Enum.map(gone, &Chunk.ref(chunk, &1))
    bases = for {:base, b} <- refs, do: b
    sides = MapSet.new(for {:side, j} <- refs, do: j)

    side =
      if MapSet.size(sides) == 0,
        do: delta.side,
        else: for({row, j} <- Enum.with_index(delta.side), j not in sides, do: row)

    delta = %{delta | deleted: Enum.into(bases, delta.deleted), side: side}
    state = %{state | chunks: [chunk | state.chunks]}
    put_delta(state, k, chunk, delta)
  end

  # An open chunk without its rows `gone`: cut where its columns lie, else its other rows
  # packed again; no chunk when none is left. With how many chunks are then laid. Late
  # rows it holds as side rows are merged into its base first, which reads as it does.
  defp cut(state, n, chunk, gone, ctx) do
    state = wrote(state, chunk)
    chunk = Chunk.compact(chunk)

    case Chunk.without_rows(chunk, gone) do
      {:ok, cut} ->
        {%{state | chunks: [cut | state.chunks]}, n + 1}

      :repack ->
        refs = MapSet.new(gone, &Chunk.ref(chunk, &1))
        rows = for {row, r} <- Chunk.read(chunk), r not in refs, do: row
        written = rewritten(chunk, rows, ctx)
        {%{state | chunks: Enum.reverse(written, state.chunks)}, n + length(written)}
    end
  end

  # The delta of the settled chunk at `k` as the increment's changes so far leave it:
  # composed, not yet read into the chunk (`with_deltas/1`). Deltas are kept by a chunk's
  # place, which every change that lays chunks keeps in step: a chunk's id need not be
  # unique (two slots may name one instant in two kinds of time).
  defp delta(state, k, chunk, ctx) do
    case Map.fetch(state.deltas, k) do
      {:ok, delta} -> delta
      :error -> chunk.delta || %Delta{window: ctx.time}
    end
  end

  defp put_delta(state, k, chunk, delta),
    do: %{
      state
      | deltas: Map.put(state.deltas, k, delta),
        touched: MapSet.put(state.touched, Chunk.id(chunk)),
        written: wrote_into(state.written, chunk)
    }

  # Every settled chunk the increment changed, its delta read into it once.
  defp with_deltas(%{deltas: deltas} = state) when map_size(deltas) == 0, do: state

  defp with_deltas(state) do
    chunks = state.chunks |> Enum.with_index() |> Enum.map(fn {c, k} -> as_read(state, k, c) end)
    %{state | chunks: chunks, deltas: %{}}
  end

  # The settled chunk at `k` as it reads with its delta so far.
  defp as_read(state, k, chunk) do
    case Map.fetch(state.deltas, k) do
      {:ok, delta} -> Chunk.with_delta(chunk, delta)
      :error -> chunk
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

    # Each chunk with its place `k`; `deltas` the composed deltas by the places the chunks
    # are laid at now, `n` the place of the next.
    {chunks, _n, touched, index, deltas, written} =
      state.chunks
      |> Enum.with_index()
      |> Enum.reduce({[], 0, state.touched, state.index, %{}, state.written}, fn {chunk, k},
                                                                                 acc ->
        {chunks, n, touched, index, deltas, written} = acc

        cond do
          not reaches?(chunk, r, ctx) ->
            deltas =
              case Map.fetch(state.deltas, k) do
                {:ok, delta} -> Map.put(deltas, n, delta)
                :error -> deltas
              end

            {[chunk | chunks], n + 1, touched, index, deltas, written}

          # Replaced outright: its slot holds exactly the replacement's rows, inserted next.
          # Its rows are read as its delta so far leaves them, to forget them.
          whole?(chunk, r, ctx) ->
            index = unindexed(index, as_read(state, k, chunk), ctx)
            {chunks, n, touched, index, deltas, wrote_into(written, chunk)}

          settled?(chunk, ctx) ->
            # The predicate reads the base on read; the side chunk, in memory and inserted
            # before it, is filtered now, so a later insertion is never taken by it. The
            # delta is composed, and read into the chunk once (`with_deltas/1`).
            delta = delta(state, k, chunk, ctx)
            side = Enum.reject(delta.side, &Delta.matches?(&1, predicate, ctx.time))
            predicates = delta.predicates ++ [predicate]
            deltas = Map.put(deltas, n, %{delta | predicates: predicates, side: side})
            touched = MapSet.put(touched, Chunk.id(chunk))
            {[chunk | chunks], n + 1, touched, index, deltas, wrote_into(written, chunk)}

          true ->
            {laid, index} = range_cut(chunk, predicate, index, ctx)
            written = if laid == [chunk], do: written, else: wrote_into(written, chunk)
            {Enum.reverse(laid, chunks), n + length(laid), touched, index, deltas, written}
        end
      end)

    %{
      state
      | chunks: Enum.reverse(chunks),
        touched: touched,
        index: index,
        deltas: deltas,
        written: written
    }
  end

  # An open chunk without the rows a range takes out, and the index without them
  # (macaw_data#379): found by bisection over its window column and cut where its columns
  # lie (`Chunk.range_rows/3`, `Chunk.without_rows/2`), the chunk as it is where the range
  # takes nothing; else its rows read, matched and the rest packed again. Either way the
  # chunk is the one packing the rows left builds. Late rows it holds as side rows are
  # merged into its base first, which reads as it does.
  defp range_cut(chunk, predicate, index, ctx) do
    chunk = Chunk.compact(chunk)

    with {:ok, gone} <- Chunk.range_rows(chunk, predicate, ctx.time),
         {:ok, laid} <- range_laid(chunk, gone) do
      rows = for i <- gone, do: hd(Chunk.rows(chunk, i, 1))
      {laid, Enum.reduce(rows, index, &forget(&2, &1, Chunk.id(chunk), ctx))}
    else
      _read ->
        {gone, rows} =
          chunk
          |> Chunk.read()
          |> Enum.map(&elem(&1, 0))
          |> Enum.split_with(&Delta.matches?(&1, predicate, ctx.time))

        index = Enum.reduce(gone, index, &forget(&2, &1, Chunk.id(chunk), ctx))
        {rewritten(chunk, rows, ctx), index}
    end
  end

  defp range_laid(chunk, []), do: {:ok, [chunk]}

  defp range_laid(chunk, gone) do
    case Chunk.without_rows(chunk, gone) do
      {:ok, cut} -> {:ok, [cut]}
      :repack -> :read
    end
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
    |> Enum.with_index()
    |> Enum.group_by(fn {{key, _keyed}, _i} -> key end, fn {{_key, keyed}, i} -> {keyed, i} end)
    |> Map.new(fn {_key, [{{_sort, row}, _i} | _] = group} ->
      {Origin.slot_of(ctx.origin, Table.get(row, ctx.time)), group}
    end)
    |> Enum.sort_by(fn {slot, _group} -> order(slot) end)
    |> then(fn indexed ->
      groups = for {slot, group} <- indexed, do: {slot, Enum.map(group, &elem(&1, 0))}
      keys = Enum.map(groups, &slot_key(elem(&1, 0)))

      # Two slots `==` but not the same term (a float and the integer it equals) put
      # their rows in one chunk, the first's, laid as walking the chunks lays it.
      if length(Enum.uniq(keys)) == length(keys) do
        cut = Map.new(indexed, fn {slot, group} -> {slot_key(slot), cut(group, ctx)} end)
        slotted(groups, state, rows, Map.put(ctx, :cut, cut))
      else
        Enum.reduce(groups, state, &walked(&1, &2, rows, ctx))
      end
    end)
  end

  # Aligned by row count: appended to the last chunk, filling its slot before starting new
  # ones. With a window field, the rows stay in its order: a row before the last held is
  # placed in the chunk that spans it, which is written again.
  defp insert(rows, state, %{time: time} = ctx) when time != nil do
    last = last_key(state.chunks, ctx)
    {late, in_order} = Enum.split_with(ordered(rows, ctx), &(key(&1, ctx) < last))
    state = placed(late, state, ctx)
    append(in_order, state, rows, ctx)
  end

  defp insert(rows, state, ctx), do: append(rows, state, rows, ctx)

  # A slot group's columns cut from the burst's packed pieces where they lie
  # (macaw_data#380), where its rows are a run of the burst in the window field's order:
  # each piece's run of them cut as packing it alone gives (`Chunk.run_columns/4`), runs
  # of two pieces joined as packing them together gives (`Column.Append`). `nil` for any
  # other group, which is packed by itself.
  defp cut([{{key, _row}, first} | rest] = group, %{pieces: [_ | _] = pieces} = ctx) do
    n = length(group)

    with {true, _last} <-
           Enum.reduce_while(rest, {true, {first, key}}, fn {{k, _row}, i}, {true, {j, top}} ->
             if i == j + 1 and k >= top,
               do: {:cont, {true, {i, k}}},
               else: {:halt, {false, nil}}
           end),
         {:ok, columns} <- from_pieces(pieces, first, n, ctx.header) do
      columns
    else
      _packed -> nil
    end
  end

  defp cut(_group, _ctx), do: nil

  defp from_pieces(pieces, first, n, header) do
    parts =
      for {at, count, columns} <- pieces,
          from = max(first, at),
          to = min(first + n, at + count),
          to > from,
          do: {columns, from - at, to - from}

    parts
    |> Enum.reduce_while(:none, fn {columns, from, count}, acc ->
      case {Chunk.run_columns(header, columns, from, count), acc} do
        {:repack, _acc} -> {:halt, :repack}
        {{:ok, part}, :none} -> {:cont, {part, count}}
        {{:ok, part}, {joined, m}} -> joined_parts(header, {joined, m}, {part, count})
      end
    end)
    |> case do
      {columns, _n} when is_map(columns) -> {:ok, columns}
      _repack -> :repack
    end
  end

  defp joined_parts(header, {left, n}, {right, m}) do
    Enum.reduce_while(header, {:cont, %{}}, fn {name, _type}, {:cont, acc} ->
      case Column.Append.append({left[name], n}, {right[name], m}) do
        {:ok, column} -> {:cont, {:cont, Map.put(acc, name, column)}}
        :repack -> {:halt, :repack}
      end
    end)
    |> case do
      {:cont, columns} -> {:cont, {columns, n + m}}
      :repack -> {:halt, :repack}
    end
  end

  # One slot's rows by walking the chunks for its slot, as before macaw_data#366.
  defp walked({slot, keyed}, state, rows, ctx) do
    case Enum.find_index(state.chunks, &(slot_of(&1) == slot)) do
      nil ->
        chunk = new_chunk(slot, keyed, rows, ctx)

        at =
          Enum.find_index(state.chunks, &(order(slot_of(&1)) > order(slot))) ||
            length(state.chunks)

        # The deltas of the chunks after it move up a place with them.
        deltas = Map.new(state.deltas, fn {k, d} -> {if(k >= at, do: k + 1, else: k), d} end)

        laid_new(%{state | chunks: List.insert_at(state.chunks, at, chunk), deltas: deltas}, [
          chunk
        ])

      k ->
        chunk = Enum.at(state.chunks, k)

        if settled?(chunk, ctx) do
          group = Enum.map(keyed, &elem(&1, 1))
          delta = delta(state, k, chunk, ctx)
          put_delta(state, k, chunk, %{delta | side: delta.side ++ group})
        else
          {keyed, group} = sorted(keyed)

          {chunk_now, contexts} = written(chunk, keyed, group, rows, ctx)

          hashed(
            %{wrote(state, chunk) | chunks: List.replace_at(state.chunks, k, chunk_now)},
            chunk_now,
            contexts
          )
        end
    end
  end

  # Each slot's rows into the chunk of its slot, found by its place, or a new chunk
  # (macaw_data#366): the chunks' places by slot are read once, each written chunk laid
  # once, and the new chunks laid in one pass, each before the first chunk of a later
  # slot, as inserting them one at a time in slot order does, the deltas of the chunks
  # after each moving up a place with them.
  defp slotted(groups, state, rows, ctx) do
    chunks = List.to_tuple(state.chunks)

    firsts =
      state.chunks
      |> Enum.with_index()
      |> Enum.reverse()
      |> Map.new(fn {chunk, k} -> {slot_key(slot_of(chunk)), k} end)

    {state, written, new} =
      Enum.reduce(groups, {state, %{}, []}, fn {slot, keyed}, {state, written, new} ->
        case Map.fetch(firsts, slot_key(slot)) do
          :error ->
            {state, written, [new_chunk(slot, keyed, rows, ctx) | new]}

          {:ok, k} ->
            chunk = elem(chunks, k)

            if settled?(chunk, ctx) do
              # A side chunk holds its rows in the order they came; reading sorts them. The
              # delta is composed, and read into the chunk once (`with_deltas/1`).
              group = Enum.map(keyed, &elem(&1, 1))
              delta = delta(state, k, chunk, ctx)
              {put_delta(state, k, chunk, %{delta | side: delta.side ++ group}), written, new}
            else
              {keyed, group} = sorted(keyed)
              {chunk_now, contexts} = written(chunk, keyed, group, rows, ctx)
              state = state |> wrote(chunk) |> hashed(chunk_now, contexts)
              {state, Map.put(written, k, chunk_now), new}
            end
        end
      end)

    new = Enum.reverse(new)
    state |> rewritten_at(written) |> laid(new) |> laid_new(new)
  end

  defp new_chunk(slot, keyed, rows, ctx) do
    id = {ctx.origin.source, ctx.origin.resolution, slot}
    {_keyed, group} = sorted(keyed)

    case group_packed(slot, group, rows, ctx) do
      nil ->
        {:ok, chunk} = Chunk.of_rows(ctx.header, group, id)
        chunk

      columns ->
        Chunk.build(ctx.header, columns, length(group), id)
    end
  end

  # New chunks, in slot order, each laid before the first held chunk of a later slot, else
  # last: the first place whose running greatest slot order is after the new chunk's,
  # found by bisection. A held chunk's place moves up by the new chunks laid before it.
  defp laid(state, []), do: state

  defp laid(state, new) do
    {greatest, _top} =
      Enum.map_reduce(state.chunks, nil, fn chunk, top ->
        o = order(slot_of(chunk))
        top = if top == nil or o > top, do: o, else: top
        {top, top}
      end)

    greatest = List.to_tuple(greatest)
    n = tuple_size(greatest)

    at =
      Enum.map(new, fn chunk -> {first_after(greatest, order(slot_of(chunk)), 0, n), chunk} end)

    before = Enum.group_by(at, &elem(&1, 0), &elem(&1, 1))

    chunks =
      state.chunks
      |> Enum.with_index()
      |> Enum.flat_map(fn {chunk, k} -> Map.get(before, k, []) ++ [chunk] end)
      |> Kernel.++(Map.get(before, n, []))

    # The places new chunks go are ascending, so how many go at or before `k` is found by
    # bisection too.
    places = at |> Enum.map(&elem(&1, 0)) |> List.to_tuple()
    moved = fn k -> k + first_after(places, k, 0, tuple_size(places)) end
    %{state | chunks: chunks, deltas: Map.new(state.deltas, fn {k, d} -> {moved.(k), d} end)}
  end

  # The first place whose running greatest order is after `o`, `n` when none is.
  defp first_after(_greatest, _o, lo, lo), do: lo

  defp first_after(greatest, o, lo, hi) do
    mid = div(lo + hi, 2)

    if elem(greatest, mid) > o,
      do: first_after(greatest, o, lo, mid),
      else: first_after(greatest, o, mid + 1, hi)
  end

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
         {:ok, chunk, contexts} <- moved(chunk, at, keyed, group, rows, ctx) do
      {chunk, contexts}
    else
      _rewrite ->
        rows = for({row, _} <- Chunk.read(chunk), do: row) ++ group
        {:ok, chunk} = Chunk.of_rows(ctx.header, ordered(rows, ctx), Chunk.id(chunk))
        {chunk, nil}
    end
  end

  # A slot group's columns cut from the burst's pieces (`cut/2`), else as `packed/3`.
  defp group_packed(slot, group, rows, ctx) do
    case ctx do
      %{cut: %{} = cut} -> Map.get(cut, slot_key(slot)) || packed(group, rows, ctx)
      _uncut -> packed(group, rows, ctx)
    end
  end

  # The increment's packed columns (`packs/2`) where `group`, sorted, is every row it
  # inserts in the order they came, so they are this group's as packed; else `nil`.
  defp packed(group, rows, %{packed: packed}) when packed != nil and group == rows, do: packed
  defp packed(_group, _rows, _ctx), do: nil

  # Each late row into the first chunk whose last row comes after it, every chunk written
  # once with all its late rows (macaw_data#342). A source's table is in the order of the
  # window field its origin names (spec/01 §1.5; `Table.new/2` refuses one that is not), so
  # placing rows before a chunk's last leaves its last, and each row's chunk is found from
  # the last keys alone. The rows go in as side rows of the chunk's delta, each where it
  # reads (macaw_data#356): after every row not later than it, so a held row comes first
  # among equals and the late ones in the order they came, the order a stable sort of the
  # chunk's rows and then theirs gives. Neither its base nor its other side rows are read,
  # sorted or packed again (`Chunk.placed/3`). A chunk the rows can't be spliced into
  # exactly is written again from all its rows, in that order. A table under a window
  # field its origin does not name is sorted as its chunks are written (`sorting/3`).
  defp placed([], state, _ctx), do: state

  defp placed(late, state, ctx) do
    if Origin.ordered_by(ctx.origin) == ctx.time,
      do: sides(late, state, ctx),
      else: sorting(late, state, ctx)
  end

  defp sides(late, state, ctx) do
    lasts = state.chunks |> Enum.map(&last_key([&1], ctx)) |> List.to_tuple()

    last = tuple_size(lasts) - 1
    targets = Enum.map(late, fn row -> {target(lasts, key(row, ctx), 0, last), row} end)
    chunks = List.to_tuple(state.chunks)

    written =
      targets
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {k, rows} -> {k, late_rows(elem(chunks, k), rows, ctx)} end)

    state = Enum.reduce(Map.keys(written), state, &wrote(&2, elem(chunks, &1)))
    state = rewritten_at(state, written)
    touched = Enum.reduce(written, state.touched, fn {_k, c}, t -> MapSet.put(t, Chunk.id(c)) end)
    chunks = List.to_tuple(state.chunks)

    Enum.reduce(targets, %{state | touched: touched}, fn {k, row}, state ->
      index(state, row, Chunk.id(elem(chunks, k)), ctx)
    end)
  end

  # The first chunk whose last key is after `key`, found by bisecting the last keys, which
  # ascend in a table in its window field's order (macaw_data#366); a late row is before
  # the last chunk's last key, so there is one.
  defp target(_lasts, _key, lo, lo), do: lo

  defp target(lasts, key, lo, hi) do
    mid = div(lo + hi, 2)

    if elem(lasts, mid) > key,
      do: target(lasts, key, lo, mid),
      else: target(lasts, key, mid + 1, hi)
  end

  # The chunks with those at the places `written` names replaced, laid once.
  defp rewritten_at(state, written) when map_size(written) == 0, do: state

  defp rewritten_at(state, written) do
    chunks =
      state.chunks
      |> Enum.with_index()
      |> Enum.map(fn {chunk, k} -> Map.get(written, k, chunk) end)

    %{state | chunks: chunks}
  end

  # A chunk with its late `rows`, in the window field's order: placed as side rows where
  # each reads, found by binary search over the window column as read; else the chunk
  # written again from its rows and theirs, sorted stably.
  defp late_rows(chunk, rows, ctx) do
    with probe when probe != nil <- placing_probe(chunk, ctx),
         size = Chunk.size(chunk),
         placements = for(row <- rows, do: {search(probe, key(row, ctx), 0, size), row}),
         {:ok, placed} <- Chunk.placed(chunk, ctx.time, placements) do
      placed
    else
      _rewrite ->
        held = for {row, _ref} <- Chunk.read(chunk), do: row
        {:ok, written} = Chunk.of_rows(ctx.header, ordered(held ++ rows, ctx), Chunk.id(chunk))
        written
    end
  end

  # The order key of row `i` of a chunk as read, from its window column's buffer
  # (`probe/1`), a missing value after every value; `nil` where the chunk holds no window
  # column, or one of a form with no position to search.
  defp placing_probe(chunk, ctx) do
    with true <- List.keymember?(ctx.header, ctx.time, 0),
         column = Chunk.packed(chunk, ctx.time),
         probe when probe != nil <- probe(column) do
      validity = Column.validity(column)

      if Bitmap.all?(validity, Chunk.size(chunk)),
        do: probe,
        else: fn i -> if Bitmap.at(validity, i) == 1, do: probe.(i), else: {1, 0} end
    else
      _none -> nil
    end
  end

  # Late rows of a table whose rows need not be in the window field's order (a window field
  # its schema names and its origin does not), each into the first chunk whose last row
  # comes after it, every chunk written once with all its late rows: its rows and theirs
  # sorted stably and packed, the order placing them one at a time gives, a held row first
  # among equals and the late ones in the order they came. Each row finds the chunk it
  # would after the ones before it: placing a row sorts its chunk, so the chunk's last row
  # is then its greatest, which is read once, the first time a row is placed in it.
  defp sorting(late, state, ctx) do
    lasts = state.chunks |> Enum.map(&last_key([&1], ctx)) |> List.to_tuple()
    chunks = List.to_tuple(state.chunks)

    # Each chunk placed in: its held rows, read once, and the late rows it takes, the last
    # first; and each late row's chunk, the last first. A chunk placed in has its last key
    # `{:placed, greatest late key}` until a later row asks for it, when its held rows'
    # greatest is read once.
    {placed, targets, _lasts} =
      Enum.reduce(late, {%{}, [], lasts}, fn row, {placed, targets, lasts} ->
        key = key(row, ctx)
        {k, lasts} = sorting_target(lasts, 0, key, placed, ctx)

        {held, group} =
          case placed do
            %{^k => held} -> held
            _first -> {for({row, _} <- Chunk.read(elem(chunks, k)), do: row), []}
          end

        # A chunk placed in before has its last key read, after `key`, so it stands.
        lasts = if Map.has_key?(placed, k), do: lasts, else: put_elem(lasts, k, {:placed, key})
        {Map.put(placed, k, {held, [row | group]}), [{k, row} | targets], lasts}
      end)

    written =
      Map.new(placed, fn {k, {held, group}} ->
        rows = ordered(held ++ Enum.reverse(group), ctx)
        {:ok, written} = Chunk.of_rows(ctx.header, rows, Chunk.id(elem(chunks, k)))
        {k, written}
      end)

    state = Enum.reduce(Map.keys(written), state, &wrote(&2, elem(chunks, &1)))
    state = rewritten_at(state, written)
    chunks = List.to_tuple(state.chunks)

    targets
    |> Enum.reverse()
    |> Enum.reduce(state, fn {k, row}, state ->
      index(state, row, Chunk.id(elem(chunks, k)), ctx)
    end)
  end

  # The first chunk from `k` whose last key is after `key`, and the last keys with any
  # placed chunk's read on the way: its held rows' greatest key or its late rows', the
  # last once they are sorted.
  defp sorting_target(lasts, k, key, placed, ctx) do
    {last, lasts} =
      case elem(lasts, k) do
        {:placed, late} ->
          {held, _group} = Map.fetch!(placed, k)
          last = Enum.reduce(held, late, &max(&2, key(&1, ctx)))
          {last, put_elem(lasts, k, last)}

        last ->
          {last, lasts}
      end

    if last > key, do: {k, lasts}, else: sorting_target(lasts, k + 1, key, placed, ctx)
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
        Chunk.appended(
          chunk,
          group,
          group_packed(slot_of(chunk), group, rows, ctx),
          contexts(chunk, ctx)
        )

      n ->
        tail = for row <- Chunk.rows(chunk, at, n), do: {key(row, ctx), row}

        case Chunk.written_from(chunk, at, merged(tail, keyed, []), nil) do
          {:ok, chunk} -> {:ok, chunk, nil}
          :repack -> :repack
        end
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

  # Every run's positions read from its packed window column, where every run's is a time
  # column of one kind (macaw_data#380): a burst of several runs as well as one.
  defp packed_instants(_rows, %{pieces: [_ | _] = pieces, time: time}) do
    pieces
    |> Enum.reduce_while({nil, []}, fn {_first, n, columns}, {kind, acc} ->
      with column when is_tuple(column) <- Map.get(columns, time),
           k when k != nil and (kind == nil or k == kind) <- time_kind(elem(column, 0)),
           positions when is_list(positions) <- Column.instants(column, n) do
        {:cont, {k, [positions | acc]}}
      else
        _general -> {:halt, :general}
      end
    end)
    |> case do
      {kind, acc} when kind != nil -> {kind, acc |> Enum.reverse() |> Enum.concat()}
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
          {filled, _contexts} = fill(chunk, into, inserted, ctx)
          {[%{filled | id: Chunk.digest(filled)} | lay(after_, [], ctx)], state.next, state}

        {origin, last} ->
          start =
            case last do
              [chunk] -> elem(Chunk.id(chunk), 2)
              [] -> state.next
            end

          room = if last == [], do: 0, else: max(start + Table.chunk_rows() - state.next, 0)
          {into, after_} = Enum.split(rows, room)
          # Rows that are every row inserted, in the order they came, are cut from the
          # burst's packed pieces (macaw_data#380): the filling run and each new chunk's.
          whole? = rows === inserted
          cut = fn first, count -> whole? and pieces_columns(ctx, first, count) end
          ctx_into = if cols = cut.(0, length(into)), do: Map.put(ctx, :filling, cols), else: ctx
          filled = for chunk <- last, do: fill(chunk, into, inserted, ctx_into)
          head = Enum.map(filled, &elem(&1, 0))
          state = Enum.reduce(filled, state, fn {chunk, c}, state -> hashed(state, chunk, c) end)
          opts = [origin: Map.put(origin, :offset, state.next + length(into))]
          new = laid_cut(after_, length(into), opts, cut, ctx)
          state = state |> appended(head, into, ctx) |> appended(new, after_, ctx)
          {head ++ new, state.next + length(rows), state}
      end

    state = Enum.reduce(last, state, &wrote(&2, &1))
    laid_new(%{state | chunks: kept ++ laid, next: next}, laid)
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

  # The last chunk with `rows` after its held rows: joined, or written again whole. Late
  # rows it holds as side rows are merged into its base first (`Chunk.compact/1`).
  defp fill(chunk, rows, inserted, ctx) do
    chunk = Chunk.compact(chunk)

    packed = Map.get(ctx, :filling) || packed(rows, inserted, ctx)

    case Chunk.appended(chunk, rows, packed, contexts(chunk, ctx)) do
      {:ok, chunk, contexts} ->
        {chunk, contexts}

      :repack ->
        held = for {row, _} <- Chunk.read(chunk), do: row
        {:ok, chunk} = Chunk.of_rows(ctx.header, held ++ rows, Chunk.id(chunk))
        {chunk, nil}
    end
  end

  # The rows from `first` of the burst laid in new chunks of a source's table by row count,
  # each chunk's columns cut from the burst's pieces where `cut` gives them, its id the
  # one `Table.new/2` gives it at the origin's offset; else laid as `lay/3` lays them.
  defp laid_cut([], _first, _opts, _cut, _ctx), do: []

  defp laid_cut(rows, first, [origin: origin] = opts, cut, ctx) do
    n = length(rows)

    with {:ok, counts} <- Origin.layout(origin, origin.offset, [], n, Table.chunk_rows()),
         {:ok, chunks} <- laid_counts(counts, first, cut, ctx) do
      chunks
    else
      _lay -> lay(rows, opts, ctx)
    end
  end

  defp laid_counts(counts, first, cut, ctx) do
    {chunks, _at} =
      Enum.map_reduce(counts, first, fn {count, id}, at ->
        case cut.(at, count) do
          columns when is_map(columns) ->
            {Chunk.build(ctx.header, columns, count, id), at + count}

          _none ->
            {nil, at + count}
        end
      end)

    if nil in chunks, do: :lay, else: {:ok, chunks}
  end

  # The burst's `count` rows from `first` cut from its packed pieces, or `nil`.
  defp pieces_columns(%{pieces: [_ | _] = pieces, header: header}, first, count) when count > 0 do
    case from_pieces(pieces, first, count, header) do
      {:ok, columns} -> columns
      :repack -> nil
    end
  end

  defp pieces_columns(_ctx, _first, _count), do: nil

  defp lay([], _opts, _ctx), do: []

  defp lay(rows, opts, ctx) do
    columns = for {name, type} <- ctx.header, do: {name, type, Enum.map(rows, &Map.get(&1, name))}
    {:ok, table} = Table.new(columns, opts)
    for {chunk, _first, _count} <- Table.chunks(table), do: chunk
  end

  # -- chunks ---------------------------------------------------------------------------------

  # An open chunk written again with `rows`: the same id, new contents, a new digest; no
  # chunk when no row is left.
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

  # A slot as a key that two slots share exactly when they are `==`, as walking the chunks
  # compared them: a float equal to an integer is that integer (`Identity.key/1`).
  defp slot_key(slot), do: Identity.key(slot)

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
