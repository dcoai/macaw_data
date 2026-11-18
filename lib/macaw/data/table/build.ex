defmodule Macaw.Data.Table.Build do
  @moduledoc false
  # Building a table (spec/01 §1.1, §1.1.1, §1.1.3): `Macaw.Data.Table.new/2`'s columns
  # checked and packed into canonical chunks, or laid on an origin's slots;
  # `Macaw.Data.Table.from_chunks/3` over chunks already built; and
  # `Macaw.Data.Table.from/2` over any source `Macaw.Data.Table.rows/1` reads. The public
  # functions are `Macaw.Data.Table`'s, which delegate here.

  import Macaw.Data.Lists, only: [is_proper_list: 1]

  alias Macaw.Data.Table
  alias Macaw.Data.Table.{Chunk, Column, Edge, Origin, Rows}

  @types Table.types()
  @rows Table.chunk_rows()

  def new(columns, opts) when is_proper_list(columns) and is_proper_list(opts) do
    # The first column's length; an element before it that is no column is its own fault.
    size =
      Enum.find_value(columns, 0, fn
        {_name, _type, values} when is_proper_list(values) -> length(values)
        _other -> nil
      end)

    {checked, faults} =
      columns
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn
        {{name, type, values}, i}, {checked, faults} ->
          column(columns, i, name, type, values, size, checked, faults)

        {_other, i}, {checked, faults} ->
          {checked, [{[i], {:type, :column_spec}} | faults]}
      end)

    checked = Enum.reverse(checked)

    {origin, offset, layout} =
      case Origin.check(Keyword.get(opts, :origin), checked) do
        {:ok, origin, offset} ->
          {origin, offset, Origin.layout(origin, offset, checked, size, @rows)}

        {:error, origin_faults} ->
          {nil, 0, {:error, origin_faults}}
      end

    {counts, faults} =
      case layout do
        {:ok, counts} -> {counts, faults}
        :invalid -> {nil, faults}
        {:error, layout_faults} -> {nil, layout_faults ++ faults}
      end

    {packed, faults} = pack(checked, counts, faults)
    faults = faults ++ order_faults(origin, packed, counts, faults)

    case faults do
      [] -> {:ok, chunked(packed, counts, size, origin, offset)}
      _ -> {:error, Enum.sort_by(Enum.reverse(faults), &elem(&1, 0))}
    end
  end

  def new(columns, opts) when is_proper_list(columns) and is_list(opts),
    do: {:error, [{[:opts], {:type, :keyword}}]}

  def new(columns, opts) when is_list(columns) and is_list(opts),
    do: {:error, [{[], {:type, :columns}}]}

  # By row count under a window field, the rows in its order, `nil` last, as in event
  # time (macaw_data#239): read from the window column as packed, a time's instants and a
  # number itself, so no value is read again. Event time checks it in its layout.
  defp order_faults(%{window: window, span: nil}, packed, counts, [])
       when window != nil and counts != nil do
    {_name, _type, pieces} = List.keyfind(packed, window, 0)

    positions =
      pieces
      |> Enum.zip(counts)
      |> Enum.flat_map(fn {piece, {n, _id}} -> Column.positions(piece, n) end)

    case Origin.unsorted(positions) do
      nil -> []
      i -> [{[:origin, :window], {:unsorted, i}}]
    end
  end

  defp order_faults(_origin, _packed, _counts, _faults), do: []

  # One `{name, type, values}` column checked against those before it.
  defp column(columns, i, name, type, values, size, checked, faults) do
    cond do
      Enum.any?(Enum.take(columns, i), &match?({^name, _type, _values}, &1)) ->
        {checked, [{[name], :duplicate} | faults]}

      type not in @types ->
        {checked, [{[name], {:enum, @types}} | faults]}

      not Macaw.Data.Lists.proper?(values) or length(values) != size ->
        {checked, [{[name], {:length, size}} | faults]}

      true ->
        {[{name, type, values} | checked], faults}
    end
  end

  # Each column packed a chunk at a time, by the layout's counts; a fault's index is the
  # row's in the whole column. Without a layout (its faults are reported), the columns are
  # still packed a canonical chunk at a time, so every value's fault is found.
  defp pack(columns, nil, faults) do
    Enum.reduce(columns, {[], faults}, fn {name, type, values}, {packed, faults} ->
      {_pieces, piece_faults} = pieces(type, values, name, counts_of(length(values)))
      {packed, piece_faults ++ faults}
    end)
  end

  defp pack(columns, counts, faults) do
    {packed, faults} =
      Enum.reduce(columns, {[], faults}, fn {name, type, values}, {packed, faults} ->
        {pieces, piece_faults} = pieces(type, values, name, Enum.map(counts, &elem(&1, 0)))
        {[{name, type, pieces} | packed], piece_faults ++ faults}
      end)

    {Enum.reverse(packed), faults}
  end

  defp counts_of(size),
    do: Enum.map(Enum.chunk_every(List.duplicate(nil, size), @rows), &length/1)

  defp pieces(type, values, name, counts) do
    {pieces, faults, _rest, _at} =
      Enum.reduce(counts, {[], [], values, 0}, fn count, {pieces, faults, rest, at} ->
        {piece, rest} = Enum.split(rest, count)

        case Column.piece(type, piece, name, at) do
          {:ok, col} -> {[col | pieces], faults, rest, at + count}
          {:error, piece_faults} -> {pieces, piece_faults ++ faults, rest, at + count}
        end
      end)

    {Enum.reverse(pieces), faults}
  end

  # Packed columns, each a list of pieces, as one table of chunks: the k-th piece of every
  # column is chunk k, of the layout's k-th count and id.
  defp chunked(columns, counts, size, origin, offset) do
    header = for {name, type, _pieces} <- columns, do: {name, type}

    chunks =
      case columns do
        [] ->
          []

        _ ->
          columns
          |> Enum.map(fn {name, _type, pieces} -> Enum.map(pieces, &{name, &1}) end)
          |> Enum.zip_with(& &1)
          |> Enum.zip(counts)
          |> Enum.map(fn {piece, {rows, id}} ->
            {Chunk.build(header, Map.new(piece), rows, id), 0, rows}
          end)
      end

    %Table{
      names: Enum.map(header, &elem(&1, 0)),
      types: Map.new(header),
      chunks: chunks,
      size: size,
      origin: origin,
      next: if(origin, do: offset + size, else: 0),
      sorted: Origin.ordered_by(origin)
    }
  end

  def from_chunks(header, chunks, opts \\ []) when is_list(header) and is_list(chunks) do
    names = Enum.map(header, &elem(&1, 0))
    views = Enum.map(chunks, &as_view/1)

    case Enum.find(views, fn {chunk, _, _} ->
           Enum.sort(chunk_names(chunk)) != Enum.sort(names)
         end) do
      nil ->
        views = for {_chunk, _first, count} = view <- views, count > 0, do: view

        {:ok,
         %Table{
           names: names,
           types: Map.new(header),
           chunks: views,
           size: Enum.sum(Enum.map(views, &elem(&1, 2))),
           sorted: Keyword.get(opts, :sorted)
         }}

      {chunk, _first, _count} ->
        {:error, {:columns, header, chunk_names(chunk)}}
    end
  end

  defp as_view({_chunk, first, count} = view) when is_integer(first) and is_integer(count),
    do: view

  defp as_view(chunk), do: {chunk, 0, Chunk.size(chunk)}

  defp chunk_names(chunk), do: Enum.map(Chunk.header(chunk), &elem(&1, 0))

  def from(source, opts \\ [])
  def from(%Table{} = table, _opts), do: {:ok, table}

  # A delivery's rows are packed by its names and types, as `Delivery.table/2` packs them;
  # a map pattern and a remote call, so this module needs no delivery at compile time.
  def from(%{__struct__: Macaw.Data.Delivery} = delivery, opts) do
    with {:ok, opts} <- Macaw.Data.Options.known(opts, types: %{}),
         do: Macaw.Data.Delivery.table(delivery, opts)
  end

  def from(source, opts) do
    with {:ok, opts} <- Macaw.Data.Options.known(opts, types: %{}),
         :ok <- Table.types_map(opts[:types]),
         {:ok, rows} <- Rows.rows(source),
         :ok <- named(rows),
         do: from_rows(rows, opts)
  end

  # Columns are named by row maps' keys, so rows with no names (tuple rows, a tensor's
  # tuples or values) are a fault at the rows' path, never a table without their rows
  # (macaw_data#357). `source/1` answers rows all maps or all tuples, so the first tells.
  defp named([]), do: :ok
  defp named([row | _rows]) when is_map(row), do: :ok
  defp named(_rows), do: {:error, [{[], :unnamed}]}

  defp from_rows(rows, opts) do
    given = Keyword.get(opts, :types, %{})

    case Edge.column_names(rows) do
      [] ->
        {:ok, no_columns(length(rows))}

      names ->
        names
        |> Enum.map(fn name ->
          values = Enum.map(rows, &Map.get(&1, name))
          type = Map.get(given, name) || Edge.infer_column(values) || :term
          {name, type, if(type == :time, do: Enum.map(values, &Edge.to_datetime/1), else: values)}
        end)
        |> new([])
    end
  end

  # Rows of no column, each a map with no key: a table of as many rows and no column, in
  # canonical chunks of no column (`Table.rows/1` reads each back as `%{}`), never an
  # empty table (macaw_data#357).
  defp no_columns(size) do
    chunks = for count <- counts_of(size), do: {Chunk.build([], %{}, count), 0, count}
    %Table{names: [], types: %{}, chunks: chunks, size: size}
  end
end
