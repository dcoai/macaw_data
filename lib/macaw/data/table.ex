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

  alias Macaw.Data.Table.{Build, Chunk, Digest, Edge, Origin, Read, Reshape, Rows}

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

  # The work is done in hidden modules, one a concern (macaw_data#322): building in
  # `Table.Build`, reading columns in `Table.Read`, the row view in `Table.Rows`, and
  # cutting, joining and changing in `Table.Reshape`. This module holds the API and its
  # docs, and delegates. A function with a `!` twin is a `def` calling through, not a
  # `defdelegate`: ci/raises.exs finds a twin's value function only as a `def`.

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
  def new(columns, opts \\ []), do: Build.new(columns, opts)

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
  defdelegate from_chunks(header, chunks, opts \\ []), to: Build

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
  ISO 8601 string parsed. **A table holds every row it is given, or there is a fault**
  (macaw_data#357): rows with no names to pack columns by, tuple rows or a tensor's, are
  `{[], :unnamed}`, never a table without them (`named/2` names them first, and a
  delivery is packed by its own `names:`, as `Macaw.Data.Delivery.table/2` packs it); row
  maps with no key are as many rows of no column. `{:ok, table}`, `source/1`'s faults for
  a source of no shape it reads, `{[:types], {:type, :map}}` for `types:` that is no map,
  an option it does not take `{[key], :unknown_key}`, or `new/1`'s faults.
  """
  @spec from(source() | t(), keyword()) :: {:ok, t()} | {:error, [{list(), term()}, ...]}
  def from(source, opts \\ []), do: Build.from(source, opts)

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
  defdelegate column(table, name), to: Read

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
  defdelegate packed(table, name), to: Read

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
  def window(table, name, first, count), do: Read.window(table, name, first, count)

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
  defdelegate fold_column(table, name, acc, fun), to: Read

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
  defdelegate extent(table, name), to: Read

  @doc """
  How many of column `name`'s values are present, not `nil` (spec/01 §1.1.6): its
  validity bits counted a byte at a time, or a form that keeps none read. `nil` for a name
  the table does not have.

      iex> table = Macaw.Data.Table.new!([{"v", :text, ["a", nil, "c"]}])
      iex> Macaw.Data.Table.count_valid(table, "v")
      2
  """
  @spec count_valid(t(), name()) :: non_neg_integer() | nil
  defdelegate count_valid(table, name), to: Read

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
  def rows(source), do: Rows.rows(source)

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

  @doc "Row `i` (from 0) as a map, or `nil` past the end."
  @spec row(t(), non_neg_integer()) :: map() | nil
  defdelegate row(table, i), to: Rows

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
  def rows_at(table, indexes), do: Rows.rows_at(table, indexes)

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

  @doc """
  The rows `start` to `start + count - 1`, as a table of the same columns. It keeps the
  chunks the run spans, cut at both ends, and copies nothing (spec/01 §1.1.1).
  """
  @spec slice(t(), non_neg_integer(), non_neg_integer()) :: t()
  defdelegate slice(table, start, count), to: Reshape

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
  defdelegate append(table, other), to: Reshape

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
  defdelegate apply(table, change), to: Reshape

  @doc """
  As `apply/2`, also answering the chunks the change wrote (spec/01 §1.1.4,
  macaw_data#378): `{table, faults, unheld, %{changed: changed, dropped: dropped}}`.
  `changed` is each chunk left with rows whose `{Chunk.id/1, Chunk.version/1}` the table
  didn't hold before, in the table's order; `dropped` each id the table held that it no
  longer does. So a holder routing changes to readers learns them from the change itself,
  never by comparing every chunk before and after: the answer costs the chunks the change
  wrote, not the table's.
  """
  @spec apply_changed(t(), map()) ::
          {t(), list(), non_neg_integer(), %{changed: [{term(), term()}], dropped: [term()]}}
  defdelegate apply_changed(table, change), to: Reshape

  @doc false
  # As `apply_indexed/3`, also answering the chunks the change wrote, as `apply_changed/2`
  # does, and `before`, each id written with its version before, `:new` for one laid new:
  # `{table, faults, unheld, index, changes}` (macaw_data#378). A holder composes several
  # changes' answers by it. `changes.hashing` is the digest contexts of the chunks it
  # appended to, which the holder hands back as `change.hashing` (macaw_data#377), so the
  # next append to an open chunk hashes only its own rows.
  @spec apply_tracked(t(), map(), map() | nil) ::
          {t(), list(), non_neg_integer(), map() | nil, map()}
  defdelegate apply_tracked(table, change, index), to: Reshape

  @doc false
  # As `apply/2`, keeping a holder's identity index of the table in step
  # (`Macaw.Data.Table.Identity`, macaw_data#324): `{table, faults, unheld, index}`. `index`
  # is the index of `table`'s rows under `change.schema`'s identity, or `nil` for none; a
  # table laid in event time or of no origin is never indexed.
  @spec apply_indexed(t(), map(), map() | nil) :: {t(), list(), non_neg_integer(), map() | nil}
  defdelegate apply_indexed(table, change, index), to: Reshape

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
  defdelegate warm(table), to: Reshape

  @doc """
  The table without its oldest `n` rows: every chunk wholly before the cut dropped, the
  first that remains read from the cut (spec/01 §1.1.1). A dropped chunk is referenced by
  nothing in the table, so it is freed once nothing else references it.
  """
  @spec trim(t(), non_neg_integer()) :: t()
  defdelegate trim(table, n), to: Reshape

  @doc false
  # The table without the chunks whose ids `ids` (a `MapSet`) holds, every other view kept
  # as it is, by id and version: what a holder dropping chunks by id keeps
  # (`Macaw.Data.Source.Push.drop/2`, spec/01 §6.4.3).
  @spec without_chunks(t(), MapSet.t()) :: t()
  def without_chunks(%__MODULE__{size: nil} = table, ids),
    do: table |> warm() |> without_chunks(ids)

  def without_chunks(%__MODULE__{chunks: views} = table, ids) do
    kept =
      Enum.reject(views, fn {chunk, _first, _count} -> MapSet.member?(ids, Chunk.id(chunk)) end)

    %{table | chunks: kept, size: Enum.sum(Enum.map(kept, &elem(&1, 2)))}
  end

  @doc """
  The table in canonical chunks, each whole, packed from its own values and hashed
  (spec/01 §1.1.1): `chunk_rows/0` rows each from the first, the last shorter, for a table
  built from rows or of steps' outputs; a source's table on its origin's slots
  (spec/01 §1.1.3). Two equal tables of one origin compact to the same struct; a table
  already canonical is returned as it is.
  """
  @spec compact(t()) :: t()
  defdelegate compact(table), to: Reshape

  @doc false
  # The table's data alone (spec/02 §6.2, macaw_data#107): the same names, types, rows and
  # sort, each chunk's run of rows its columns' storage as read, under no origin and no
  # chunk identity, every cold chunk fetched, so the table holds no source, no id and no
  # function, only its values' buffers. What a stored function is handed.
  @spec detached(t()) :: t()
  defdelegate detached(table), to: Reshape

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
    {a, b} = {Reshape.ready(a), Reshape.ready(b)}

    a.size == b.size and Reshape.header(a) == Reshape.header(b) and
      (a.chunks == b.chunks or same_contents?(a, b))
  end

  # Two tables whose views read the same runs of chunks of one content digest each are
  # equal, whatever else differs about the chunks. Two of whole hashed chunks laid out
  # alike, each chunk's columns in the table's order, are equal exactly when their chunks'
  # content digests are (spec/01 §1.1.2); a chunk with a delta is hashed as it reads, so it
  # is told apart by its digest as well (macaw_data#343). Nothing is decoded. Any other
  # pair compares its columns.
  defp same_contents?(a, b), do: same_runs?(a.chunks, b.chunks) or same_digests?(a, b)

  defp same_digests?(a, b) do
    case {digests(a), digests(b)} do
      {{:ok, {counts, digests}}, {:ok, {counts, others}}} -> digests == others
      _other -> Enum.all?(a.names, &(column(a, &1) === column(b, &1)))
    end
  end

  defp same_runs?([], []), do: true

  defp same_runs?([{chunk, first, count} | views], [{other, first, count} | others]) do
    digest = Chunk.digest(chunk)

    is_binary(digest) and digest == Chunk.digest(other) and
      Chunk.header(chunk) == Chunk.header(other) and same_runs?(views, others)
  end

  defp same_runs?(_views, _others), do: false

  defp digests(%__MODULE__{chunks: views} = table) do
    header = Reshape.header(table)

    Enum.reduce_while(views, {:ok, {[], []}}, fn {chunk, first, count}, {:ok, {counts, acc}} ->
      digest = Chunk.digest(chunk)

      if first == 0 and count == Chunk.size(chunk) and is_binary(digest) and
           Chunk.header(chunk) == header,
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

    Digest.digest(Reshape.header(table), size, columns)
  end

  @doc false
  # The table's canonical term, what the kernel's digest encodes in its place
  # (`Macaw.Layers.Digest`, spec/01 §1.1.2): `{"macaw.table", header, digests}`, its
  # header and the content digests of its rows a canonical chunk at a time, equal exactly
  # when `equal?/2` holds. Whole canonical chunks give the digests they keep.
  @spec canonical(t()) :: {String.t(), [{name(), type()}], [String.t()]}
  def canonical(%__MODULE__{size: nil} = table), do: table |> warm() |> canonical()

  def canonical(%__MODULE__{chunks: views} = table),
    do: Digest.canonical(Reshape.header(table), views)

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
  loop makes for every channel of every item. `nil` is no name (macaw_data#307): `get(row,
  nil)` is `nil`, and a row's `nil` key is read by no name.
  """
  @spec get(map(), name()) :: term()
  def get(_row, nil), do: nil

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
  ever made or looked up by name: the remembered key is one a row held. `nil` is no name,
  so `key(row, nil)` is `nil`, no key, and a row's `nil` key is no name's (macaw_data#307).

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
