defmodule Macaw.Data.Table do
  @moduledoc """
  Columnar typed data: the currency of deliveries, derived sources and components
  (spec/01 §1.1).

  A table is named columns of declared types, every column the same length:

  | Type | Holds | Stored as (Arrow's form) |
  |---|---|---|
  | `:number` | integers and floats | int64 when every value is an integer that fits; float64 when every one is a float; both, float64 and a bitmap of the integers (`macaw.integral`); both with an integer beyond ±2^53, a dense union of int64 and float64; an integer beyond int64, a list |
  | `:time` | `DateTime`s, `NaiveDateTime`s or `Date`s, one kind a column | all UTC, `timestamp[us, UTC]`; other zones, UTC microseconds and a dictionary of whole zones (`macaw.zoned`); naive, `timestamp[us]`; dates, `date32`; the precision kept; kinds mixed, a list |
  | `:text` | any value | strings, utf8: int32 offsets and one data buffer (Arrow binary when one is not valid UTF-8); anything else, a list |
  | `:category` | any value, an atom held as its string | strings and atoms, one dictionary of strings, any booleans beside it in side bitmaps; booleans alone, a bitmap; mixed types, a list |
  | `:color` | color terms (`Macaw.Data.Schema.color?/1`) | an int32 code a value into the distinct terms |
  | `:point` | `{x, y}` pairs of numbers | two number columns, the x and the y, each in its number form; a coordinate beyond int64, a list |
  | `:term` | any value | a list |

  **Packing never changes a value:** every column reads back values `==` to those given,
  but that a category's atom reads back as its string, in every form. **A missing value is `nil`,** in
  every type. A packed column keeps a validity bitmap beside its buffers, least-significant
  bit first as Arrow numbers bits, so a gap stays a gap: absence is never zero (spec/01 §3).

  **A table is an ordered list of chunks** (spec/01 §1.1.1): each a run of rows of every
  column, each column packed by itself, so a form and a dictionary are a chunk's. `new/1`
  and `from/2` build canonical chunks of `chunk_rows/0` rows; `append/2`, `trim/2` and
  `slice/3` keep whole chunks and where the table's rows start and end in them, copying
  nothing; `compact/1` rewrites any table into canonical chunks.

  **A table's identity is its contents** (spec/01 §1.1.2): `equal?/2` and `digest/1` read
  the values, never the layout, so the same rows chunked two ways are one value. `t()` is
  opaque, and `==` on the struct is not a table's equality. The kernel's digest
  (`Macaw.Layers.Document.digest/1`) of a term holding a table follows `equal?/2` too:
  a table's canonical term (`Macaw.Layers.Digest`) is its contents'.

  **A column is read where it lies** (spec/01 §1.1.6): `packed/2` and `window/4` hand over
  its chunks' own buffers, whose layout the encoding table there fixes within 0.x, and
  `fold_column/4`, `extent/2` and `count_valid/2` read them by matching, building no list.
  `column/2` decodes every value into a list.

  **The packed columns live off the process heap.** A binary over 64 bytes is
  reference-counted, so a garbage collection never copies it: a table costs its process a
  constant number of words a chunk, never a row.

  **Row lists are accepted at the edge.** `from/2` reads every shape data arrives in (a
  list of row maps, a map or keyword list of columns, an `Nx.Tensor`, anything implementing
  `Table.Reader`) into a table, and `rows/1` is the row view for code that wants rows. The
  row helpers (`get/2`, `key/2`, `accessor/1`, `temporal?/1`, `time_columns/1`,
  `column_types/1`) read any source, as visualize's `Visualize.Data.Table` does; this
  module's row readers are its port.

  The `table` package and Nx are optional: without them lists and column maps still work,
  and a struct source or a tensor raises `UndefinedFunctionError` where it is read.
  """

  import Macaw.Data.Lists, only: [is_proper_list: 1]

  alias Macaw.Data.Table.Edge
  alias Macaw.Data.Table.Chunk
  alias Macaw.Data.Table.Column
  alias Macaw.Data.Table.Digest
  alias Macaw.Data.Table.Origin
  alias Macaw.Data.Table.Subset
  alias Macaw.Data.Schema

  import Kernel, except: [apply: 2]

  @enforce_keys [:names, :types, :chunks, :size]
  defstruct [:names, :types, :chunks, :size, origin: nil, next: 0, sorted: nil]

  @types [:number, :time, :category, :text, :color, :point, :term]

  # A canonical chunk's rows (spec/01 §1.1.1): fixed, never a setting.
  @rows 8192

  @typedoc "A column name, as the source spells it."
  @type name :: atom() | String.t()

  @typedoc "A column's declared type."
  @type type :: :number | :time | :category | :text | :color | :point | :term

  @typedoc "A row: a map keyed by column name, or a tuple in column order."
  @type row :: map() | tuple()

  @typedoc """
  Anything `from/2` and `rows/1` accept: a list of rows, a keyword list or map of
  equal-length columns, an `Nx.Tensor` of rank 1 or 2, or a struct implementing
  `Table.Reader`.
  """
  @type source :: [row()] | %{name() => [term()]} | [{name(), [term()]}] | struct()

  @typedoc """
  A chunk the table reads, with the run of its rows it reads: the first, and how many.
  """
  @type view :: {Chunk.t(), non_neg_integer(), pos_integer()}

  @typedoc """
  A column's encoding in one chunk (spec/01 §1.1.6): a tuple tagged by its form, its
  buffers the chunk's own binaries, laid out as the encoding table there says, stable
  within 0.x.
  """
  @type encoding :: tuple()

  @typedoc """
  A run of a column in one chunk, as `packed/2` and `window/4` answer it: `{encoding,
  offset, count}`, the run the slots `offset` to `offset + count - 1` of every one of the
  encoding's buffers, as Arrow reads an array's offset and length.
  """
  @type piece :: {encoding(), non_neg_integer(), pos_integer()}

  @typedoc "A table: equal to another by its contents (`equal?/2`), never by `==`."
  @opaque t :: %__MODULE__{
            names: [name()],
            types: %{name() => type()},
            chunks: [view()],
            size: non_neg_integer(),
            origin: origin() | nil,
            next: non_neg_integer(),
            sorted: name() | nil
          }

  @typedoc """
  A source's table's origin (spec/01 §1.1.3): the source, the resolution its relation is
  held at, its window field and its chunk span (each `nil` for row-count alignment). Given
  to `new/2`, it may also say where the rows start among the source's (`offset:`, 0).
  """
  @type origin :: %{
          source: term(),
          resolution: term(),
          window: name() | nil,
          span: Duration.t() | number() | nil
        }

  @doc "The column types, in the order spec/01 §1.1 lists them."
  @spec types() :: [type(), ...]
  def types, do: @types

  @doc """
  The rows of a canonical chunk, 8,192: `new/1`, `from/2` and `compact/1` build chunks of
  this many rows from the first, the last shorter (spec/01 §1.1.1). Not a setting.
  """
  @spec chunk_rows() :: pos_integer()
  def chunk_rows, do: @rows

  # -- building ---------------------------------------------------------------------------

  @doc """
  A table of `columns`, each `{name, type, values}`, in order.

  `{:ok, table}`, or every fault: `{[name], {:enum, types}}` for an unknown type,
  `{[name, i], {:type, type}}` for a value its type does not hold, `{[name, i], :not_data}`
  for a value that is not data (a function, a PID, a reference, a port, an improper list:
  it has no digest), `{[name], {:length, n}}` for a column whose length is not the first
  column's `n`, `{[name], :duplicate}` for a name given twice, `{[], {:type, :columns}}`
  for an improper list of columns and `{[:opts], {:type, :keyword}}` for improper options.
  A number column holds
  numbers; a time column `DateTime`s, `NaiveDateTime`s or `Date`s; a color column color
  terms (`Macaw.Data.Schema.color?/1`); a point column `{longitude, latitude}` pairs of
  numbers; the others any value. `nil` is missing in every type.

  Its chunks are canonical (spec/01 §1.1.1), their ids their content digests. With
  `origin:` it is a source's table (spec/01 §1.1.3), its chunks laid on the origin's slots
  and named `{source, resolution, slot}`; an origin's own faults are `{[:origin, key],
  reason}` (a source or resolution that is not data `{[:origin, key], :not_data}`), and rows out of the window field's order `{[:origin, :window], {:unsorted, i}}`.
  """
  @spec new([{name(), type(), [term()]}], keyword()) ::
          {:ok, t()} | {:error, [{list(), term()}, ...]}
  def new(columns, opts \\ [])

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

    %__MODULE__{
      names: Enum.map(header, &elem(&1, 0)),
      types: Map.new(header),
      chunks: chunks,
      size: size,
      origin: origin,
      next: if(origin, do: offset + size, else: 0),
      sorted: Origin.ordered_by(origin)
    }
  end

  @doc "As `new/2`, raising `Macaw.Data.Error` naming every fault."
  @spec new!([{name(), type(), [term()]}], keyword()) :: t()
  def new!(columns, opts \\ []) do
    case new(columns, opts) do
      {:ok, table} -> table
      {:error, faults} -> raise Macaw.Data.Error, reason: faults, what: "not a table"
    end
  end

  @doc """
  A table of chunks already built (spec/01 §1.1.3): a step's outputs (`Chunk.derive/3`,
  `Chunk.gather/5`, `Chunk.combine/3`), in order, under `header`, a list of
  `{name, type}`. Each is a chunk, read whole, or a view `{chunk, first, count}` reading a
  run of it, as `chunks/1` lists them, so a per-row step's output keeps the chunks it
  passes through (spec/04 §1.4). A chunk or a run of no rows is left out. A chunk of other
  columns is `{:error, {:columns, header, names}}`, its column names. Nothing is hashed.

  `sorted:` names a column the rows are known to be in ascending order of, `nil` last
  (`sorted/1`): a per-row step's output keeps its input's.
  """
  @spec from_chunks([{name(), type()}], [Chunk.t() | view()], keyword()) ::
          {:ok, t()} | {:error, {:columns, list(), list()}}
  def from_chunks(header, chunks, opts \\ []) when is_list(header) and is_list(chunks) do
    names = Enum.map(header, &elem(&1, 0))
    views = Enum.map(chunks, &as_view/1)

    case Enum.find(views, fn {chunk, _, _} ->
           Enum.sort(chunk_names(chunk)) != Enum.sort(names)
         end) do
      nil ->
        views = for {_chunk, _first, count} = view <- views, count > 0, do: view

        {:ok,
         %__MODULE__{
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

  @doc """
  The column the table's rows are known to be in ascending order of, `nil` last, or `nil`
  for none (spec/01 §1.1.3): a source's table in event time is in its window field's order,
  and a per-row step's output keeps its input's order. A step binary-searches only this
  column (spec/04 §4.3).
  """
  @spec sorted(t()) :: name() | nil
  def sorted(%__MODULE__{sorted: sorted}), do: sorted

  @doc """
  A table of any source `rows/1` reads.

  Columns are named by every key of every row map, in term order, a row without the key
  missing there. Each column's type is `types:`'s (a map from name to type) when given,
  else the one `column_types/1` infers, else `:term`. A time column's values become
  `DateTime`s here, at the edge: a `Date` at midnight UTC, a `NaiveDateTime` as UTC, an
  ISO 8601 string parsed. A source whose rows are tuples has
  no names; `named/2` gives it some first. `{:ok, table}`, `source/1`'s faults for a source
  of no shape it reads, `{[:types], {:type, :map}}` for `types:` that is no map, an option
  it does not take `{[key], :unknown_key}`, or `new/1`'s faults.
  """
  @spec from(source() | t(), keyword()) :: {:ok, t()} | {:error, [{list(), term()}, ...]}
  def from(source, opts \\ [])
  def from(%__MODULE__{} = table, _opts), do: {:ok, table}

  def from(source, opts) do
    with {:ok, opts} <- Macaw.Data.Options.known(opts, types: %{}),
         :ok <- types_map(opts[:types]),
         {:ok, rows} <- rows(source),
         do: from_rows(rows, opts)
  end

  @doc "As `from/2`, raising `Macaw.Data.Error` naming every fault."
  @spec from!(source() | t(), keyword()) :: t()
  def from!(source, opts \\ []) do
    case from(source, opts) do
      {:ok, table} -> table
      {:error, faults} -> raise Macaw.Data.Error, reason: faults, what: "not a table"
    end
  end

  # `types:` is a map from a name to a type, `new/1` judging each type.
  @doc false
  @spec types_map(term()) :: :ok | {:error, [{[:types], {:type, :map}}, ...]}
  def types_map(types) when is_map(types) and not is_struct(types), do: :ok
  def types_map(_types), do: {:error, [{[:types], {:type, :map}}]}

  @doc """
  Whether `source` is of a shape `from/2` and `rows/1` read (spec/01 §1.1, spec/00 §5):
  `:ok`, or every fault, `{path, reason}`. `rows/1` and `from/2` answer these faults for a
  source this refuses.

  - a list of row maps, of tuple rows, or a keyword list of columns; else
    `{[], {:type, :rows}}`;
  - a map of columns, each a list (or a rank-1 tensor) of the first column's length:
    `{[name], {:length, n}}` for another length, `{[name], {:type, :column}}` for a column
    that is no list;
  - a tensor of rank 1 or 2: `{[], {:rank, rank}}` otherwise;
  - a table, a delivery of such rows, or a `Table.Reader` source; any other term
    `{[], {:type, :source}}`.

      iex> Macaw.Data.Table.source(%{t: [1, 2], v: [3, 4]})
      :ok
      iex> Macaw.Data.Table.source([%{t: 1}, 2])
      {:error, [{[], {:type, :rows}}]}
  """
  @spec source(term()) :: :ok | {:error, [{list(), term()}, ...]}
  def source(source), do: Edge.source(source)

  defp from_rows(rows, opts) do
    given = Keyword.get(opts, :types, %{})

    rows
    |> Edge.column_names()
    |> Enum.map(fn name ->
      values = Enum.map(rows, &Map.get(&1, name))
      type = Map.get(given, name) || Edge.infer_column(values) || :term
      {name, type, if(type == :time, do: Enum.map(values, &Edge.to_datetime/1), else: values)}
    end)
    |> new()
  end

  @doc false
  # A value as the edge reads it into a column of `type` (spec/01 §2.6, as `from/2` and
  # `Delivery.table/2` pack): a time column's ISO strings, dates and naive times as
  # `DateTime`s, a category's atom as its string; any other as it is.
  @spec at_edge(type() | nil, term()) :: term()
  def at_edge(:time, value), do: Edge.to_datetime(value)

  def at_edge(:category, v) when is_atom(v) and not is_boolean(v) and v != nil,
    do: Atom.to_string(v)

  def at_edge(_type, value), do: value

  # -- reading ----------------------------------------------------------------------------

  @doc "The number of rows."
  @spec size(t()) :: non_neg_integer()
  def size(%__MODULE__{size: nil} = table), do: table |> warm() |> size()
  def size(%__MODULE__{size: size}), do: size

  @doc "The column names, in order."
  @spec names(t()) :: [name()]
  def names(%__MODULE__{names: names}), do: names

  @doc "Each column's type, by name."
  @spec column_type(t(), name()) :: type() | nil
  def column_type(%__MODULE__{types: types}, name), do: Map.get(types, name)

  @doc """
  The values of column `name`, in order, `nil` where a value is missing; `nil` for a name
  the table does not have. Every value is `==` to the one given, integer or float, a time
  in its own zone at its own precision, but that a category's atom reads back as the
  string that spells it.
  """
  @spec column(t(), name()) :: [term()] | nil
  def column(%__MODULE__{size: nil} = table, name), do: table |> warm() |> column(name)

  def column(%__MODULE__{types: types, chunks: chunks}, name) when is_map_key(types, name),
    do:
      Enum.flat_map(chunks, fn {chunk, first, count} ->
        Chunk.values(chunk, name, first, count)
      end)

  def column(%__MODULE__{}, _name), do: nil

  # -- packed columns (spec/01 §1.1.6) ----------------------------------------------------

  @doc """
  Column `name` as its chunks hold it, nothing decoded and nothing copied (spec/01 §1.1.6):
  one `t:piece/0` per chunk the table reads, in order, each the chunk's own encoding of the
  column with the run of its slots the table reads. `nil` for a name the table does not
  have, as `column/2` answers. A chunk with a delta or a cold base is read as `column/2`
  reads it, materialized first (spec/01 §1.1.4).

      iex> table = Macaw.Data.Table.new!([{"v", :number, [1.5, nil, 3.0]}])
      iex> [{{:float64, data, validity}, 0, 3}] = Macaw.Data.Table.packed(table, "v")
      iex> {data, validity}
      {<<1.5::float-little-64, 0::64, 3.0::float-little-64>>, <<0b101>>}
      iex> Macaw.Data.Table.packed(table, "nope")
      nil
  """
  @spec packed(t(), name()) :: [piece()] | nil
  def packed(%__MODULE__{size: nil} = table, name), do: table |> warm() |> packed(name)

  def packed(%__MODULE__{types: types, chunks: chunks}, name) when is_map_key(types, name),
    do: for({chunk, first, count} <- chunks, do: {Chunk.packed(chunk, name), first, count})

  def packed(%__MODULE__{}, _name), do: nil

  @doc """
  Column `name`'s rows `first` to `first + count - 1` as `t:piece/0`s (spec/01 §1.1.6), a
  run past the end cut at the end as `slice/3` cuts it: `{:ok, pieces}`, `{:ok, nil}` for
  a name the table does not have. Every buffer is a sub-binary of its chunk's, sharing its
  bytes, never a copy.

  A bitmap can only be cut at a byte, so every buffer of a piece is cut at the slot that
  starts the byte the run's first bit lies in, and the piece's offset, 0 to 7, says where
  the run starts in all of them alike; no bit is shifted. A text column's data, a
  dictionary, a union's children, a zoned column's zones and a color column's terms are
  kept whole, since offsets and codes point into them. A list form's piece is its list
  from the same slot.

  A `first` or `count` that is no non-negative integer is `{[:first], {:type,
  :non_neg_integer}}` or `{[:count], …}`, both at once (spec/00 §5). `window!/4` answers
  the pieces alone or raises.

      iex> table = Macaw.Data.Table.new!([{"v", :number, Enum.to_list(1..20)}])
      iex> {:ok, [{{:int64, data, _validity}, 2, 3}]} = Macaw.Data.Table.window(table, "v", 10, 3)
      iex> for <<v::signed-little-64 <- data>>, do: v
      [9, 10, 11, 12, 13]
      iex> Macaw.Data.Table.window(table, "v", -1, :all)
      {:error, [{[:first], {:type, :non_neg_integer}}, {[:count], {:type, :non_neg_integer}}]}
  """
  @spec window(t(), name(), non_neg_integer(), non_neg_integer()) ::
          {:ok, [piece()] | nil} | {:error, [{list(), term()}, ...]}
  def window(%__MODULE__{} = table, name, first, count) do
    faults =
      for {key, v} <- [first: first, count: count],
          not (is_integer(v) and v >= 0),
          do: {[key], {:type, :non_neg_integer}}

    cond do
      faults != [] -> {:error, faults}
      not is_map_key(table.types, name) -> {:ok, nil}
      true -> {:ok, windowed(slice(table, first, count), name)}
    end
  end

  defp windowed(%__MODULE__{chunks: chunks}, name) do
    for {chunk, first, count} <- chunks do
      offset = rem(first, 8)
      start = first - offset
      {Column.Read.window(Chunk.packed(chunk, name), start, offset + count), offset, count}
    end
  end

  @doc "As `window/4`, the pieces alone, raising `Macaw.Data.Error` with the faults."
  @spec window!(t(), name(), non_neg_integer(), non_neg_integer()) :: [piece()] | nil
  def window!(table, name, first, count) do
    case window(table, name, first, count) do
      {:ok, pieces} -> pieces
      {:error, faults} -> raise Macaw.Data.Error, reason: faults, what: "not a row range"
    end
  end

  @doc """
  `fun.(value, acc)` over column `name`'s values in row order, from `acc`, `nil` where a
  value is missing (spec/01 §1.1.6): each value read from its chunk's buffers by matching
  them, the one `column/2` reads at its row, and no list built. `nil` for a name the table
  does not have, `fun` never called.

      iex> table = Macaw.Data.Table.new!([{"v", :number, [1.5, nil, 3.0]}])
      iex> Macaw.Data.Table.fold_column(table, "v", 0.0, fn v, sum -> sum + (v || 0.0) end)
      4.5
  """
  @spec fold_column(t(), name(), acc, (term(), acc -> acc)) :: acc | nil when acc: term()
  def fold_column(%__MODULE__{} = table, name, acc, fun) when is_function(fun, 2) do
    case packed(table, name) do
      nil ->
        nil

      pieces ->
        Enum.reduce(pieces, acc, fn {column, offset, count}, acc ->
          Column.Read.fold(column, offset, count, acc, fun)
        end)
    end
  end

  @doc """
  The least and the greatest of column `name`'s present values, `{least, greatest}`, each
  the first of its equals in row order (spec/01 §1.1.6): by number for a `:number` column,
  by instant (`Macaw.Data.Source.Order.instant/1`) for a `:time` column, the values as
  `column/2` reads them, and for a `:point` column the corners of the points' box,
  `{{least x, least y}, {greatest x, greatest y}}`. Read from the buffers, decoding only
  the two values answered where the form allows. `nil` for a column with no value present,
  one of another type, or a name the table does not have.

      iex> table = Macaw.Data.Table.new!([{"v", :number, [3, nil, -1, 7]}])
      iex> Macaw.Data.Table.extent(table, "v")
      {-1, 7}
  """
  @spec extent(t(), name()) :: {term(), term()} | nil
  def extent(%__MODULE__{types: types} = table, name) do
    type = Map.get(types, name)

    if type in [:number, :time, :point] do
      table
      |> packed(name)
      |> Enum.reduce(nil, fn {column, offset, count}, held ->
        Column.Read.combine(type, held, Column.Read.extent(type, column, offset, count))
      end)
      |> extent_values(type)
    end
  end

  defp extent_values(nil, _type), do: nil
  defp extent_values(box, :point), do: box
  defp extent_values({{_, least}, {_, greatest}}, _type), do: {least, greatest}

  @doc """
  How many of column `name`'s values are present, not `nil` (spec/01 §1.1.6): its
  validity bits counted a byte at a time, or a form that keeps none read. `nil` for a name
  the table does not have.

      iex> table = Macaw.Data.Table.new!([{"v", :text, ["a", nil, "c"]}])
      iex> Macaw.Data.Table.count_valid(table, "v")
      2
  """
  @spec count_valid(t(), name()) :: non_neg_integer() | nil
  def count_valid(%__MODULE__{} = table, name) do
    case packed(table, name) do
      nil ->
        nil

      pieces ->
        Enum.reduce(pieces, 0, fn {column, offset, count}, n ->
          n + Column.Read.count_valid(column, offset, count)
        end)
    end
  end

  @doc """
  The rows of a table or of any source: `{:ok, rows}`, or `source/1`'s `{:error, faults}`
  for a source of no shape it reads (spec/01 §1.1, spec/00 §5). A table's rows are one map
  per row keyed by every column name, `nil` where missing, and a table always answers
  them. A list of rows is itself, uncopied, its tuple rows unchanged; a column map, a
  tensor or a `Table.Reader` source is read one row at a time.

      iex> Macaw.Data.Table.rows(%{t: [1, 2], v: [3, 4]})
      {:ok, [%{t: 1, v: 3}, %{t: 2, v: 4}]}
      iex> Macaw.Data.Table.rows([%{t: 1}, 2])
      {:error, [{[], {:type, :rows}}]}
  """
  @spec rows(source() | t()) :: {:ok, [row()]} | {:error, [{list(), term()}, ...]}
  def rows(%__MODULE__{} = table), do: {:ok, table_rows(table)}
  def rows(source), do: Edge.rows(source)

  @doc "As `rows/1`, the rows alone, raising `Macaw.Data.Error` with the source's faults."
  @spec rows!(source() | t()) :: [row()]
  def rows!(source) do
    case rows(source) do
      {:ok, rows} ->
        rows

      {:error, faults} ->
        raise Macaw.Data.Error, reason: faults, what: "not a source of rows", root: "source"
    end
  end

  defp table_rows(%__MODULE__{size: nil} = table), do: table |> warm() |> table_rows()

  defp table_rows(%__MODULE__{names: names} = table) do
    case names do
      [] ->
        List.duplicate(%{}, table.size)

      _ ->
        transpose(names, Enum.map(names, &column(table, &1)), [])
    end
  end

  # One row a step: the heads of every column under the names, then the tails.
  defp transpose(_names, [[] | _], acc), do: :lists.reverse(acc)

  defp transpose(names, columns, acc) do
    {heads, tails} = heads_tails(columns, [], [])
    transpose(names, tails, [:maps.from_list(:lists.zip(names, heads)) | acc])
  end

  defp heads_tails([[head | tail] | columns], heads, tails),
    do: heads_tails(columns, [head | heads], [tail | tails])

  defp heads_tails([], heads, tails), do: {:lists.reverse(heads), :lists.reverse(tails)}

  @doc "Row `i` (from 0) as a map, or `nil` past the end."
  @spec row(t(), non_neg_integer()) :: map() | nil
  def row(%__MODULE__{size: nil} = table, i), do: table |> warm() |> row(i)
  def row(%__MODULE__{size: size}, i) when i >= size, do: nil

  def row(%__MODULE__{names: names} = table, i) when is_integer(i) and i >= 0,
    do: Map.new(names, &{&1, hd(column(slice(table, i, 1), &1))})

  @doc """
  The rows at `indexes` (from 0): `{:ok, rows}`, in the order given, repeats kept, each
  row the one `row/2` answers, `nil` for an index past the end (spec/01 §1.1). The rows are
  gathered once, so a row costs the same wherever it lies in its chunk, even in a `:term`
  column, which `row/2` reads from its chunk's start (macaw_data#205).

  An index that is no non-negative integer is `{[k], {:type, :non_neg_integer}}`, `k` its
  position, every fault at once; `indexes` that are no proper list are
  `{[], {:type, :indexes}}` (spec/00 §5). `rows_at!/2` answers the rows alone or raises.

      iex> table = Macaw.Data.Table.new!([{"t", :number, [10, 20, 30]}])
      iex> Macaw.Data.Table.rows_at(table, [2, 0, 7])
      {:ok, [%{"t" => 30}, %{"t" => 10}, nil]}
      iex> Macaw.Data.Table.rows_at(table, [0, -1, :a])
      {:error, [{[1], {:type, :non_neg_integer}}, {[2], {:type, :non_neg_integer}}]}
  """
  @spec rows_at(t(), [non_neg_integer()]) ::
          {:ok, [map() | nil]} | {:error, [{list(), term()}, ...]}
  def rows_at(%__MODULE__{} = table, indexes) when is_proper_list(indexes) do
    case index_faults(indexes, 0, []) do
      [] -> {:ok, gathered_rows(table, indexes)}
      faults -> {:error, faults}
    end
  end

  def rows_at(%__MODULE__{}, _indexes), do: {:error, [{[], {:type, :indexes}}]}

  @doc "As `rows_at/2`, the rows alone, raising `Macaw.Data.Error` with the faults."
  @spec rows_at!(t(), [non_neg_integer()]) :: [map() | nil]
  def rows_at!(table, indexes) do
    case rows_at(table, indexes) do
      {:ok, rows} ->
        rows

      {:error, faults} ->
        raise Macaw.Data.Error, reason: faults, what: "not row indexes", root: "indexes"
    end
  end

  defp index_faults([], _k, faults), do: :lists.reverse(faults)

  defp index_faults([i | rest], k, faults) when is_integer(i) and i >= 0,
    do: index_faults(rest, k + 1, faults)

  defp index_faults([_i | rest], k, faults),
    do: index_faults(rest, k + 1, [{[k], {:type, :non_neg_integer}} | faults])

  # The rows inside the table gathered in one pass (`Table.Subset.at/2`, the path `Finish`
  # and `Derived.Last` take), then read as the row view; past the end, `nil` in place.
  defp gathered_rows(_table, []), do: []

  defp gathered_rows(%__MODULE__{size: nil} = table, indexes),
    do: table |> warm() |> gathered_rows(indexes)

  defp gathered_rows(%__MODULE__{size: size} = table, indexes) do
    case Enum.filter(indexes, &(&1 < size)) do
      [] -> List.duplicate(nil, length(indexes))
      ^indexes -> subset_rows(table, indexes)
      inside -> in_place(indexes, subset_rows(table, inside), size, [])
    end
  end

  defp subset_rows(table, indexes),
    do: table |> Subset.ready() |> Subset.at(indexes) |> table_rows()

  defp in_place([], [], _size, acc), do: :lists.reverse(acc)

  defp in_place([i | rest], rows, size, acc) when i >= size,
    do: in_place(rest, rows, size, [nil | acc])

  defp in_place([_i | rest], [row | rows], size, acc), do: in_place(rest, rows, size, [row | acc])

  @doc """
  The rows `start` to `start + count - 1`, as a table of the same columns. It keeps the
  chunks the run spans, cut at both ends, and copies nothing (spec/01 §1.1.1).
  """
  @spec slice(t(), non_neg_integer(), non_neg_integer()) :: t()
  def slice(%__MODULE__{size: nil} = table, start, count),
    do: table |> warm() |> slice(start, count)

  def slice(%__MODULE__{size: size} = table, start, count)
      when is_integer(start) and start >= 0 and is_integer(count) and count >= 0 do
    first = min(start, size)
    n = min(count, size - first)
    %__MODULE__{table | chunks: cut(table.chunks, first, n), size: n}
  end

  # The views of `take` rows after the first `skip`.
  defp cut(_views, _skip, 0), do: []
  defp cut([{_chunk, _first, n} | rest], skip, take) when skip >= n, do: cut(rest, skip - n, take)

  defp cut([{chunk, first, n} | rest], skip, take) do
    k = min(n - skip, take)
    [{chunk, first + skip, k} | cut(rest, 0, take - k)]
  end

  # -- chunks -----------------------------------------------------------------------------

  @doc """
  The chunks the table reads, in order, each with the run of its rows the table reads:
  `{chunk, first, count}` (spec/01 §1.1.1). Every chunk the table references is in it, and
  nothing else.
  """
  @spec chunks(t()) :: [view()]
  def chunks(%__MODULE__{chunks: chunks}), do: chunks

  @doc """
  A source's table's origin (spec/01 §1.1.3), or `nil` for a table built from rows.
  """
  @spec origin(t()) :: origin() | nil
  def origin(%__MODULE__{origin: origin}), do: origin

  @doc """
  The table with `other`'s rows after its own (spec/01 §1.1.1, §1.1.3). The two have the
  same names in the same order, each of the same type; another table is
  `{:error, {:columns, expected, given}}`, each a list of `{name, type}`.

  A table built from rows takes `other`'s chunks as they are, copying nothing; it stays
  sorted by its column (`sorted/1`) only when `other`'s rows are in that column's order at
  or after its last, `other`'s own rows and the table's last read, else it is sorted by
  none (macaw_data#261). A source's
  table keeps its alignment: the rows that fall in its last chunk's slot are written into
  it, a chunk of the same id with new contents, and later rows start new chunks. `other`
  is of the same origin, else `{:error, {:origin, expected, given}}`, and its rows lie at
  or after the table's last row in the window field's order, else
  `{:error, {:unsorted, i}}`, `i` the row of `other`'s out of order.
  """
  @spec append(t(), t()) ::
          {:ok, t()}
          | {:error,
             {:columns, list(), list()}
             | {:origin, term(), term()}
             | {:unsorted, non_neg_integer()}}
  def append(%__MODULE__{} = table, %__MODULE__{} = other) do
    {table, other} = {ready(table), ready(other)}

    cond do
      header(table) != header(other) ->
        {:error, {:columns, header(table), header(other)}}

      table.origin != other.origin ->
        {:error, {:origin, table.origin, other.origin}}

      table.origin == nil ->
        {:ok,
         %__MODULE__{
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
  defp aligned(%__MODULE__{} = table, other) do
    with :ok <- in_order(table, other) do
      inserted = %{
        insert: table_rows(other),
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

  defp in_order(%__MODULE__{origin: %{window: window}} = table, other)
       when window != nil and table.size > 0 and other.size > 0 do
    [last] = column(slice(table, table.size - 1, 1), window)
    [next] = column(slice(other, 0, 1), window)
    if Origin.ordered?(last, next), do: :ok, else: {:error, {:unsorted, 0}}
  end

  defp in_order(_table, _other), do: :ok

  # The column two tables of no origin, one after the other, are still sorted by
  # (macaw_data#261): an empty side keeps the other's; else the table's, when `other`'s
  # first row is at or after its last and `other` is itself in that order, by its mark or
  # by its own rows. Only `other`'s rows and the table's last are read.
  defp joined_sorted(%__MODULE__{size: 0}, other), do: other.sorted
  defp joined_sorted(table, %__MODULE__{size: 0}), do: table.sorted
  defp joined_sorted(%__MODULE__{sorted: nil}, _other), do: nil

  defp joined_sorted(%__MODULE__{sorted: name} = table, other) do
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

  defp positions(%__MODULE__{chunks: views}, name),
    do:
      Enum.flat_map(views, fn {chunk, first, count} ->
        chunk |> Chunk.storage(name, first, count) |> Column.positions(count)
      end)

  # -- changes (spec/01 §1.1.4) -------------------------------------------------------------

  @doc """
  One increment's changes applied to the table (spec/01 §1.1.4): `{table, faults,
  unheld}`. `change` is `%{insert, retract, replace, schema, settled, thinned}`: the rows
  inserted, the rows retracted and the range replacements (`%{from, to, identities,
  rows}`) of one increment, already judged for lateness, overlaps and conflicts
  (spec/01 §4.2, §4.4); the source's schema (its identity and window field); the
  `complete_until` in force; and whether the holding is thinned.

  Row retractions, then range retractions, then insertions, each where its slot is: an
  open chunk is written again with its new contents, a settled chunk's change lands in its
  delta. A retraction that is not held, held only at another window value, or that can't
  tell rows apart is `{:retract, reason, row}` in `faults`, or counted in `unheld` against
  a thinned holding. Rows to insert that don't pack under the table's columns are
  `{:table, faults}`, and nothing is applied. A settled chunk whose delta reaches a
  quarter of its base is compacted.

  A table that is not a source's keeps the column it is sorted by only while its rows are
  in that column's order (macaw_data#261): when nothing is inserted, when `schema`'s window
  field is that column, or when the rows inserted after the held ones are in its order from
  the last held row; else it is sorted by none.
  """
  @spec apply(t(), map()) :: {t(), list(), non_neg_integer()}
  def apply(%__MODULE__{} = table, change) when is_map(change) do
    {table, faults, unheld, nil} = apply_indexed(table, Map.delete(change, :index), nil)
    {table, faults, unheld}
  end

  @doc false
  # As `apply/2`, keeping a holder's identity index of the table in step
  # (`Macaw.Data.Table.Identity`, macaw_data#324): `{table, faults, unheld, index}`. `index`
  # is the index of `table`'s rows under `change.schema`'s identity, or `nil` for none; a
  # table laid in event time or of no origin is never indexed.
  @spec apply_indexed(t(), map(), map() | nil) :: {t(), list(), non_neg_integer(), map() | nil}
  def apply_indexed(%__MODULE__{} = table, change, index) when is_map(change) do
    change =
      Map.merge(
        %{insert: [], retract: [], replace: [], schema: nil, settled: nil, thinned: false},
        change
      )

    chunks = whole(table)

    {chunks, next, faults, unheld, index} =
      Macaw.Data.Table.Apply.run(
        %{header: header(table), origin: table.origin, chunks: chunks, next: table.next},
        Map.put(change, :index, index)
      )

    applied = with_chunks(table, chunks, next)

    {%__MODULE__{applied | sorted: applied_sorted(table, applied, change, faults)}, faults,
     unheld, index}
  end

  # The column a table is still sorted by once a change is applied (macaw_data#261). A
  # source's table merges every row in its window field's order, and so does a table of no
  # origin under a schema whose window field is that column; retractions keep any order.
  # Otherwise the rows inserted (a replacement's among them) are laid after the held ones
  # in the order given: the mark is kept when they are in order from the last held row,
  # only they and that row read. Under another window field they are placed by it, so the
  # mark goes; nothing is inserted when the rows don't pack.
  defp applied_sorted(%__MODULE__{sorted: nil}, _applied, _change, _faults), do: nil

  defp applied_sorted(%__MODULE__{origin: origin} = table, _, _, _) when origin != nil,
    do: table.sorted

  defp applied_sorted(%__MODULE__{sorted: name}, applied, change, faults) do
    inserted = length(change.insert) + Enum.sum(Enum.map(change.replace, &length(&1.rows)))
    time = change.schema && Schema.window_field(change.schema)

    cond do
      inserted == 0 or match?([{:table, _} | _], faults) -> name
      time == name -> name
      time != nil or applied.size == nil -> nil
      true -> tail_sorted(applied, inserted, name)
    end
  end

  defp tail_sorted(%__MODULE__{size: size} = applied, inserted, name) do
    from = max(size - inserted - 1, 0)
    if in_order?(slice(applied, from, 1), slice(applied, from + 1, size), name), do: name
  end

  # The table's chunks, each whole: a view that reads part of its chunk written as a chunk
  # of its own, of the same id.
  defp whole(%__MODULE__{chunks: views} = table) do
    for {chunk, first, count} <- views do
      if first == 0 and count in [nil, Chunk.size(chunk)] do
        chunk
      else
        rows = table_rows(%__MODULE__{table | chunks: [{chunk, first, count}], size: count})
        id = if table.origin, do: Chunk.id(chunk)
        {:ok, chunk} = Chunk.of_rows(header(table), rows, id)
        chunk
      end
    end
  end

  defp with_chunks(%__MODULE__{} = table, chunks, next) do
    views = for chunk <- chunks, Chunk.size(chunk) != 0, do: {chunk, 0, Chunk.size(chunk)}
    counts = Enum.map(views, &elem(&1, 2))
    size = if nil in counts, do: nil, else: Enum.sum(counts)
    %__MODULE__{table | chunks: views, size: size, next: next}
  end

  @doc """
  Whether `chunk` of the table is settled under `complete_until` (spec/01 §1.1.4): its
  span ends at or before it. Never for a chunk of rows with no window value, and never in
  a table that is not a source's in event time.
  """
  @spec settled?(t(), Chunk.t(), term()) :: boolean()
  def settled?(%__MODULE__{origin: origin}, chunk, complete_until) do
    case {Origin.windowed?(origin), Chunk.id(chunk)} do
      {true, {_source, _resolution, slot}} -> Origin.settled?(origin, slot, complete_until)
      _other -> false
    end
  end

  @doc """
  The table with every cold chunk it holds fetched once (spec/01 §1.1.4): its base in
  memory, and its size and content digest, pending under a predicate delete, computed as
  read. Every read of a table whose size is pending warms it first.
  """
  @spec warm(t()) :: t()
  def warm(%__MODULE__{} = table),
    do: with_chunks(table, Enum.map(whole(table), &Chunk.warm/1), table.next)

  # A table whose size is pending, warmed; any other as it is.
  defp ready(%__MODULE__{size: nil} = table), do: warm(table)
  defp ready(table), do: table

  @doc """
  The table without its oldest `n` rows: every chunk wholly before the cut dropped, the
  first that remains read from the cut (spec/01 §1.1.1). A dropped chunk is referenced by
  nothing in the table, so it is freed once nothing else references it.
  """
  @spec trim(t(), non_neg_integer()) :: t()
  def trim(%__MODULE__{size: size} = table, n) when is_integer(n) and n >= 0,
    do: slice(table, n, size)

  @doc """
  The table in canonical chunks, each whole, packed from its own values and hashed
  (spec/01 §1.1.1): `chunk_rows/0` rows each from the first, the last shorter, for a table
  built from rows or of steps' outputs; a source's table on its origin's slots
  (spec/01 §1.1.3). Two equal tables of one origin compact to the same struct; a table
  already canonical is returned as it is.
  """
  @spec compact(t()) :: t()
  def compact(%__MODULE__{size: nil} = table), do: table |> warm() |> compact()

  def compact(%__MODULE__{origin: origin} = table) when origin != nil do
    if canonical?(table.chunks, origin),
      do: table,
      else: with_chunks(table, Enum.map(whole(table), &Chunk.compact/1), table.next)
  end

  # Rebuilt from its own values, the same rows in the same order: `new/2` marks only an
  # origin's window field, so the column the table is known to be sorted by is carried
  # over (macaw_data#260).
  def compact(%__MODULE__{origin: origin} = table) do
    if canonical?(table.chunks, origin) do
      table
    else
      {:ok, compacted} =
        new(for({name, type} <- header(table), do: {name, type, column(table, name)}))

      %__MODULE__{compacted | sorted: table.sorted}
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

  @doc false
  # The table's data alone (spec/02 §6.2, macaw_data#107): the same names, types, rows and
  # sort, each chunk's run of rows its columns' storage as read, under no origin and no
  # chunk identity, every cold chunk fetched, so the table holds no source, no id and no
  # function, only its values' buffers. What a stored function is handed.
  @spec detached(t()) :: t()
  def detached(%__MODULE__{} = table) do
    table = warm(table)
    header = header(table)

    chunks =
      for {chunk, first, count} <- table.chunks,
          do: {Chunk.detached(chunk, header, first, count), 0, count}

    %__MODULE__{
      names: table.names,
      types: table.types,
      chunks: chunks,
      size: table.size,
      sorted: table.sorted
    }
  end

  # -- identity ---------------------------------------------------------------------------

  @doc false
  # The table with each chunk, and then the table itself, the very term `seen` holds for
  # one `==` to it, found by its identity (`Chunk.id/1`, `Chunk.version/1`, its size and
  # the run the table reads) and confirmed by `==`, which compares the buffers' bytes and
  # decodes nothing: so the terms equal tables share after a message copied them apart are
  # one term again (`Macaw.Data.Monitor.share/1`, macaw_data#323). A term found first is
  # put in `seen` for the next. Work in chunks, never in rows. The identity it found the
  # table by is answered with it.
  @spec shared(t(), map()) :: {t(), term(), map()}
  def shared(%__MODULE__{chunks: views} = table, seen) when is_map(seen) do
    {views, seen} =
      Enum.map_reduce(views, seen, fn {chunk, first, count}, seen ->
        key = {:chunk, Chunk.id(chunk), Chunk.version(chunk), chunk.size}
        {chunk, seen} = one(key, chunk, seen)
        {{chunk, first, count}, seen}
      end)

    table = %{table | chunks: views}
    ids = for {c, f, n} <- views, do: {Chunk.id(c), Chunk.version(c), f, n}
    key = {:table, table.size, ids}
    {table, seen} = one(key, table, seen)
    {table, key, seen}
  end

  defp one(key, term, seen) do
    case seen do
      %{^key => held} when held == term -> {held, seen}
      %{^key => _other} -> {term, seen}
      _ -> {term, Map.put(seen, key, term)}
    end
  end

  @doc """
  Whether two tables have the same contents (spec/01 §1.1.2): the same names in order, each
  of the same type, and each column's values in order, compared strictly, as the digest
  tells them apart (`1` and `1.0` differ, and `0.0` and `-0.0`). How the rows are chunked
  never matters. Exactly when `digest/1` of the two is equal.
  """
  @spec equal?(t(), t()) :: boolean()
  def equal?(%__MODULE__{} = a, %__MODULE__{} = b) do
    {a, b} = {ready(a), ready(b)}

    a.size == b.size and header(a) == header(b) and
      (a.chunks == b.chunks or same_contents?(a, b))
  end

  # Two tables of whole hashed chunks laid out alike, each chunk's columns in the table's
  # order, are equal exactly when their chunks' content digests are (spec/01 §1.1.2):
  # nothing is decoded. Any other pair compares its columns.
  defp same_contents?(a, b) do
    case {digests(a), digests(b)} do
      {{:ok, {counts, digests}}, {:ok, {counts, others}}} -> digests == others
      _other -> Enum.all?(a.names, &(column(a, &1) === column(b, &1)))
    end
  end

  defp digests(%__MODULE__{chunks: views} = table) do
    header = header(table)

    Enum.reduce_while(views, {:ok, {[], []}}, fn {chunk, first, count}, {:ok, {counts, acc}} ->
      digest = Chunk.digest(chunk)

      if first == 0 and count == Chunk.size(chunk) and not Chunk.delta?(chunk) and
           is_binary(digest) and Chunk.header(chunk) == header,
         do: {:cont, {:ok, {[count | counts], [digest | acc]}}},
         else: {:halt, :general}
    end)
  end

  @doc """
  The table's content digest (spec/01 §1.1.2): 64 lowercase hex characters, a SHA-256 over
  its canonical form, each value a tag, a word and bytes of its own, whatever form holds
  it. Over the values, never the buffers: a chunking, a column's form and a dictionary's
  order all keep it, and the origin is not part of it.
  """
  @spec digest(t()) :: String.t()
  def digest(%__MODULE__{size: nil} = table), do: table |> warm() |> digest()

  def digest(%__MODULE__{chunks: chunks, size: size} = table) do
    columns =
      for name <- table.names do
        for {chunk, first, count} <- chunks,
            do: fn -> {Chunk.storage(chunk, name, first, count), count} end
      end

    Digest.digest(header(table), size, columns)
  end

  defp header(%__MODULE__{names: names, types: types}), do: Enum.map(names, &{&1, types[&1]})

  @doc false
  # The table's canonical term, what the kernel's digest encodes in its place
  # (`Macaw.Layers.Digest`, spec/01 §1.1.2): `{"macaw.table", header, digests}`, its
  # header and the content digests of its rows a canonical chunk at a time, equal exactly
  # when `equal?/2` holds. Whole canonical chunks give the digests they keep.
  @spec canonical(t()) :: {String.t(), [{name(), type()}], [String.t()]}
  def canonical(%__MODULE__{size: nil} = table), do: table |> warm() |> canonical()
  def canonical(%__MODULE__{chunks: views} = table), do: Digest.canonical(header(table), views)

  @doc """
  A tensor's columns, or tuple rows' elements, under `names`, in order.

  Column `i` of a rank-2 tensor is `Enum.at(names, i)`, and a rank-1 tensor is one column.
  A tensor whose width is not `length(names)` is `{:error, {:width, length(names), width}}`,
  one of another rank `{:error, {:rank, rank}}`. Tuple rows are named row by row, element
  `i` under `Enum.at(names, i)`; a tuple of another size is `{:error, {:width, n, size}}`.
  Any other source is `{:ok, source}`, unchanged.

      iex> Macaw.Data.Table.named([{1, 4.0}, {2, 5.0}], ["x", "y"])
      {:ok, [%{"x" => 1, "y" => 4.0}, %{"x" => 2, "y" => 5.0}]}
      iex> Macaw.Data.Table.named([{1, 4.0, 7}], ["x", "y"])
      {:error, {:width, 2, 3}}
  """
  @spec named(source(), [name()]) ::
          {:ok, source()}
          | {:error, {:width, non_neg_integer(), non_neg_integer()} | {:rank, non_neg_integer()}}
  defdelegate named(source, names), to: Edge

  @doc """
  Whether a source's rows have no names: a tensor, or tuple rows (a list whose first
  row is a tuple and which is not a keyword list of columns). `named/2` gives them some.

      iex> Macaw.Data.Table.unnamed?([{1, 4.0}])
      true
      iex> Macaw.Data.Table.unnamed?([x: [1, 2]])
      false
  """
  @spec unnamed?(term()) :: boolean()
  defdelegate unnamed?(source), to: Edge

  @doc """
  The value of column `name` in `row`, by either spelling of the name: the key itself, else
  an atom name as its string and a string name as the atom key spelled the same. `nil`
  when neither is a key. No atom is ever made. A present key is read with one match, and
  the other spelling is looked for only on a miss (macaw_data#294): it is the read a frame
  loop makes for every channel of every item.
  """
  @spec get(map(), name()) :: term()
  def get(row, name) do
    case row do
      %{^name => value} -> value
      _other -> Edge.other(row, name)
    end
  end

  @doc """
  The key of `row` that spells `name`: `name` itself when it is a key, else the key of the
  other spelling, `nil` when neither is. The atom key a string finds is remembered for the
  calling process, so reading one field from every row scans one row's keys. No atom is
  ever made or looked up by name: the remembered key is one a row held.

      iex> Macaw.Data.Table.key(%{cpu: 1}, "cpu")
      :cpu
      iex> Macaw.Data.Table.key(%{"cpu" => 1}, :cpu)
      "cpu"
      iex> Macaw.Data.Table.key(%{cpu: 1}, "mem")
      nil
  """
  @spec key(map(), name()) :: name() | nil
  defdelegate key(row, name), to: Edge

  @doc "The accessor `fn row -> get(row, name) end`; a function is returned unchanged."
  @spec accessor(name() | (row() -> term())) :: (row() -> term())
  def accessor(fun) when is_function(fun, 1), do: fun
  def accessor(name) when is_atom(name) or is_binary(name), do: &get(&1, name)

  @doc """
  The names of the columns whose values are all temporal: at least one value not `nil`,
  and every value `nil` or `temporal?/1`. The whole column is read. `{:ok, names}`, or
  `source/1`'s `{:error, faults}` for a source of no shape `rows/1` reads (macaw_data#161);
  a table's are its `:time` columns.

      iex> Macaw.Data.Table.time_columns(%{t: [~D[2024-01-01], nil], v: [1, 2]})
      {:ok, [:t]}
      iex> Macaw.Data.Table.time_columns([%{t: ~D[2024-01-01]}, 2])
      {:error, [{[], {:type, :rows}}]}
  """
  @spec time_columns(source() | t()) :: {:ok, [name()]} | {:error, [{list(), term()}, ...]}
  def time_columns(%__MODULE__{} = table),
    do: {:ok, for(name <- table.names, column_type(table, name) == :time, do: name)}

  def time_columns(source), do: Edge.time_columns(source)

  @doc "As `time_columns/1`, the names alone, raising `Macaw.Data.Error` with the source's faults."
  @spec time_columns!(source() | t()) :: [name()]
  def time_columns!(source) do
    case time_columns(source) do
      {:ok, names} ->
        names

      {:error, faults} ->
        raise Macaw.Data.Error, reason: faults, what: "not a source of rows", root: "source"
    end
  end

  @doc """
  Every named column's type, read whole: all non-`nil` values temporal is `:time`, all
  numbers `:number`, all strings `:text`, all color terms `:color` (a literal or a typed
  color, `Macaw.Data.Schema.color?/1`), all `{x, y}` pairs of numbers `:point` (the tuple,
  any range, as a `:point` column packs; a list `[x, y]` is not one, macaw_data#298), all
  atoms or booleans `:category`. A string is never a color, so a column of CSS text is
  `:text`. A mixed or empty column is left out.
  A suggestion for a tool, never something a reader relies on; a table's own declared
  types are `column_type/2`'s, and a table answers those. `{:ok, types}`, or `source/1`'s
  `{:error, faults}` for a source of no shape `rows/1` reads (macaw_data#161).

      iex> rows = [%{t: ~U[2024-01-01 00:00:00Z], v: 1, k: :a, s: "x", c: {:color, "good"}, m: 1},
      ...>         %{t: ~U[2024-01-02 00:00:00Z], v: 2.5, k: :b, s: "y", c: nil, m: "two"}]
      iex> Macaw.Data.Table.column_types(rows)
      {:ok, %{t: :time, v: :number, k: :category, s: :text, c: :color}}
      iex> Macaw.Data.Table.column_types([%{pos: {12.5, 41.9}}, %{pos: nil}, %{pos: {-0.1, 51.5}}])
      {:ok, %{pos: :point}}
      iex> Macaw.Data.Table.column_types([%{pos: {12.5, 41.9}}, %{pos: [1, 2]}])
      {:ok, %{}}
      iex> Macaw.Data.Table.column_types([%{t: 1}, 2])
      {:error, [{[], {:type, :rows}}]}
  """
  @spec column_types(source() | t()) ::
          {:ok, %{name() => type()}} | {:error, [{list(), term()}, ...]}
  def column_types(%__MODULE__{} = table),
    do: {:ok, Map.new(table.names, &{&1, column_type(table, &1)})}

  def column_types(source), do: Edge.column_types(source)

  @doc "As `column_types/1`, the types alone, raising `Macaw.Data.Error` with the source's faults."
  @spec column_types!(source() | t()) :: %{name() => type()}
  def column_types!(source) do
    case column_types(source) do
      {:ok, types} ->
        types

      {:error, faults} ->
        raise Macaw.Data.Error, reason: faults, what: "not a source of rows", root: "source"
    end
  end

  @doc """
  Whether a value is a point in time: a `DateTime`, `Date` or `NaiveDateTime`, or a string
  in ISO 8601 form that one of those parses.
  """
  @spec temporal?(term()) :: boolean()
  defdelegate temporal?(value), to: Edge
end

defimpl Macaw.Layers.Digest, for: Macaw.Data.Table do
  # A table's digest is of its contents, never its layout (spec/01 §1.1.2).
  def canonical(table), do: Macaw.Data.Table.canonical(table)
end
