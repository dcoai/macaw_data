defmodule Macaw.Data.Table.Reshape do
  @moduledoc false
  # A table's rows cut, joined, changed and rewritten (spec/01 §1.1.1, §1.1.3, §1.1.4):
  # `Macaw.Data.Table.slice/3`, `append/2`, `apply/2`, `warm/1`, `trim/2`, `compact/1` and
  # `detached/1`, keeping whole chunks and copying nothing where they can. The public
  # functions are `Macaw.Data.Table`'s, which delegate here.

  import Kernel, except: [apply: 2]

  alias Macaw.Data.Table
  alias Macaw.Data.Table.{Build, Chunk, Column, Origin, Read, Rows}
  alias Macaw.Data.Table.Apply.Laid
  alias Macaw.Data.Schema

  @rows Table.chunk_rows()

  def slice(%Table{size: nil} = table, start, count),
    do: table |> warm() |> slice(start, count)

  def slice(%Table{size: size} = table, start, count)
      when is_integer(start) and start >= 0 and is_integer(count) and count >= 0 do
    first = min(start, size)
    n = min(count, size - first)

    views =
      cond do
        n == 0 ->
          []

        first + n == size and first <= n ->
          skipped(table.chunks, first)

        first <= size - first - n ->
          cut(table.chunks, first, n)

        true ->
          table.chunks
          |> List.to_tuple()
          |> then(&back(&1, tuple_size(&1) - 1, size, first, first + n, []))
      end

    %Table{table | chunks: views, size: n}
  end

  # A slice cut from the nearer end of the table (macaw_data#407), so a slice near its end
  # walks only the views after its start: to the end, the views after the first `skip`
  # rows, those wholly after it shared as they are; else read back from the last view, the
  # views of rows [from, to), `top` the end of view `k`. Either is the views `cut/3` gives:
  # a table holds no empty view (every one laid or cut drops them).
  defp skipped([{_chunk, _first, n} | rest], skip) when skip >= n, do: skipped(rest, skip - n)
  defp skipped([{chunk, first, n} | rest], skip), do: [{chunk, first + skip, n - skip} | rest]

  defp back(views, k, top, from, to, acc) do
    {chunk, first, n} = elem(views, k)
    lo = top - n

    cond do
      lo >= to ->
        back(views, k - 1, lo, from, to, acc)

      true ->
        start = max(lo, from)
        acc = [{chunk, first + start - lo, min(top, to) - start} | acc]
        if lo <= from, do: acc, else: back(views, k - 1, lo, from, to, acc)
    end
  end

  # The views of `take` rows after the first `skip`.
  defp cut(_views, _skip, 0), do: []
  defp cut([{_chunk, _first, n} | rest], skip, take) when skip >= n, do: cut(rest, skip - n, take)

  defp cut([{chunk, first, n} | rest], skip, take) do
    k = min(n - skip, take)
    [{chunk, first + skip, k} | cut(rest, 0, take - k)]
  end

  def append(%Table{} = table, %Table{} = other) do
    {table, other} = {ready(table), ready(other)}

    cond do
      header(table) != header(other) ->
        {:error, {:columns, header(table), header(other)}}

      table.origin != other.origin ->
        {:error, {:origin, table.origin, other.origin}}

      table.origin == nil ->
        {:ok,
         %Table{
           table
           | chunks: table.chunks ++ other.chunks,
             size: table.size + other.size,
             sorted: joined_sorted(table, other)
         }}

      true ->
        aligned(table, other)
    end
  end

  # `other`'s rows laid on the source's slots after the table's: inserted as an increment
  # is, into the open chunk of each row's slot or a new one (spec/01 §1.1.4).
  defp aligned(%Table{} = table, other) do
    with :ok <- in_order(table, other) do
      inserted = %{
        insert: Rows.table_rows(other),
        retract: [],
        replace: [],
        schema: nil,
        settled: nil,
        thinned: false
      }

      {table, [], 0} = apply(table, inserted)
      {:ok, table}
    end
  end

  defp in_order(%Table{origin: %{window: window}} = table, other)
       when window != nil and table.size > 0 and other.size > 0 do
    [last] = Read.column(slice(table, table.size - 1, 1), window)
    [next] = Read.column(slice(other, 0, 1), window)
    if Origin.ordered?(last, next), do: :ok, else: {:error, {:unsorted, 0}}
  end

  defp in_order(_table, _other), do: :ok

  # The column two tables of no origin, one after the other, are still sorted by
  # (macaw_data#261): an empty side keeps the other's; else the table's, when `other`'s
  # first row is at or after its last and `other` is itself in that order, by its mark or
  # by its own rows. Only `other`'s rows and the table's last are read.
  defp joined_sorted(%Table{size: 0}, other), do: other.sorted
  defp joined_sorted(table, %Table{size: 0}), do: table.sorted
  defp joined_sorted(%Table{sorted: nil}, _other), do: nil

  defp joined_sorted(%Table{sorted: name} = table, other) do
    rest = if other.sorted == name, do: slice(other, 0, 1), else: other
    if in_order?(slice(table, table.size - 1, 1), rest, name), do: name
  end

  # Whether the rows of `tail`, after `head`'s, are in column `name`'s order, `nil` last,
  # read from the column as packed (a time's instants, a number itself). A value the order
  # can't place, or a column the tables lack, is no order.
  defp in_order?(head, tail, name) do
    if Map.has_key?(head.types, name) do
      positions = positions(head, name) ++ positions(tail, name)
      :invalid not in positions and Origin.unsorted(positions) == nil
    else
      false
    end
  end

  defp positions(%Table{chunks: views}, name),
    do:
      Enum.flat_map(views, fn {chunk, first, count} ->
        chunk |> Chunk.storage(name, first, count) |> Column.positions(count)
      end)

  def apply(%Table{} = table, change) when is_map(change) do
    {table, faults, unheld, nil, _changes} = applied(table, Map.delete(change, :index), nil)
    {table, faults, unheld}
  end

  def apply_changed(%Table{} = table, change) when is_map(change) do
    {table, faults, unheld, nil, changes} = applied(table, Map.delete(change, :index), nil)
    {table, faults, unheld, Map.take(changes, [:changed, :dropped])}
  end

  def apply_tracked(%Table{} = table, change, index) when is_map(change),
    do: applied(table, change, index)

  def apply_indexed(%Table{} = table, change, index) when is_map(change) do
    {table, faults, unheld, index, _changes} = applied(table, change, index)
    {table, faults, unheld, index}
  end

  # The change applied, with the holder's index kept in step, and the chunks it wrote:
  # `{table, faults, unheld, index, %{changed: [{id, version}], dropped: [id]}}`
  # (macaw_data#378). A view made whole is a chunk written.
  def applied(%Table{} = table, change, index) when is_map(change) do
    change =
      Map.merge(
        %{insert: [], retract: [], replace: [], schema: nil, settled: nil, thinned: false},
        change
      )

    {chunks, written} = laid(table)

    {views, size, next, faults, unheld, index, changes} =
      Macaw.Data.Table.Apply.run(
        %{
          header: header(table),
          origin: table.origin,
          chunks: chunks,
          next: table.next,
          written: written
        },
        Map.put(change, :index, index)
      )

    applied = %Table{table | chunks: views, size: size, next: next}

    {%Table{applied | sorted: applied_sorted(table, applied, change, faults)}, faults, unheld,
     index, changes}
  end

  # The column a table is still sorted by once a change is applied (macaw_data#261). A
  # source's table merges every row in its window field's order, and so does a table of no
  # origin under a schema whose window field is that column; retractions keep any order.
  # Otherwise the rows inserted (a replacement's among them) are laid after the held ones
  # in the order given: the mark is kept when they are in order from the last held row,
  # only they and that row read. Under another window field they are placed by it, so the
  # mark goes; nothing is inserted when the rows don't pack.
  defp applied_sorted(%Table{sorted: nil}, _applied, _change, _faults), do: nil

  defp applied_sorted(%Table{origin: origin} = table, _, _, _) when origin != nil,
    do: table.sorted

  defp applied_sorted(%Table{sorted: name}, applied, change, faults) do
    inserted = length(change.insert) + Enum.sum(Enum.map(change.replace, &length(&1.rows)))
    time = change.schema && Schema.window_field(change.schema)

    cond do
      inserted == 0 or match?([{:table, _} | _], faults) -> name
      time == name -> name
      time != nil or applied.size == nil -> nil
      true -> tail_sorted(applied, inserted, name)
    end
  end

  defp tail_sorted(%Table{size: size} = applied, inserted, name) do
    from = max(size - inserted - 1, 0)
    if in_order?(slice(applied, from, 1), slice(applied, from + 1, size), name), do: name
  end

  # The table's chunks, each whole: a view that reads part of its chunk written as a chunk
  # of its own, of the same id (a table of no origin's named by its digest). Its columns
  # are cut where they lie (`Chunk.cut/4`, macaw_data#381), so a trim's edge costs a drain
  # a cut and a hash, never a repack of its rows; a chunk that can't be cut so (a delta, a
  # cold base, a form a cut repacks) is written from its rows.
  defp whole(table), do: table |> whole_written() |> elem(0)

  # The table's chunks laid by place for a change (`Laid`, macaw_data#407), and those made
  # whole. A source's table whose views are each a whole chunk with rows, as every change
  # leaves them, is laid as it is, each view at its place: reading that costs a match a
  # view, and nothing else of it is walked unless the change writes it. Any other table
  # has its views made whole (`whole_written/1`), and the change visits every chunk when
  # it finishes, as it did before: a table of no origin names its chunks by their digests,
  # which two chunks may share, so no chunk is told from the others by its place alone.
  defp laid(%Table{origin: origin, chunks: views, size: size} = table)
       when origin != nil and is_integer(size) do
    if whole?(views),
      do: {Laid.new(List.to_tuple(views), size), %{}},
      else: all_laid(table)
  end

  defp laid(table), do: all_laid(table)

  defp all_laid(table) do
    {chunks, written} = whole_written(table)
    {Laid.of_chunks(chunks), written}
  end

  # Each view a whole chunk with rows.
  defp whole?([]), do: true
  defp whole?([{%Chunk{size: n}, 0, n} | views]) when is_integer(n) and n > 0, do: whole?(views)
  defp whole?(_views), do: false

  # The chunks each whole, and those made whole (macaw_data#378), each id written with its
  # version before: a view's chunk's, and, for a table of no origin, whose chunk is named
  # by its digest, the new chunk's id as one laid new.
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
        {:ok, chunk} = Chunk.of_rows(header(table), rows, id)
        chunk
    end
  end

  defp with_chunks(%Table{} = table, chunks, next) do
    views = for chunk <- chunks, Chunk.size(chunk) != 0, do: {chunk, 0, Chunk.size(chunk)}
    counts = Enum.map(views, &elem(&1, 2))
    size = if nil in counts, do: nil, else: Enum.sum(counts)
    %Table{table | chunks: views, size: size, next: next}
  end

  def warm(%Table{} = table),
    do: with_chunks(table, Enum.map(whole(table), &Chunk.warm/1), table.next)

  # A table whose size is pending, warmed; any other as it is.
  def ready(%Table{size: nil} = table), do: warm(table)
  def ready(table), do: table

  def trim(%Table{size: size} = table, n) when is_integer(n) and n >= 0,
    do: slice(table, n, size)

  def compact(%Table{size: nil} = table), do: table |> warm() |> compact()

  def compact(%Table{origin: origin} = table) when origin != nil do
    if canonical?(table.chunks, origin),
      do: table,
      else: with_chunks(table, Enum.map(whole(table), &Chunk.compact/1), table.next)
  end

  # Rebuilt from its own values, the same rows in the same order: `new/2` marks only an
  # origin's window field, so the column the table is known to be sorted by is carried
  # over (macaw_data#260).
  def compact(%Table{origin: origin} = table) do
    if canonical?(table.chunks, origin) do
      table
    else
      {:ok, compacted} =
        Build.new(
          for({name, type} <- header(table), do: {name, type, Read.column(table, name)}),
          []
        )

      %Table{compacted | sorted: table.sorted}
    end
  end

  # Whole, hashed chunks: on the origin's slots, which a source's table always has, or,
  # built from rows, named by their digests, every one but the last of `@rows` rows.
  defp canonical?(views, nil), do: canonical?(views)

  defp canonical?(views, _origin),
    do:
      Enum.all?(views, fn {chunk, first, n} ->
        first == 0 and n == Chunk.size(chunk) and not Chunk.delta?(chunk) and
          is_binary(Chunk.digest(chunk))
      end)

  defp canonical?([]), do: true
  defp canonical?([{chunk, 0, n}]), do: Chunk.size(chunk) == n and named?(chunk)

  defp canonical?([{chunk, 0, @rows} | rest]),
    do: Chunk.size(chunk) == @rows and named?(chunk) and canonical?(rest)

  defp canonical?(_views), do: false

  defp named?(chunk),
    do:
      not Chunk.delta?(chunk) and is_binary(Chunk.digest(chunk)) and
        Chunk.id(chunk) == Chunk.digest(chunk)

  def detached(%Table{} = table) do
    table = warm(table)
    header = header(table)

    chunks =
      for {chunk, first, count} <- table.chunks,
          do: {Chunk.detached(chunk, header, first, count), 0, count}

    %Table{
      names: table.names,
      types: table.types,
      chunks: chunks,
      size: table.size,
      sorted: table.sorted
    }
  end

  @doc false
  # The table's `{name, type}` header, in column order.
  @spec header(Table.t()) :: [{Table.name(), Table.type()}]
  def header(%Table{names: names, types: types}), do: Enum.map(names, &{&1, types[&1]})
end
