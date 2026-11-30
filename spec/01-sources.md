# 01 — Sources {#sources}

A **source** is anything a component's slot reads. One contract serves feeds, queries, derived sources, state sources and exports. It is a strict superset of visualize's `Visualize.Feed`: an existing feed is a source with no parameters.

## 1. The data model {#sources-data}

- **`Data.Table`:** columnar typed data, the currency of deliveries, derived sources and components. Row lists are accepted at the edge ([§1.1](#sources-table)). (visualize.md C1.)
- **`Data.Schema`:** each field's **meaning**: `type` (`:time | :number | :category | :text | :point | :term`, a `:point` being a geographic position and a `:term` a value data carries and does not judge), and where known `unit` (UCUM), `quantity`, `label`, `order`, `status`, `polarity`, `continuity`, `bounds`, `identity`, `window`, and declared `values` with their names ([§1.2](#sources-schema)). (visualize.md C1.)
- **The window field** is the field a request's window applies to: the one marked `window: true`, else the schema's only `:time` field. A `box` window applies to a `:point` window field. A schema with neither, or with several `:time` fields and none marked, has no window field, and requests to it carry none ([§1.5](#sources-schema-window)).
- **macaw_data holds no color.** A schema says what a field means and never how it is drawn; color is the rendering side's to choose from the meaning, such as a value's `status` role ([§1.7](#sources-schema-colors), dco-tek/macaw/macaw#478). A value a host keeps that happens to be a color is a `:term`, carried and not judged.
- **A schema's version is the SHA-256 of a canonical encoding,** the kernel's digest of the schema's term, its fields with every name normalized to its string at construction; the JSON form is an adapter the version never goes through ([§1.10](#sources-schema-version)). A delivery names the version, and a push sends the schema before rows made under it. (visualize.md C1; metresis.md C1.)
- **Identity is declared** (`identity: true`, composite allowed), never guessed. Selection, `latest` and per-identity derivations read it. (visualize.md C1.)
- **Units and quantities** come from one vocabulary, specified in [03](03-units.md): UCUM codes with an ISO 4217 currency extension, and a fixed list of quantities. Nothing translates between two vocabularies. (metresis.md C1.)

### 1.1 The table {#sources-table}

**`Macaw.Data.Table` is columnar typed data,** the currency of derived sources and components, and the form a delivery packs into for a reader that wants columns (§3). A table is named columns of declared types, every column the same length. Its design is visualize#916's (closed when this step absorbed it): rows as lists of maps cost a garbage collection that copies every row, and packed columns don't.

| Type | Holds |
|---|---|
| `:number` | integers and floats |
| `:time` | `DateTime`s, `NaiveDateTime`s or `Date`s |
| `:text` | any value; text is strings |
| `:category` | any value; a category is a string, an atom spelling one, or a boolean |
| `:point` | `{longitude, latitude}` pairs of numbers |
| `:term` | any value |

**Packing never changes a value.** A column is stored in the narrowest form that holds exactly what it was given, laid out as the [Arrow columnar format](https://arrow.apache.org/docs/format/Columnar.html) lays it out, so a column reaches Arrow JS, Explorer, DuckDB or Parquet with at most a copy. Every value reads back `==` to the one given, with one exception by design: a category's atom reads back as the string that spells it. A column whose values no packed form of its type holds exactly is kept as its list of values, whatever its declared type; its type does not change. The forms (macaw#188 D5, #16):

| Type | Values | Stored as | Arrow's form |
|---|---|---|---|
| `:number` | every one an integer in int64 | little-endian int64 values | `int64` |
| | every one a float | little-endian float64 values | `float64` |
| | both, every integer within ±2^53 | float64 values and an integral bitmap, a bit set where the value was an integer | extension `macaw.integral`, a struct of `value: float64` (first) and `integral: bool` |
| | both, an integer beyond ±2^53 | a dense union: an int8 type id per value (0 for int64, 1 for float64), an int32 offset per value into that child, and the two children | `dense_union<int64 = 0, float64 = 1>`; a missing value is a missing slot of the int64 child, since a union has no validity bitmap of its own |
| | an integer beyond int64 | the list | (none) |
| `:time` | `DateTime`s, every one UTC (`Etc/UTC`, `UTC`, both offsets 0) | int64 microseconds since the Unix epoch | `timestamp[us, UTC]` |
| | `DateTime`s in any other zone | the same UTC microseconds, an int32 code per value, and the column's dictionary of whole zones `{time_zone, zone_abbr, utc_offset, std_offset}` in the order they first appear | extension `macaw.zoned` over a struct whose first field is `instant: timestamp[us, UTC]` and whose second is `zone`, the codes into a dictionary of structs of `time_zone: utf8`, `zone_abbr: utf8`, `utc_offset: int32`, `std_offset: int32` |
| | `NaiveDateTime`s | int64 wall-clock microseconds since 1970-01-01 00:00:00 | `timestamp[us]`, no zone |
| | `Date`s | int32 days since 1970-01-01 | `date32` |
| | kinds mixed, or a calendar other than ISO | the list | (none) |
| `:text` | strings, each valid UTF-8 (`String.valid?/1`) | n + 1 int32 offsets and one data buffer of the strings' bytes, value i the bytes from offset i to offset i + 1 | `utf8` |
| | binaries, one not valid UTF-8 | the same offsets and data | `binary` |
| | anything else, or more than 2^31 - 1 bytes | the list | (none) |
| `:category` | strings (valid UTF-8) and atoms, with or without booleans | an int32 code per value into a dictionary that is itself a text column of the distinct strings, in the order they first appear; an atom and the string that spells it (`Operations.same?/2`) are one code. Booleans beside them take two side bitmaps, which slots hold a boolean (their kind) and its value | `dictionary<int32, utf8>`; with booleans, extension `macaw.category` over a struct of that dictionary (first, missing at a boolean's slot) and `boolean: bool` (missing elsewhere) |
| | booleans only | a bitmap of the values | `bool` |
| | any other value (strings beside numbers), or a string not valid UTF-8 | the list, each atom as its string | (none) |
| `:point` | `{x, y}` pairs of numbers, no coordinate past int64 | two number columns, the x coordinates and the y, each in the form above a number column of those coordinates takes (int64, float64, integral or a dense union), a missing point missing in both, and the points' own validity bitmap (macaw_data#234) | extension `macaw.point`, a struct of `x` (first) and `y`, each its number form's Arrow form |
| | a coordinate past int64 | the list | (none) |
| `:term` | any | an int32 code per value into a tuple of the column's distinct terms, in the order they first appear, each told apart as exactly as a map key tells it (`1` and `1.0`, `0.0` and `-0.0` are two), and a validity bitmap (macaw_data#235, #447) | (none: the dictionary holds terms, which no Arrow type does; the codes are an Arrow `int32` array) |

- **A point is two numbers.** Each coordinate keeps its own number form, so integer and float coordinates read back as given, as a number column's values do, and every operation on the column (a slice, a gather, a join end to end, an open chunk's join, §1.1.4) is its two coordinates'. Its canonical form (§1.1.2) is a point's, any other term's, built from the coordinates' buffers. A coordinate past int64 keeps the column a list, as it keeps a number column one.
- **A term is held once.** A term (a map, a tuple, a color a host keeps) is a nested value of no fixed width, but a column repeats few of them: its terms form holds each distinct one once and reads it back as the very term given, and its tuple of terms takes no more words than the list it replaces. Its tag is its own, never a category's dictionary, whose entries are strings that grouping and filtering read as text. Its canonical form (§1.1.2) encodes each distinct term once and repeats its bytes by code, and a value that is not data is refused by its path as it was, each distinct term judged once. The form was the `:color` type's first (macaw_data#235); a color is no type of data's now, and a column of colors is a `:term` one (macaw_data#447, dco-tek/macaw/macaw#478). **A possible later form:** 128-bit integers, or a general fixed-width byte form (a fixed-size binary per value), would let a number past int64 pack, and with it more types; nothing needs one yet.

- **Faithful zones without a time-zone database.** A `DateTime` holds its zone's name, abbreviation and both offsets, and `==` compares them all. Offsets change within one zone (Denver is MST in winter, MDT in summer), and macaw_data has no time-zone database, so a zone name on the column could not rebuild the values. A zoned column stores each whole zone once in its dictionary: one named zone is about two entries, standard and daylight time. Any Arrow reader of the struct's first field reads the correct instants.
- **Precision.** A time's precision (the second element of its `microsecond`) is on the column when every value shares it, else in a side buffer of one byte per value. In Arrow's form it is the field's metadata `macaw.precision` when uniform; else a `precision: uint8` field, the last of `macaw.zoned`'s struct, or, for a UTC or naive column, of an extension `macaw.precise` over a struct of `instant` (first) and `precision`. So `~U[2026-01-01 00:00:00Z]` and `~U[2026-01-01 00:00:00.000000Z]` stay distinct.
- **Category values read back as strings** by `rows/1`, `get/2` and `column/2`, in every form: the rule is the `:category` type's, not its encoding's. An atom other than `nil`, `true` and `false` is held as the string that spells it, in the list too, and those three stay themselves. So `[:ok, true, "warn"]` reads back `["ok", true, "warn"]` whichever form holds it.
- **Text is Arrow `utf8` only when it is valid UTF-8,** every string checked by itself (two halves of one character are each invalid, though their bytes together are not). A text column holding a binary that is not is Arrow `binary`, the same layout; a category column holding one is kept as its list.
- **A missing value is `nil`,** in every type. A packed column keeps a **validity bitmap** beside its buffers, so a gap stays a gap and reads back as `nil`, never as 0 (§3). A bitmap is **least-significant-bit first,** as Arrow numbers bits: value i is bit (i rem 8) of byte (i div 8), and the padding bits of the last byte are 0. A missing value's slot in a values buffer holds zeros, which Arrow leaves unspecified, and takes no bytes of a text column's data.
- **`new/1`** builds a table from `{name, type, values}` columns and reports every fault at once: a type not in the list (`{:enum, types}`), a value its type does not hold (`{[name, i], {:type, type}}`: a number column's non-number, a time column's non-time, a point column's non-point), a value that is not data, a function, a PID, a reference, a port or an improper list, which has no digest (`{[name, i], :not_data}`, §1.1.2), a column of another length than the first (`{:length, n}`), a name given twice (`:duplicate`), and an element of the list that is no `{name, type, values}` column, a row map among them (`{[i], {:type, :column_spec}}`, its index in the list; macaw_data#159). `new!/1` raises naming them.
- **Reading back:** `column/2` is a column's values in order. `rows/1` is the row view: one map per row keyed by every column name. `row/2` is one row, `nil` past the end. `rows_at/2` is many rows by index (macaw_data#205): `{:ok, rows}` in the order given, repeats kept, each the row `row/2` answers, `nil` past the end; an index that is no non-negative integer is `{[k], {:type, :non_neg_integer}}`, `k` its position, every fault at once, and indexes that are no proper list `{[], {:type, :indexes}}` ([00 §5](00-overview.md#data-errors)); `rows_at!/2` raises them. It gathers the rows once, so a row costs the same wherever it lies in its chunk; `row/2` reads a column a chunk holds as a list (a value no packed form of its type holds) from the chunk's start. `names/1`, `size/1` and `column_type/2` describe the table.
- **`slice/3`** is a run of rows as a table of the same columns. It keeps the chunks the run spans and where the run starts and ends in them (§1.1.1), copying nothing; a column read from it slices its packed buffers and shifts its bitmaps to start at the slice. A text column's offsets keep pointing into their chunk's data, and a dictionary column keeps its chunk's dictionary, as Arrow's slices do.
- **The packed columns live off the process heap:** a binary over 64 bytes is reference-counted, so a collection never copies it. A table's cost to its process is a constant number of words per chunk, never per row.
- **Chunked** (§1.1.1): every form above is a chunk's, so a zoned column's and a category column's dictionary are its chunk's.

```test:table-new
new/1 builds named typed columns and refuses an unknown type (:color among them), a value of the wrong type, a column of another length and a duplicate name, all at once, ordered by path
```

```test:table-packed
number and time columns are packed with a validity bitmap; a gap reads back nil, never 0
```

```test:table-points
for generated point columns (integer, float and mixed coordinates, signed zeros, gaps, a coordinate past int64), a point column is two number columns and a validity bitmap, or the list past int64, and reads back === as given; a slice, a gather and a join end to end read back the list form's points, an open chunk's join only where it is byte for byte the column packing every point gives; the canonical streams are the list form's, so every digest is the list form's
```

```test:table-points-cost
row/2 over a point column costs under 270 reductions at any row of an 8,192-row chunk, its digest under 120,000, and a 1,000-row drain into 7,000 held rows with a point window under 420,000 and beside a number window under 400,000: none walks a list
```

```test:table-terms
for generated term columns (atoms, strings, tuples at positions only a map key tells apart, lists, maps, a struct, color terms a host keeps, gaps), a term column is its distinct terms in first-appearance order, an int32 code per value and a validity bitmap under a tag of its own, and reads back === as given; a slice, a gather and a join end to end read back the list form's values, an open chunk's join byte for byte the column packing every value gives; the canonical streams are the list form's, so every digest is the list form's; a value that is not data is refused at its path; a :color column is refused, its values a :term column
```

```test:table-terms-cost
row/2 over a term column costs under 250 reductions at any row of an 8,192-row chunk, its digest under 190,000, and a 1,000-row drain into 7,000 held rows beside a number window under 480,000: none walks a list
```

```test:table-numbers
an integer column is int64 and a float column float64; a mixed column within ±2^53 reads back as given through the integral bitmap, one with 2^60 through the dense union, and 2^70 keeps the column a list
```

```test:table-times
an all-UTC column is a plain UTC timestamp; one named zone across a daylight-saving change has two zone entries; mixed zones, mixed precision, naive times and dates read back == as given, with no time-zone database; mixed kinds keep the list
```

```test:table-text
a text column is offsets and one data buffer, Arrow binary when a value is not valid UTF-8; a category column is codes and a dictionary, an atom and its string one code read back as the string, booleans beside names in side bitmaps, booleans and nil kept, a mixed-type or non-UTF-8 column a list whose atoms read back as strings, the same values reading back the same through either form
```

```test:table-arrow
validity bitmaps, int64 and float64 values, a text column's offsets and data, and a dictionary column's codes and dictionary equal fixtures written from the Arrow columnar format, byte for byte
```

```test:table-faithful
for generated columns of each type with gaps, new/1 and from/2 then rows/1 and column/2 read back values == to those given, categories as strings
```

```test:table-off-heap
a table of a million numbers costs its process the same number of words a chunk as one of a hundred thousand, never words a row, each chunk's column a reference-counted binary
```

```test:table-round-trip
for generated rows of numbers, floats, strings and times with gaps, rows to a table and back are the rows, and every column is the table's length
```

```test:table-slice
slice/3 is the rows from start, count of them, for generated tables, chunkings and bounds; row/2 is one row or nil; a slice shares its parent's chunks and their binaries
```

```test:table-rows-at
rows_at/2 is row/2 mapped over the same indexes, for generated tables of every column form, chunkings and slices, indexes in any order, repeated and past the end; an index that is no non-negative integer is its fault, every fault at once, and indexes that are no proper list are one fault; rows_at!/2 raises them
```

```test:table-rows-at-cost
1,000 indexes over a table of three chunks with a :term column read at most 80 reductions a row, where row/2 reads thousands
```

**Row lists are accepted at the edge.** `from/2` reads every shape data arrives in into a table:
- a list of row maps, a map or keyword list of equal-length columns, an `Nx.Tensor`, or anything implementing `Table.Reader` (Explorer's frames among them), through `rows/1`;
- columns are named by every key of every row, in term order, a row without the key missing there. Each row's keys are compared with the row's before it, and only a new shape's are added, so rows of one shape merge nothing;
- each column's type is the one `types:` gives, else the one `column_types/1` infers, else `:term`;
- a time column's values become `DateTime`s at the edge: a `Date` at midnight UTC, a `NaiveDateTime` as UTC, an ISO 8601 string parsed; a `DateTime` keeps its zone, and every value its precision. `new/1` takes `NaiveDateTime`s and `Date`s as themselves.

**A source of no shape `from/2` reads is a fault, never a raise** (00 §5). `Table.source/1` answers `:ok` or every fault: a list of row maps, of tuple rows, or a keyword list of columns, else `{[], {:type, :rows}}`; a map of columns each a list (or rank-1 tensor) of the first's length, else `{[name], {:length, n}}` or `{[name], {:type, :column}}`; a tensor of rank 1 or 2, else `{[], {:rank, rank}}`; and a table, a delivery or a `Table.Reader` source, any other term `{[], {:type, :source}}`. `from/2` answers its faults before it reads a row, and its options' too: `types:` that is no map is `{[:types], {:type, :map}}`, and an option it does not take is `{[key], :unknown_key}` (macaw_data#159). So does `rows/1` (macaw_data#130): `{:ok, rows}`, or these faults, and `rows!/1` raises them. `Delivery.new/2` checks a column map's lengths and a tensor's rank the same way, under `[:rows]` (§3).

```test:table-edge-source
source/1 accepts every shape from/2 reads and answers every fault of another, a list neither of row maps nor of tuple rows, a column map of unequal or non-list columns, a tensor of rank 3 and any other term; from/2 answers those faults instead of raising
```

The `table` package and Nx are optional dependencies: without them lists and column maps still work, and a struct source or a tensor raises `UndefinedFunctionError` where it is read.

```test:table-edge-names
from/2 names the columns by every key of every row, rows of differing shapes included, without merging a row map
```

```test:table-edge-rows-kept
for generated row shapes, from/2 and Delivery.table/2 answer a table of as many rows as rows/1 reads, or faults, never fewer: tuple rows and a tensor without names are {[], :unnamed}, and row maps with no key are as many rows of no column
```

```test:table-edge
from/2 reads rows, columns and a Table.Reader source, infers or takes the types, turns ISO strings, dates and naive times into DateTimes in a time column, makes a mixed column a term column, passes a table through, and refuses a value its given type does not hold
```

**The row helpers read any source,** as visualize's `Visualize.Data.Table` does (this is its port):
- `rows/1` of a list of rows is the list itself, uncopied; of a map or keyword list of equal-length columns, one map per row; of a rank-2 tensor, one tuple per row, of a rank-1 tensor its values; of a `Table.Reader` source, its rows keyed as the reader names its columns. Each is `{:ok, rows}`. A map whose values are not equal-length lists, a tensor of another rank, and a struct with no reader are `Table.source/1`'s faults, `{:error, faults}`, never a raise (macaw_data#130, #158). `rows!/1` answers the rows alone or raises `Macaw.Data.Error` with the faults;
- `named/2` names a tensor's columns, or tuple rows' elements, in order, or says why it can't (`{:width, n, size}`, `{:rank, rank}`), and passes any other source through;
- `unnamed?/1` is whether a source's rows have no names to read by: a tensor, or tuple rows (never a keyword list of columns);
- `get/2` reads a column from a row by either spelling of its name, and `key/2` is the key that spells it; no atom is made. **A present key costs one match** (macaw_data#294): `get/2` reads the name as it is given first and looks for the other spelling only on a miss, the remembered atom key, then a scan, as `key/2` finds it, so its answer is `key/2`'s key fetched. It is the read a frame loop makes for every channel of every item. **`nil` is no name** (macaw_data#307): a row's `nil` key, which `from/2` keeps, is held but is no column, and readers never name it. `get(row, nil)` and `key(row, nil)` are `nil`, no key, and the string `"nil"` finds no `nil` key. What a process read before never changes an answer. `accessor/1` is the function of a name, a function passed through;
- `column_types/1` suggests each column's type from its whole: all temporal is `:time`, all numbers `:number`, all strings `:text`, all `{x, y}` tuples of two numbers `:point` (any range, the pair a `:point` column packs, so `from/2` packs such a column as `:point`, macaw_data#298; a list `[x, y]` is no point), all atoms or booleans `:category`, a mixed or empty column left out, a column of color terms among them (a color is no type of data's, §1.7), which `from/2` packs as `:term`; `time_columns/1` names the temporal ones; `temporal?/1` is whether a value is a `DateTime`, `Date`, `NaiveDateTime` or an ISO 8601 string one of those parses. These are suggestions for a tool; a table's declared types are `column_type/2`'s. `column_types/1` and `time_columns/1` read their source through `rows/1`, so each answers `{:ok, value}`, a table's from its declared types, or a source `Table.source/1` refuses as its `{:error, faults}`, never a raise (macaw_data#161); `column_types!/1` and `time_columns!/1` answer the value alone or raise `Macaw.Data.Error` with the faults.

```test:table-inference-source
column_types/1 and time_columns/1 answer {:ok, value} for every source rows/1 reads, a table its declared types; a column map of unequal or non-list columns, a tensor of rank 3 and any other term are source/1's faults, and the ! twins raise exactly those faults as Macaw.Data.Error
```

```test:table-sources
rows/1 passes a list of rows through uncopied and tuple rows unchanged, reads column maps, keyword columns, tensors and rank-1 tensor columns, each {:ok, rows}; answers unequal columns, other ranks and a struct with no reader as source/1's faults, and rows!/1 raises them; named/2 names tensor columns and tuple rows or says why not; unnamed?/1 is true for a tensor and tuple rows, never columns
```

```test:table-row-helpers
get/2 reads a key by either spelling, the exact key first, a nil value being a value, and for generated rows of atom and string keys, both spellings, nil and true among them, and any names it answers as key/2's key fetched; key/2 answers the key that spells a name, nil for the name nil and never a row's nil key, in a fresh process and after other rows' reads; a present key costs at most 3.5 reductions a read and the other spelling at most 8 for a string name and 10 for an atom name, under pinned bounds; accessor/1 wraps a name and passes a function; a tuple row has no names
```

```test:table-inference
column_types/1 types a column by its whole, leaves a column of color terms out (from/2 packs it as :term), types one of number pairs :point (any range; from/2 packs it as :point and its rows come back equal) and one of strings :text, and leaves a mixed or empty one out, and a column of list pairs; time_columns/1 reads the whole column, nil a gap, names the union of every row's keys; temporal?/1 accepts the three structs and ISO 8601 strings only
```

#### 1.1.1 Chunks {#sources-table-chunks}

**A table is an ordered list of chunks** (macaw_data#9). A chunk is a run of rows of every column, each column packed by itself in §1.1's forms: Arrow's record batch, so one column across the chunks is Arrow's chunked array. A chunk is immutable. Its forms depend on its own values alone, so a column may be int64 in one chunk and float64 in the next, and a zoned or category column's dictionary is its chunk's.

- **A table views its chunks.** It holds each chunk with the run of that chunk's rows it reads, its first row and its count. `chunks/1` lists them, in order: every chunk the table references, and nothing else.
- **Canonical chunks.** `new/1` and `from/2` build them, and `compact/1` rewrites any table into them. Canonical chunks are aligned by row count, `chunk_rows/0` (8,192) rows each from the first row, the last shorter. A table with no rows has no chunks. The chunk size is not a setting: no caller chooses it.
- **Live windows cost the new data.** Nothing below copies a chunk's buffers:
  - **`append/2`** adds another table's chunks after the table's own. The two have the same names in the same order, each of the same type; another table is `{:error, {:columns, expected, given}}`, each a list of `{name, type}`.
  - **`trim/2`** drops the oldest rows: it drops every chunk wholly before the cut, and moves the first that remains to start at the cut. A dropped chunk is in no entry of `chunks/1`, so it is freed once nothing else references it.
  - **`slice/3`** keeps the chunks the run spans, cut at both ends. It pins only those chunks.
- **A trim's edge is made whole by a cut** (macaw_data#381). `apply/2` (§1.1.4) writes whole chunks, so a change to a table whose first view starts inside its chunk first writes that view as a chunk of its own, the same id (a table of no origin's named by its digest): each column's run is cut where it lies, as a withdrawal's kept runs are (§1.1.4), nothing decoded, and the chunk hashed once. It is byte for byte the chunk packing the view's rows builds, id and digest alike; a chunk with a delta or a cold base, and a column a cut repacks, is written from its rows. So a holding at its limit (§4), trimmed on every drain, costs each drain the cut and its hash, never its edge chunk's rows read and packed again.
- **The packed buffers are read per chunk:** `column/2` reads each view's slice of its chunk's column, in order.

```test:table-chunks
new/1 builds canonical chunks of chunk_rows/0 rows from the first, the last shorter, and none for no rows; chunks/1 lists each chunk with its first row and count; a column is packed per chunk, int64 in one chunk and float64 in the next, a dictionary per chunk, and reads back whole
```

```test:table-append-trim
appending and trimming give the contents a fresh build of the same rows would have, for generated rows, chunkings and cuts; append copies no chunk and refuses a table of other names or types; trim drops every chunk wholly before the cut, and a dropped chunk is in no entry of chunks/1
```

```test:trim-edge-cut
for generated chunks of every form (numbers of each form, text, binary, categories with and without booleans, UTC, mixed-precision, naive, zoned and date times, points, terms), with gaps, and views of them at every first row and count, the view cut from its chunk is byte for byte the chunk packing the view's rows builds, id and digest alike; a trimmed table, changed, makes its edge whole as packing its rows does; a run past the chunk, or of no row, is refused
```

```test:push-limit-drain-cost
each of 10 successive 1-row drains into an unordered holding of 50,000 rows at its limit, trimmed every drain, is under 200,000 reductions and within 120,000 of the same drain below the limit, measured on the Elixir path
```

#### 1.1.2 Identity is the contents {#sources-table-identity}

**A table's identity is its contents, not its layout** (macaw_data#9; an amendment to macaw#188 D5, recorded there): its names in order, each column's type, and each column's values in order as `column/2` reads them back. The same rows chunked two ways are one value.

- **`Table.t()` is opaque,** and `==` on the struct is not a table's equality: two equal tables may hold different chunks.
- **`equal?/2`** is whether two tables have the same contents. Values compare strictly, as the kernel's digest tells them apart, so `1` and `1.0` differ, and so do `0.0` and `-0.0`. **Two tables of whole hashed chunks laid out alike** compare their chunks' digests (below) and decode nothing. Each chunk must be read whole, carry no delta, and hold its columns in the table's order, and the two tables' chunks must hold the same counts of rows. Any other pair compares its columns. A derived source's change check (02 §8.2) is this.

```test:table-equal-digests
equal? by chunk digests agrees with comparing the columns, for tables chunked alike or not, and with the digests; equal? of two canonical tables of 50,000 rows reads their digests and decodes no column
```
- **`digest/1`** is the table's content digest: 64 lowercase hex characters, a SHA-256 over the table's **canonical form**. It is over the values, never the buffers: a dictionary built again in another order, a column held in another form, and another chunking all keep it. Two tables are `equal?/2` exactly when their digests are equal.
- **The canonical form.** Each value has one canonical form whatever storage holds it: a tag byte naming its kind, an 8-byte little-endian word, and bytes of its own.

  | Value | Tag | Word | Own bytes |
  |---|---|---|---|
  | `nil` | 0 | 0 | none |
  | an integer within int64 | 1 | the integer | none |
  | a float | 2 | its binary64 bits | none |
  | an integer beyond int64 | 3 | 0 | its kernel encoding |
  | a binary | 4 | its byte size | its bytes |
  | any other term | 7 | 0 | its kernel encoding |
  | a UTC `DateTime` | 8 | microseconds since the Unix epoch | its precision, one byte |
  | a `NaiveDateTime` | 9 | wall-clock microseconds since 1970-01-01 | its precision, one byte |
  | a `Date` | 10 | days since 1970-01-01 | none |
  | a `DateTime` in another zone | 11 | UTC microseconds since the Unix epoch | its precision, one byte, then the kernel encoding of `{time_zone, zone_abbr, utc_offset, std_offset}` |

  A time of a calendar other than ISO is "any other term". A column's canonical form is three streams over its values in order: the tags, the words, and the own bytes. The digest is the SHA-256 of a version byte (1), the kernel's encoding (`Macaw.Base.Encoding.digest/1`'s, its version byte aside) of `{"macaw.table", [{name, type}, …]}`, the row count as 64 bits big-endian, and then for each column in order the SHA-256 of each of its three streams. Each stream is hashed by itself, so where a chunk ends never reaches the digest. The packed forms lay their values out nearly so already (int64 and float64 values, UTC microseconds, a text column's bytes), so a chunk's digest costs about one pass over its buffers.
- **A table holds data.** A value that is not data (a function, a PID, a reference, a port, an improper list) has no digest, so `new/1` refuses it, `{[name, i], :not_data}`, whatever the column's type.
- **A chunk's digest** (`Table.Chunk.digest/1`) is its content digest as a one-chunk table of the table's names and types. It is computed once, when the chunk is built, and kept in the chunk. Reading it never hashes, and neither does slicing, trimming or appending.
- **`compact/1`** of two equal tables of one origin (§1.1.3) is the same struct (`==`), canonical chunks with the same digests. A table already canonical is returned as it is.
- **The kernel's digest of a table is of its contents** (macaw_data#220): `Table` and `Table.Chunk` implement `Macaw.Base.Digest` (macaw_data#216, #467), so `Encoding.digest/1` and `encode/1` of any term holding one (a map, a list, a step's identity, a cache key, a column's value) follow `equal?/2`, never the struct's fields.
  - **A table's canonical term** is `{"macaw.table", [{name, type}, …], digests}`: its header, and the content digests, each as a one-chunk table under that header, of its rows `chunk_rows/0` at a time from the first, the last run shorter. These are the digests a canonical table of the same rows keeps in its chunks, so the term is equal exactly when `equal?/2` holds. A table whose views are whole canonical chunks (each read whole, no delta, its columns in the table's order, every one but the last of `chunk_rows/0` rows) gives the digests its chunks keep: it hashes nothing and fetches no cold chunk. Any other layout hashes its rows a run at a time, at the cost of `digest/1`.
  - **A chunk's canonical term** is `{"macaw.table.chunk", [{name, type}, …], digest}`: its content digest, the one it keeps, else (a step's output) hashed as read. Its logical id is where it sits, not its contents, and is not in the term, as a table's origin is not in its.
  - The packed column forms are not structs and are never a caller's. Every other struct of this library holds its contents as its fields, a table inside one by the table's canonical term.
- **A table's own digest is `Table.digest/1`.** The kernel's encoding it uses is the family's own, `Macaw.Base.Encoding.encode/1`, with no copy of it here (macaw_data#218, #467), so a value no packed form holds, a struct among them as its canonical term (`Macaw.Base.Digest`), is in the bytes `Encoding.digest/1` hashes. A value `Table.new/2` accepts is one that encoding takes: a struct is judged by its canonical term, and one whose canonical term is not data is `{[name, i], :not_data}`. The form's version byte equals `Encoding.version/0`, so a new kernel encoding is a new version of this form.

```test:table-equal
for generated rows, the same rows chunked two ways are equal? with one digest, compact/1 of each is ==, and changing one value changes both
```

```test:table-kernel-digest
equal tables in every layout (chunked, compacted, sliced, a source's) give one Encoding.digest/1, and one changed value another; across chunk boundaries the canonical term is the digests a canonical table keeps; empty tables of other columns differ; a table nested in a map, a list, a tuple, a column or a step's identity gets one digest across layouts; canonical chunks hash nothing and fetch no cold chunk; a chunk's kernel digest is its contents', whatever its id or form
```

```test:table-data
new/1 refuses a value that is not data, a function, a PID, a reference, a port or an improper list, by its path, as not_data, in any chunk; every other value of a term column is held
```

```test:table-digest
digest/1 is the SHA-256 of the canonical form, the same for every form of the same values, each value a chunk of its own or all in one; the kernel's encoding it uses is the kernel's, byte for byte; a chunk's digest is its own as a one-chunk table; a dictionary built again in another order keeps it; 1 and 1.0 and 0.0 and -0.0 differ; reading a chunk's digest, slicing, trimming and appending hash nothing, and new/1 hashes each chunk once
```

#### 1.1.3 Chunk identity {#sources-table-chunk-identity}

**Every chunk has a logical id: where it sits, which never changes** (macaw_data#9 §2). A cache scopes its entries by it and evicts them when the chunk leaves its window. Beside it a chunk has a **version**, `Chunk.version/1`: its content digest (§1.1.2), or a step output's derivation digest.

- **A table built from rows** (`new/1`, `from/2`) is not a source's. It has no change stream for a stable id to follow, so a chunk's logical id is its content digest, and the caller names nothing.
- **A source's table** is built by `new/2` with `origin: %{source, resolution, window, span, offset}`: the source's name, the resolution its relation is held at (`served.resolution`, §4.3), its window field (or `nil`), its chunk span (`Source.Description.chunk_span/2`, or `nil`), and where the rows given start among the source's rows (0 by default). A chunk's logical id is `{source, resolution, slot}`, and every row of a chunk lies in its slot. The source and the resolution are data, since a combined chunk's id is the kernel's digest of its inputs' ids (§1.1.3): a function, a PID, a reference, a port or an improper list there is `{[:origin, key], :not_data}`.
  - **in event time,** when the origin has a window field and a span. The slot is the start of the span the rows lie in. Spans are laid from a fixed origin: the Unix epoch for a time (a `DateTime`'s UTC instant, a `NaiveDateTime`'s wall clock, a `Date` at midnight), 0 for a number. So a chunk is a window. Rows with no window value are the slot `nil`, after every other, as a push holds them (§4). The rows given are in the window field's order, `nil` last; others are `{[:origin, :window], {:unsorted, i}}`, at the first row out of order.
  - **by row count** otherwise. The slot is the position among the source's rows where the chunk's run of `chunk_rows/0` rows starts, a multiple of it. It is fixed when the chunk is built, so trimming the oldest rows never moves a later chunk's slot. **An origin that names a window field with no span is still ordered by it** (macaw_data#239): the rows given are in its order, `nil` last, and others are `{[:origin, :window], {:unsorted, i}}`, as in event time. A push whose description names no `chunk_span` and whose resolution gives none is such a source (§2.6).
  - **Resolution is in the id.** A relation at one resolution is another relation than the same source's at another (§4.3), so their chunks never share an id, a delta or a cache entry.
  - **`append/2` keeps the alignment.** The rows that fall in the last chunk's slot are written into it, a chunk of the same id with new contents and a new digest; later rows start new chunks. Appended rows lie at or after the last row's window value, else `{:error, {:unsorted, i}}`: a late row is a change, `Table.apply/2`'s (§2.6). A table of another origin is `{:error, {:origin, expected, given}}`.
  - **`compact/1` keeps the slots,** rebuilding a source's table on them.
  - The origin is not part of a table's contents: `equal?/2` and `digest/1` ignore it.
- **A held chunk has a routing version, `{id, write_seq}`** (macaw_data#377), beside its version: `write_seq` counts the drains that have changed the chunk since it was first held (`Push.write_seq/2`, §4), moving by one on each drain that changes it and never otherwise, so a reader routing changes compares a count, and the chunk's version stays its content's identity. It is the holder's, kept beside the holding and moved from the drain's changed chunks (`Push.changed/1`), not the chunk's: a chunk is a value, and two chunks of the same rows are the same chunk whatever was written to reach them. A chunk dropped has none; one held after starts at 1.
- **The span never depends on data seen at runtime,** so logical ids hold across a rebuild and a restart. `Source.Description.chunk_span/2` of a description and a resolution is the description's `chunk_span` when it declares one (§2.1). Else it is derived from the resolution to target `chunk_rows/0` rows a chunk: `chunk_rows/0` times a resolution of *r* seconds (a number, or `:second`, `:minute`, `:hour` or `:day`) over a time window field, a `Duration`; `chunk_rows/0` times *r*, in the field's units, over a number window field. A resolution it can't read (`nil`, another name, a name over a number field, a number too fine or too coarse for a span to hold: under a nanosecond a row over a time field, under `1.0e-280` of the field's units over a number one, over `1.0e280` of either) and a source with no time or number window field have no span, and their chunks are aligned by row count.
- **A step's output chunk** (macaw_data#9 §5) is built without hashing its contents, and `from_chunks/3` is a table of such chunks, each read whole or as a view `{chunk, first, count}` of a run of it, as a per-row step passes an input's chunk through or cuts it (spec/04 §1.4):
  - `Chunk.derive/3`, a per-row step's from the values it computed, and `Chunk.gather/5`, a per-row step's of the rows at given indexes of an input's view, every column's slots copied from its storage and nothing decoded: its logical id is `{input's logical id, step key}`, so caching continues along a chain of steps. **A gather is named at its view's first slot** (macaw_data#132, #145): its indexes count from the view's first row, so a view from slot 0 keeps the step key and any other's is `{step key, {:from, first}}`. Two gathers of one chunk then share an id and a version only where they read the same slots, and a view that moves (a window's edge chunk, cut a little later each frame) never meets another's cached part;
  - `Chunk.pick/5`, **a reduced chunk** (macaw_data#247): the rows of a run of one source chunk a budget's reducer kept (§2.4), every column's slots copied as a gather copies them. Its id is `{input's logical id, key}`, `key` `{:reduced, name, count}`, whatever rows it keeps, and its version the kernel's digest of `{[input's version], {key, slots}}`, `slots` the input's slots it holds. A reader reducing the same chunk by the same reducer at the same count meets the same id on every frame, and the same version wherever the kept rows did not move;
  - `Chunk.combine/3`, a global step's (a sort, a merge of several chunks): its logical id is `{:combined, digest}`, the kernel's digest of `{step key, [{logical id, version}, …]}` over its inputs, so a step after it still caches.
  - The **step key** is the step's name, its checked options and the context it reads as that context resolves for the chunk (spec/04). Keying on raw context would miss on every frame.
- **The derivation digest** is a step output's version: the kernel's digest of `{[version, …], step key}` over its inputs, never of its contents. It is valid because steps are pure and deterministic for their inputs and key. Every term a derivation digest or a combined id is over is one this library built from data (versions, ids, step keys), so it always has one: the kernel answers a term that is not data as a fault (macaw_data#216), and here that would be a defect, a named invariant. It is a **cache key only:** two derivations of equal results get different keys, which costs a miss and never gives a stale hit. A step output's content digest (`Chunk.digest/1`) is `nil` until it is persisted or compared: `compact/1` gives it one, and `equal?/2` and `digest/1` read its contents.

- **A table may know the column its rows are sorted by** (`sorted/1`): in ascending order, `nil` last, as a window field is held (§1.5). A source's table whose origin names a window field is sorted by it, in event time or by row count (macaw_data#239), and stays so through `apply/2` (an increment's rows are merged in that order, §1.1.4), `append/2`, `trim/2` and `compact/1`; a table built from rows, and a source's with no window field, is sorted by none; `from_chunks/3` takes `sorted:`, as a per-row step keeps its input's. **A function that changes a table's layout and keeps its rows' order keeps the column it is sorted by, with or without an origin** (macaw_data#260): `compact/1`, `slice/3`, `trim/2`, `warm/1`, the rows at ascending indexes a step or a reducer keeps (§2.4), and `append/2` of rows at or after its last. **The mark is never false** (macaw_data#261): an operation that adds rows a table of no origin keeps it only while they are in its order, and otherwise drops it, never refusing the rows (only an origin's window field promises an order, and there rows out of it are refused). `append/2` keeps it when the table's last row and `other`'s first are in order and `other` is sorted by the same column, by its mark or by its own rows; an empty side keeps the other's mark. `apply/2` keeps it when nothing is inserted (a retraction keeps any order), when the change's schema's window field is that column (its rows are merged in that order), or when the rows inserted, laid after the held ones, are in order from the last held row; under another window field they are placed by it, and the mark goes. Only the rows added and the held table's last are read, so the check costs the rows added, whatever the table holds. A step binary-searches only that column (spec/04 §4.3). Reading a step's columns, `Chunk.values/4` is one column of a run of a chunk, and `Chunk.at/3` one value, as read through the chunk's delta.

```test:table-sorted
a source's table whose origin names a window field is sorted by it, in event time and by row count, rows out of its order refused at the first, nil last; it stays sorted through apply/2 with late rows, append/2, trim/2 and compact/1; a table built from rows, or a source's with no window field, by none; from_chunks/3 keeps the sorted column given; for generated tables sorted by a column, a source's and a step's output, compact/1, slice/3, trim/2, warm/1, the rows at ascending indexes kept, an in-order append/2 (other marked or not) and apply/2 of in-order rows, of rows merged under a schema ordering by it and of nothing keep it; rows in any order appended or applied, with retractions, keep it only when still true, so the rows are in its order whenever a table names it and every reader that trusts it (the finished window, last, the ladder's extent, the window step) answers as on the same rows unmarked; the check reads only the rows added, its cost the same over 1k held rows as 50k under a pinned bound per row; it is not part of the contents
```

```test:table-chunk-ids
a table built from rows has its chunks' content digests as their ids; a source's chunks are {source, resolution, slot}, by span start in event time and by row offset otherwise, equal across a rebuild and to ids written out literally; trimming keeps every remaining chunk's id; appending writes into the last chunk's slot and starts new ones; rows out of window order, and an append of another origin, are refused
```

```test:table-resolution-ids
the same rows of one source held at two resolutions share no chunk id
```

```test:table-span
chunk_span/2 is the declared chunk_span, else chunk_rows times the resolution, a Duration over a time window field and a number over a number one, and nil for a resolution it can't read or no window field; a description refuses a chunk span of the wrong kind; tables of different rows at one span have their boundaries at the same span starts
```

```test:table-derivation
a per-row step's output chunk has the id {input id, step key}, and a global step's the digest of its key over its inputs' ids and versions; a derivation digest is the same across runs, and changes with an input's version or the key; a chain of steps hashes no output's contents, and compact/1 gives a step's output a content digest
```

```test:table-reduced-ids
a reduced chunk's id is {input id, key} whatever rows it keeps, and its version the digest of the input's version and the key over the slots it holds; for generated source tables and reducers, a reduced table's chunks are reduced chunks of its source chunks or views of them, a second reduction gives the same ids and versions, a changed source chunk keeps every reduced chunk's id and moves a version only where its kept slots or its source moved, and the rows are those kept before
```

```test:table-gather-slots
two views of one chunk at different first slots that keep the same rows counted from their first get different versions; for generated chunks, views and kept rows, two gathers under one step key that share an id and a version hold the same rows
```

#### 1.1.4 Settled chunks, open chunks and the delta {#sources-table-delta}

**A source's changes reach its table through `Table.apply/2`** (macaw_data#9 §3), the one seam between the changelog (§4) and the storage (§2.6). It is the continuous-aggregate model: what is settled is read through cached results, what is open is worked live, and `complete_until` (§4.4) is the line between them.

- **Settled and open.** A chunk is **settled** when its span lies wholly before the source's `complete_until`: its slot's end is at or before it. One at or after it is **open**, its results provisional. Settled means settled, not final: a change is still accepted. A chunk of rows with no window value, and every chunk of a table aligned by row count, is open: only a window is ever settled.
- **`Table.apply(table, change)`** applies one increment's changes, already judged for lateness, overlaps and conflicts (§4.2, §4.4), and answers `{table, faults, unheld}`. `change` is `%{insert, retract, replace, schema, settled, thinned}`: the rows inserted, the rows retracted, the range replacements (§4.2's `%{from, to, identities, rows}`), the source's schema (its identity and window field), the `complete_until` in force, and whether the holding is thinned. A row's keys name its columns by either spelling, a string or an atom (§1.1, `get/2`); an increment's are matched to the header once, each spelling to its column, the first column of a spelling winning (macaw_data#215). In §4.2's order:
  1. **Row retractions** are matched as §4.2 matches them, in the chunk of the slot the row's window value lies in, so a retraction reads one chunk. A retraction that is not held, held only at another window value, or that can't tell rows apart is §4.2's fault in `faults`, or counted in `unheld` against a thinned holding.
  2. **Range retractions:** everything held in each replaced range, limited to its identities.
  3. **Insertions:** each row goes to the chunk of its slot, kept in the window field's order. Rows of a slot that has no chunk start one, placed among the chunks in slot order. **Each row's window value is read once** (macaw_data#215): its instant keys both its slot and its place in the order, read from the increment's packed window column where packing computed it (one run of a time column in one kind), and each slot's term (a `DateTime` for a `DateTime`, a `NaiveDateTime` for a naive time or a date, a number for a number) is built once, from one of its rows. So a `DateTime` and a naive time at one instant are still two slots, and every slot, id and digest is the one reading each row's slot on its own gives.
- **A burst is packed once** (macaw_data#380). An increment's rows are packed a canonical run of `chunk_rows/0` rows at a time, as `Table.new/2` packs them, and every run is kept: each row's position is read from its run's packed window column, for a burst of several runs as for one, and a slot's group whose rows are a run of the burst in the window field's order has its columns cut from the packed runs where they lie (each run's part cut as a withdrawal's kept run is, two runs' parts joined as an open chunk's append joins them), so no row is packed twice and no row's slot is computed from its term. So are a table by row count's rows appended in the order they came: the run filling its last chunk and each new chunk's. Any other group is packed by itself; either way each chunk is byte for byte the one packing its rows builds.
- **Where each change lands:**
  - **in an open chunk,** directly: the chunk is written again with its new contents, the same id and a new digest. **Writing it again keeps what doesn't move** (macaw_data#204): only the increment's rows are sorted. The held rows up to the first one later than the increment's earliest, found by binary search over the window column's packed positions (a UTC, zoned, naive or date time column's instants, an int64 or float64 column's numbers), are kept as they lie; only the held rows after it are read, merged with the increment's (a held row first among equal values) and packed, and joined after the kept ones. Rows that start at or after the chunk's last row are so appended, nothing held read. A column is joined only where joining is exactly what packing every value gives: int64, float64, date, UTC and naive buffers of one form (a time's precision the one every present value shares), text or binary data of one form, a dictionary's codes (the kept rows' dictionary cut to the strings they hold), a point column's two coordinates each as its number form joins (macaw_data#234), a term column's codes (the kept rows' terms cut to those they hold, macaw_data#235); any other column, a chunk with a delta and a window column of another form are written from all its rows. Either way the chunk is byte for byte the one packing its rows in order builds, so its digest is the same. **Appending carries the digest on** (macaw_data#377): a chunk's digest is finished from each column's three stream contexts (§1.1.2), and a holder keeps those of the chunks it last appended to, as it keeps its identity index, handing them back with the next change (`Table.apply_tracked/3`'s `hashing`; `Push` does). An append to an open chunk whose digest they are hashes only the appended rows' streams, and a text column's held offsets are kept as they lie, only the appended ones moved; so a one-row increment costs its row, not the rows the open chunk holds. Contexts are used only for the chunk whose digest they finished, so ones kept past its next write are idle, never wrong, and at most 8 are kept. The digest is the same value either way;
  - **in a settled chunk, in its delta,** the chunk's base untouched: a retracted row in its **deleted set**, a range in its **predicate deletes** (the range intersected with the identities named, as Iceberg's equality deletes are), an inserted row in its **side chunk**. A predicate delete reads nothing, so it needs no fetch of a cold chunk;
  - **a chunk wholly inside an unrestricted replacement** (every identity, its whole span) is replaced outright: its slot holds exactly the replacement's rows, a new chunk with no delta;
  - **in a table with no window field, or aligned by row count,** directly: a retraction or replacement writes the chunks it changes again, and insertions are appended to the last chunk, filling its slot before starting new ones. **The rows filling it are joined after its held rows as they lie** (macaw_data#233), as an open chunk's appended rows are: packed by themselves and joined column by column where joining is exactly what packing every value gives, nothing held read; any other column (a list form among them) writes the chunk from all its rows. So the chunk is byte for byte the one packing its rows in order builds. With a window field (one with no span, such as a `:point` window or a number window at no resolution) the rows stay in its order: the last row held is read from the window column's last slot alone, and a row before it is placed in the first chunk whose last row comes after it, which is written again.
- **Read through the delta.** A settled chunk reads as its base without its deleted rows and the rows its predicates match, merged with its side chunk in the window field's order, base rows first among equal values and rows with no window value last. So the window field stays sorted and a binary search over it stays valid. A chunk's size and content digest are of the chunk as read, computed when its delta changes: a chunk's state is its base and its delta, both immutable, so a reader holding a table is never affected by a later change or compaction.
- **The read view is built once per state.** When a chunk's state is made (its delta changes, or a cold chunk is warmed), the chunk as read is packed once, its digest computed from it, and kept with the state beside its base and delta, with where each row read comes from (a base row or a side row). Every read of the state (`Chunk.values/4`, `Chunk.at/3`, a gather, a digest, a binary search's probes) reads that view, so no read applies the delta again. The base and the delta are kept: the base is what a cold tier holds, and with the delta it is what an inverse update reads (spec/04 §1.5). **`Chunk.base_version/1`** is the base's content digest, the version a cache held the base's parts under: the chunk's version when it has no delta, and kept across every change to its delta until compaction makes the read view the new base.
- **The read view is made without decoding the base** (macaw_data#376). A settled chunk's base is in its window field's order, so a range predicate's rows are a run of it, found by bisection over its window column's positions (a predicate naming identities keeps, of that run, the rows whose identity columns name one, read alone); the deleted and matched rows are taken out by gathering the kept runs where they lie, as a withdrawal's are; and the side rows, packed by themselves and sorted stably by the window field, are spliced in after every kept row not later than each, as `Chunk.placed/3` places late rows. So a write to a settled chunk costs its columns cut and spliced and the view's hash, not its rows read, matched and sorted. Where a form can't be cut or spliced exactly (a side row of another number form than the column, a category beside booleans), or a row has no window value, the view is packed from the rows as read; either way it is byte for byte the one packing them builds, its refs and digest alike.
- **Cold chunks.** A chunk's base may be held elsewhere (`Table.Chunk.cold/5`: its header, id, digest and size, and a function that fetches its base); the tier that holds chunks is its own proposal. A change that needs no read leaves a cold chunk unfetched: a predicate delete, or an insertion. Such a chunk's digest is then **pending** (`Chunk.digest/1` is `:pending`), and so is its size under a predicate delete. A pending digest is no chunk's version (`Chunk.version/1` is `nil`), so it never matches a cache key. `Table.warm/1` fetches each pending chunk once and computes its size and digest; every read of a table holding one warms it first.
- **Lazy compaction.** When a settled chunk's delta reaches a quarter of its base's rows by its effect (macaw_data#376: the base rows its deleted rows and predicates take out, and its side rows), `Table.apply/2` rewrites the chunk as read into a new base with no delta. **A warm chunk whose delta holds a predicate is compacted on write**, its read view, already made, becoming its base, so predicates never pile up across increments and the next replacement costs what the first did; a cold chunk keeps its predicates, unfetched. A chunk so compacted is read whole by a cache that held its base's part, there being no delta left to update it by. The ratio is fixed, not a setting. Compaction changes only the layout: the contents are equal, so it keeps the chunk's id, its content digest and every result cached under them, and it emits nothing.

```test:burst-once
for bursts of 8,193 to 12,000 rows, more than one canonical run, after 0 to 3,000 held rows, spanning 1, 2 and many slots in event time and by row count, in order and shuffled, with integer, float and gappy number columns beside text and category columns, every chunk apply/2 builds is byte for byte the reference's, its faults and unheld count the same
```

```test:burst-once-cost
a 10,000-row burst after 20,000 held rows is under 2,400,000 reductions in event time and 1,850,000 by row count, measured on the Elixir path
```

```test:table-settled
a chunk whose span ends at or before complete_until is settled and one at or after it open; with no complete_until, a chunk of rows with no window value and a table aligned by row count, every chunk is open
```

- **The change says which chunks it wrote** (macaw_data#378). `Table.apply_changed(table, change)` is `apply/2` answering `{table, faults, unheld, %{changed: changed, dropped: dropped}}` too: `changed` is each chunk left with rows whose `{id, version}` the table did not hold before, in the table's order, and `dropped` each id the table held that it no longer does. Each place a change writes, lays or drops a chunk records its id, with its version before, and the answer is resolved in the pass the apply makes over its chunks anyway, which now looks once at each chunk the change didn't write and passes it over: so the answer costs the chunks written, not the table's. A view made whole (§1.1.1) is a chunk written. `apply/2` answers as before.

```test:apply-changed
for generated holdings in slots of 1 to 5, settled and open, by row count and of no origin, trimmed or not, and changes of retractions, range replacements with and without identities, late rows and rows of new slots, apply_changed/2 answers apply/2's table, faults and unheld count, and changed and dropped are exactly the difference between the table's {id, version} chunks before and after, changed in the table's order; a change that doesn't pack, and an empty one, change nothing, and a chunk losing every row is dropped
```

```test:apply-changed-cost
answering what a one-row change wrote costs, beyond apply/2, under 200 reductions at 32 and at 1,000 chunks, within 100 of each other, measured on the Elixir path
```

```test:table-apply
apply/2 writes an open chunk's new contents and a settled chunk's delta, leaving its base; an insertion into a slot with no chunk starts one in slot order; a chunk wholly inside an unrestricted replacement is replaced outright; a table with no window field takes changes directly and appends insertions to its last chunk; retraction faults and unheld counts are §4.2's
```

```test:open-digest
for generated chunks of every form, with gaps, and sequences of appends, a chunk appended to with its digest's contexts carried on is byte for byte the chunk packing all its rows builds, digest included, and the one appending with none builds; for generated holdings and increments in order and late, a holder handing the contexts back, or contexts not the chunk's, builds every chunk apply/2 builds
```

```test:open-digest-cost
a one-row drain with 2,000, 4,000, 6,000 and 8,000 rows in the open chunk is under 10,000 reductions each, within 2,000 of each other, measured on the Elixir path
```

```test:table-open-write
for generated holdings and increments (in order, at the last row's value, late at any depth with ties at the split, with no window value, retractions, settled chunks, columns of every form, holdings lacking some columns, and values a column refuses), and for holdings aligned by row count (a number window with no span, a `:point` window, no window field, no origin; the last chunk with room for all, some or none of the rows), every chunk apply/2 answers is byte for byte the chunk writing it again from all its rows builds, and its faults and unheld counts are the same
```

```test:table-delta
for generated tables and changes to settled chunks, over about 40 seeds, reads through the delta equal the relation built directly from the rows, before and after compaction; the window field stays sorted; compaction keeps each chunk's id, digest and version
```

```test:table-insert-slots
for generated window values of every kind of time at several precisions, at one instant and around a slot's edges, a DateTime at the earliest instant one holds, integers, floats, integers and floats past 2^53 and none, under spans that are and aren't whole numbers, two values share a slot key exactly when their slots are the same term, and a time's key from its kind and position alone is its value's; and for generated holdings and increments of them out of order, into open, settled and new slots, every chunk apply/2 answers is the full rewrite's, byte for byte
```

```test:table-apply-keys
for generated increments whose rows spell the columns' names as strings or atoms, mixed in a row and across rows, with keys no column spells, and retractions of held rows spelled either way, every chunk apply/2 answers is the full rewrite's, byte for byte, its faults and unheld counts the same
```

```test:range-cut
for generated holdings in slots of 5, 10 and 25 and by row count, open, and one or two replacements of every reach (inside a chunk, straddling chunks, whole slots, empty ranges), with and without identities, every chunk apply/2 builds is byte for byte the reference's, faults and unheld counts alike
```

```test:range-cut-cost
a 100-row replacement into an open 8,192-row chunk is under 1,300,000 reductions, measured on the Elixir path
```

```test:table-predicate
a replacement over a settled chunk is a predicate delete that reads as its row form, and needs no fetch of a cold chunk
```

```test:settled-write
for generated settled chunks under window columns of every kind (int64, float64, UTC, naive, zoned and date times) beside number, text, category and term columns with gaps, and deltas of deleted rows, range predicates with and without identities and side rows, with_delta/2's read view, refs and digest are the row path's, every base row decoded, matched, merged with the side rows and packed
```

```test:settled-write-cost
one late row into a settled 8,192-row chunk is under 250,000 reductions and a 100-row replacement into it under 400,000, measured on the Elixir path
```

```test:settled-compaction
over generated sequences of range replacements, retractions and late rows into settled chunks, every chunk reads as the rows the changes leave, its digest the one packing them gives, and no chunk carries a predicate from one increment to the next
```

```test:settled-compaction-cost
the 10th of successive 100-row replacements into one settled 8,192-row chunk costs within 20,000 reductions of the 1st, measured on the Elixir path
```

```test:table-cold
a cold chunk under a predicate delete has a pending digest and size and no version, so it matches no cache key; warm/1 fetches it once and computes its digest, the one the same contents built warm have
```

```test:table-read-view
a chunk with a delta is read through its state's view, built once: reading its values, a value at a row and a gather, and a window step's binary search over it, apply the delta no more; its base version is its digest before the delta, kept across later changes to the delta, and its digest after compaction
```

- **Each chunk is written once an increment** (macaw_data#342), however many of its rows the increment withdraws, replaces or places. The rows its retractions match are withdrawn together once the last is matched: a retraction after another passes over the rows already withdrawn, and withdrawing rows leaves the others in their order, so it matches what it would in the chunk written after each. A settled chunk's deleted rows, predicate deletes and side rows are composed through every change of the increment into one delta, read into the chunk once; a delta that only deletes base rows reads as the base's other rows gathered where they lie. A text or binary column is gathered by its kept runs (macaw_data#382), each run's offsets moved in one pass and its data taken whole, never one slot at a time. A fixed-width column's kept runs are sliced and joined, any other's kept slots gathered. An open chunk's withdrawn rows are cut once, each column's kept slots gathered where they lie and taken to exactly what packing them gives (macaw_data#362): int64; float64, date and a bool category, and with no value left the int64, UTC or empty dictionary packing no value gives; text, and binary, which is text once every string left is valid UTF-8; UTC, naive and zoned times, their precision the one every value left shares, else a byte a slot, a zoned column's zones renumbered in the order the kept values first appear and UTC once only UTC is left; a dictionary, its codes renumbered so and its booleans kept while one is left, a bool column once only booleans are; a term column's terms renumbered so; a point's int64 and float64 coordinates as number columns; integral numbers, int64 or float64 once one kind is left; and a list packed again from its values as they lie. Only a number union (integers past a float's exactness beside floats) and a point whose coordinates mix integers and floats pack the rows left once. Late rows of a table aligned by row count are placed together, each chunk taking its own once, as side rows (below). **A drain finds each chunk by its place** (macaw_data#366), never by walking the chunk list for each row. **It visits only the chunks it writes** (macaw_data#407). A change holds the table's views by place, as a tuple. It reads, writes, lays and drops a chunk at a place with the runtime's tuple operations, and it finishes (compaction, what it wrote) by visiting only the places written, so the chunks it doesn't write are never walked. A source's table in event time lays its chunks in their slots' order, so the chunk of a slot, the place for a new slot's chunk and the chunks a bounded range reaches are each found by bisecting the places by slot. A late row of a table in its window field's order finds its chunk by bisecting the chunks' ascending last keys, each read as the bisection asks for it, and a retraction through the identity index finds its chunk by bisecting the rows the chunks start at. Each slot or id looked up is bisected once a drain. New slots' chunks are each laid before the first chunk of a later slot, as inserting them one at a time does. Number slots past 2^50 over the span (spans past 2^40) may lie out of their rows' order: past a float's precision a value is its own slot's start, beside integers' exact slots, so one slot can be laid in two chunks apart. Around such a slot the chunks' slots are read once a change and every chunk is visited when it finishes, as before. A table that is not a source's, or that comes with views to make whole, is visited whole too: a table of no origin names its chunks by their digests, which two chunks may share. A slice cuts from the nearer end of the table, so a slice near its end walks only the views after its start, and one to its end shares the views wholly inside it. 1,000 retractions into the first 10 of 1,000 chunks in slots cost 590,594 reductions on the Elixir path, against 538,837 into a holding of 10 (9,591,066 walking every chunk a retraction), and 1,000 through the index into the first 10 of 100 chunks by row count 1,695,841, against 1,693,591 at 10 (2,811,973). Every chunk, id and digest is the one changing it a row at a time builds. Withdrawing 1,000 rows from a settled 8,192-row chunk costs 1,623,878 reductions (907,328,719 a row at a time), from an open one with a text column 1,567,868 (859,967,627), and placing 1,000 late rows 1,450,125 (1,142,177,868).

```test:table-compaction
compaction happens when a delta reaches a quarter of its base, keeps the id, the digest and the version, and leaves the contents equal; applying a change sends no message
```

```test:chunk-once
for generated holdings in slots and by row count, settled and open, with columns of every form (text, a dictionary with and without booleans, UTC, date and naive times, terms, points, numbers), changes of many retractions, replacements and insertions build every chunk byte for byte as the reference writing a chunk a row at a time does, with its faults and unheld count; withdrawing many rows of an open chunk cuts its text and dictionary where they lie, the chunk the one packing the rows left builds
```

```test:drain-by-place
for generated holdings of many chunks in slots of 1 to 5, settled and open, with retractions of held rows, identities alone and identities never held, late rows and rows of new slots, and a holding of three chunks by row count with late rows into each, ties with each chunk's last row among them, and retractions in each, Table.apply/2 and apply_indexed/3 build every chunk byte for byte as the reference does, with its faults and unheld count, and the index kept is the one built from the rows held
```

```test:drain-by-place-cost
1,000 retractions and 1,000 late rows into a holding's first 10 chunks cost within 100,000 reductions at 10 and 1,000 chunks in slots, and within 50,000 at 10 and 100 chunks by row count, the retractions through the identity index, whose lookups bisect its keys, measured on the Elixir path
```

```test:drain-chunk-term
for generated changelogs over holdings of 3 to 130 chunks in number slots (slots past a float's precision among them, one slot laid in two chunks apart), of times with naive and UTC rows naming one instant, and of four chunks by row count with the identity index, settled and open, with insertions in order, late and into new slots, retractions held and not and range replacements applied one after another, every view, the size, next position, faults, unheld count and index, and each change's changed, dropped, before and kept digests are those of the path before macaw_data#407, which walks every chunk; and a slice of a table, or of a slice, is the views a walk from the first view cuts
```

```test:gather-runs
for generated text and binary columns with gaps, empty strings and invalid UTF-8, and kept slots of every shape, gathering by runs is byte for byte gathering the runs' slots, and the chunk without the other rows is the one packing the rows left builds
```

```test:gather-runs-cost
100 retractions about 3 into each of 30 open 8,192-row chunks with a text column are under 3,200,000 reductions, measured on the Elixir path
```

```test:chunk-cut-forms
for generated open chunks of every form a cut used to pack again (zoned and mixed-precision UTC and naive times, binary beside valid text, points of integers and of floats, terms, a list of times of several kinds, a category beside booleans, integers), alone and mixed, with gaps, and cuts at the start, the middle, the end and scattered, the cut gathers every column and is the chunk packing the rows left builds, id and digest alike
```

```test:chunk-cut-forms-cost
withdrawing 1,000 rows from an open 8,192-row chunk costs, beyond the same cut of an int64 column, under 400,000 reductions with a zoned column, 600,000 with UTC of mixed precision, 750,000 with naive so, 300,000 with binary, 650,000 with a point, 350,000 with a term column, 4,700,000 with a list, 500,000 with a category beside booleans and 350,000 with integral numbers, measured on the Elixir path
```

```test:chunk-once-cost
withdrawing one row from a settled 8,192-row chunk is under 300,000 reductions and from an open one with a text column under 250,000; withdrawing 1,000 from either, and placing 100 and 1,000 late rows in a chunk aligned by row count, is under 2,500,000 reductions and 3,000,000 words
```

- **A late row costs its own placement** (macaw_data#356). A late row of a source's table aligned by row count under the window field its origin names goes into its chunk as a side row of the chunk's delta, its base neither read, sorted nor packed again. Such a table's rows are in that field's order (§1.5; `Table.new/2` refuses rows that are not), so a late row leaves its chunk's last row as it is, and each late row's chunk is found from the chunks' last rows alone. It reads where it goes: after every row of the chunk not later than it, so a held row comes first among equal values and late rows in the order they came, the order sorting the chunk's rows and then the late ones stably gives. A table whose window field only its schema names, whose rows need not be in its order, is sorted as its chunk is written again, as before. Its place is found by binary search over the window column as read, a missing value after every value, and the late rows are packed by themselves and spliced into each column as read where they go: int64, float64, date, text and binary of one form; UTC and naive where every present value shares a precision; a dictionary with no booleans beside it and a term column's terms, their codes renumbered in first-appearance order. The chunk as read, its digest computed once (§1.1.2), is so byte for byte the chunk writing it again from all its rows builds, and its delta reads from its base as it does (§1.1.4). Any other column, or a chunk whose delta deletes or replaces rows, is written again from all its rows. The side rows are merged into the base when they reach a quarter of it, as a settled chunk's delta is compacted, and when the chunk is next written otherwise (a row appended after them, a retraction cut from it), which reads as it does, so a merge costs nothing. A combining step updates its part of such a chunk from its base's part (spec/04 §1.5). One late row in an 8,192-row chunk with a text column costs 81,453 reductions, where writing the chunk again cost 1,081,508 (reading it 393,459, sorting 147,623, packing 428,028, hashing 69,355); it costs 31 more than one row appended in order to the same chunk, at 1,000 rows and at 8,000, the binary search and the side row's place, both growing with the chunk only by its hash and its columns joined once.

```test:late-row-cost
one late row placed in a chunk aligned by row count, and a second in the chunk holding the first as a side row, costs within 1,000 reductions and 1.25 a held row (the text offsets its splice moves, which an in-order append keeps as they lie, macaw_data#377) of one row appended in order to the same chunk, at 1,000 and at 8,000 rows; one late row in an 8,192-row chunk with a text column is under 150,000 reductions and 60,000 words, measured on the Elixir path
```

```test:late-row-stream
for generated holdings aligned by row count and streams of rows late at any depth, with ties, with no window value and in order, over columns of every form (text, a dictionary with and without booleans, UTC and date times, terms, numbers), applying the stream one row an increment, in batches or all at once gives every chunk byte for byte as read, its id and digest alike, and each increment of one row is the reference's writing the chunk again whole; late rows stay side rows of the chunk's delta until they reach a quarter of its base, or the chunk is next written otherwise
```

#### 1.1.5 Reading a column {#sources-table-read}

**Reading costs the slots, not the bits** (macaw_data#41). A column none of whose values is missing is read without expanding its validity bitmap (§1.1): the bitmap's bytes are checked once, then its values buffer is decoded as it lies. A slice's bitmap is cut as one little-endian integer, shifted down to its first bit and masked, never a bit at a time. A gather takes a bitmap whose bits are all set as all set, reading none of them, and a step's run of a chunk (`Table.Chunk.gather/5`, `reshape/7`) is gathered from the chunk's own storage at the run's offset, never sliced first. Each reads back exactly what reading bit by bit does, so no result and no digest changes.

**A chunk's run is read by two public readers of a `:time` column** (macaw_data#149), for host code that places rows by time without decoding them (visualize's board placement and viewport cut):
- **`Table.Chunk.instants(chunk, name, first, count)`** answers the run's instants in order, `Source.Order.instant/1` of each value (integer Unix microseconds on one scale, a `NaiveDateTime` by its wall clock, a `Date` at its midnight, §2.3), `nil` where one is missing. A packed form's buffer is read as it lies, no time made; the general form, value by value.
- **`Table.Chunk.time_kind(chunk, name, first, count)`** answers the kind of time the run holds from its storage form alone, nothing decoded. A chunk's column is one form, so a run's kind is its chunk's: UTC and zoned storage are `DateTime`, whose instants order alike; naive storage is `NaiveDateTime`; date storage is `Date`; the general form, which holds times of more than one kind, is `:mixed`. A column with no value present packs as `DateTime` (§1.1) and is that. A column the chunk does not hold, or one not `:time`, is `nil`.

`Derived.Columns.time_kind/2` answers it of a whole table ([02 §2.2](02-derived.md#derived-input-windows)). These readers answer from the storage forms, whose layout §1.1.6 makes public: the packed readers there hand the buffers themselves to a consumer that matches them.

```test:table-time-kind
each storage form gives its kind per chunk run, UTC and zoned DateTime, naive NaiveDateTime, date Date, a chunk of two kinds mixed, a run its chunk's kind whatever its bounds, a column not held or not of times nil; a column with no value is DateTime and a chunk with none takes no part in a table's kind; the kind is read without decoding a value (no Column.values/2, Order.instant/1 or Table.column/2 call) at a cost of chunks, not rows; Chunk.instants/4 reads a run's instants, every kind on one scale
```

```test:table-read-cost
for generated columns of every packed form, with gaps and without, a column's values, slices and gathers read back as reading bit by bit does, and a run of a chunk gathers as its slice does; an all-valid float column reads at most two reductions a row and a constant, expanding no bitmap
```

#### 1.1.6 Packed columns {#sources-table-packed}

**A column is read where it lies** (macaw_data#317, #318). `column/2` decodes every chunk into a list of terms, which costs a term and a list cell a value on every read. The packed readers read the chunks' own buffers instead, so data stays columnar and uncopied from a source to a consumer's pixels. Each takes a column by name and answers `nil` for a name the table does not have, as `column/2` does. A chunk with a delta or a cold base is materialized first, as `column/2` reads it (§1.1.4).

- **`packed(table, name)`** answers one *piece* per chunk the table reads, in order. A piece is `{encoding, offset, count}`: the chunk's own encoding of the column (the table below), whose buffers are the chunk's binaries, never copied, and the run the table reads, the slots `offset` to `offset + count - 1` of every buffer, as Arrow reads an array's offset and length.
- **`window(table, name, first, count)`** answers rows `first` to `first + count - 1` as pieces, `{:ok, pieces}`, a run past the end cut there as `slice/3` cuts it, and `{:ok, nil}` for a name the table does not have. **Every buffer is a sub-binary of its chunk's**, cut with `binary_part/3`, so it shares the chunk's bytes. A bitmap can only be cut at a byte, so a piece is cut at the slot that starts the byte its first row's bit lies in: every buffer from that slot, and the piece's offset, 0 to 7, says where the run starts in all of them alike. No bit is shifted and no bitmap is built. A text column's data, a category's dictionary, a union's children, a zoned column's zones and a term column's terms are kept whole, since offsets and codes point into them. A list form's piece is its list from the same slot. A `first` or a `count` that is no non-negative integer is `{[:first], {:type, :non_neg_integer}}` or `{[:count], {:type, :non_neg_integer}}`, both at once ([00 §5](00-overview.md#data-errors)). `window!/4` answers the pieces alone or raises them.
- **`fold_column(table, name, acc, fun)`** calls `fun.(value, acc)` over the column's values in row order, `nil` where one is missing. Each value is read from its buffers by binary pattern matching, and it is the one `column/2` reads at its row. No list is built: beyond the values' own terms, it allocates a constant number of words a chunk, never a word a row. An integer in int64 is an immediate term and costs none. A float is two words on the heap wherever it is read. For a name the table does not have it answers `nil` and never calls `fun`.
- **`extent(table, name)`** is `{least, greatest}` of the present values, each the first of its equals in row order. A `:number` column is compared by number and a `:time` column by instant (`Source.Order.instant/1`), the values as `column/2` reads them. A `:point` column answers the corners of its points' box, `{{least x, least y}, {greatest x, greatest y}}`. An int64, float64, time or date buffer is scanned as it lies, and only the two values answered are decoded. A column with no value present, or one of another type, is `nil`.
- **`count_valid(table, name)`** is how many values are present. It counts the validity bits a byte at a time, the end bytes masked. A form that keeps no bitmap (a union, a list) is read value by value.

**The encoding table.** It is stable within 0.x: a consumer such as macaw_frame matches binaries against it, and a change to it is a breaking change. Every buffer is little-endian. Every bitmap is least-significant-bit first (value i is bit (i rem 8) of byte (i div 8), padding bits 0), a set bit meaning present. A missing value's slot holds zeros and takes no bytes of a text column's data. A slot of one of these buffers is its width: 8 bytes for int64, float64 and microseconds, 4 for int32 codes, offsets and days, 1 for a union's type ids and a precision byte, 1 bit for a bitmap.

| Encoding | Type | Buffers, in order | Value i, where present | Missing |
|---|---|---|---|---|
| `{:int64, data, validity}` | `:number` | `data`: int64 per slot | `data[i]` | validity bit 0 |
| `{:float64, data, validity}` | `:number` | `data`: float64 per slot | `data[i]` | validity bit 0 |
| `{:integral, data, validity, integral}` | `:number` | `data`: float64 per slot; `integral`: a bitmap, set where the value was an integer | `trunc(data[i])` where integral, else `data[i]` | validity bit 0 |
| `{:union, types, offsets, {ints, ints_validity}, floats}` | `:number` | `types`: int8 per slot, 0 int64, 1 float64; `offsets`: int32 per slot into that child; `ints`: int64 per child slot and its bitmap; `floats`: float64 per child slot | the child's slot at `offsets[i]` | an int64 slot whose child bit is 0: a union has no bitmap of its own |
| `{:utc, us, validity, precision}` | `:time` | `us`: int64 microseconds since the Unix epoch, UTC; `precision`: an integer 0..6 for every value, or a binary of one byte a slot | the `DateTime` in `Etc/UTC` at its precision | validity bit 0 |
| `{:zoned, us, validity, precision, zones, codes}` | `:time` | `us` and `precision` as `:utc`; `codes`: int32 per slot into `zones`, a tuple of `{time_zone, zone_abbr, utc_offset, std_offset}` in first-appearance order | the instant `us[i]` in zone `elem(zones, codes[i])` | validity bit 0, code 0 |
| `{:naive, us, validity, precision}` | `:time` | `us`: int64 wall-clock microseconds since 1970-01-01 00:00:00; `precision` as `:utc` | the `NaiveDateTime` | validity bit 0 |
| `{:date, days, validity}` | `:time` | `days`: int32 days since 1970-01-01 | the `Date` | validity bit 0 |
| `{:text, offsets, data, validity}` | `:text` | `offsets`: n + 1 int32 offsets into `data`, absolute, so a cut keeps them; `data`: the strings' bytes, valid UTF-8 | `data` from `offsets[i]` to `offsets[i + 1]` | validity bit 0, an empty run |
| `{:binary, offsets, data, validity}` | `:text` | as `:text`, a string not valid UTF-8 among them | as `:text` | as `:text` |
| `{:dictionary, codes, validity, {offsets, data}, booleans}` | `:category` | `codes`: int32 per slot into the dictionary, a `:text` column's offsets and data of the distinct strings in first-appearance order; `booleans`: `nil`, or `{kinds, values}`, two bitmaps, set where the slot holds a boolean and where that boolean is `true` | where `kinds` is set, the boolean `values` spells; else the dictionary's string at `codes[i]` | validity bit 0 |
| `{:bool, values, validity}` | `:category` | `values`: a bitmap, set for `true` | the boolean | validity bit 0 |
| `{:point, xs, ys, validity}` | `:point` | `xs`, `ys`: two `:number` encodings above, the x and the y coordinates, each its own form; `validity`: the points' own bitmap | `{x, y}`, each coordinate as its encoding reads it at slot i | validity bit 0, missing in both coordinates |
| `{:terms, codes, validity, terms}` | `:term` | `codes`: int32 per slot into `terms`, a tuple of the distinct terms in first-appearance order | `elem(terms, codes[i])`, the very term given | validity bit 0, code 0 |
| `{:list, values}` | any but `:term` | `values`: the list of values no packed form of the type holds, a category's atom as its string | `Enum.at(values, i)` | `nil` |

A form is a chunk's, so one column may be int64 in one piece and float64 in the next, and a dictionary, a zoned column's zones and a term column's terms are each a piece's own.

**The library's own readers read a column where it lies too** (macaw_data#343), each answering what reading every value answered. Finishing groups a table's series (§2.4) by its category columns' dictionary codes, each chunk's codes grouped and named by its dictionary once, a bool column by its bits and a text column by its offsets, each string a slice of its data keyed by its content (macaw_data#363), so no category form is decoded to group it; and a budget over rows reduces each series with its readings packed as a number column, as a table's are read, a column of terms only where a reading is not a number, so the reducer faults on it as before. Grouping 100,000 rows by a text category costs 530,141 reductions on the Elixir path (1,117,706 decoding it), by a bool one 599,793 words (2,633,115), and a budget of 2,000 over them given as rows 15,536,818 reductions (18,145,119). A push reads its held window's ends (§4) from the window column's `extent/2`, whose int64, int32 and float64 loops test no validity bit in a run with every slot present. A combined source (§10.2) bisects a table part sorted by its time column, in a form the bounds compare with as it lies, to the one run it keeps, and folds any other part's times with `fold_column/4`. A static source (§10.4) checks an identity column by `count_valid/2`. `Table.equal?/2` tells two tables apart by their chunks' content digests, a chunk with a delta by the digest of what it reads, and two tables whose views read the same runs of chunks of one digest each are equal without reading more. A replacement's identities (§4.2) are a set, so a row's test is one lookup. On 100,000 rows, a budget of 2,000 over 50 hosts costs 9,204,390 reductions on the Elixir path (10,892,707 before) and 7,711,179 with the native kernels (9,399,246); the first drain after a snapshot 233,546 reductions and 3,880 words (608,335 and 818,166); a combined fetch over a sorted part 5,634 and 3,675 (10,321,738 and 4,235,434); a static source's check 13,351 and 645 (502,437 and 418,985); and `equal?/2` of two tables a delta apart 156 and 154 (53,733 and 74,878).

```test:packed-readers
for generated series with string, boolean, integer and missing categories over one and two category fields, chunked anyhow, a budget over the table keeps the rows the same budget over its rows keeps; for generated holdings with deltas of replacements, equal?/2 is the strict comparison of the columns and agrees with digest/1; for generated parts of times with gaps, a combined source over a table part, sorted or not, answers what it answers over the part as rows
```

```test:finish-groups
for generated bool, text, dictionary and boolean-beside-string categories, one to three fields, with gaps, chunked anyhow and viewed from inside a chunk, the groups are those grouping the decoded values gives, in the same order, and no value is decoded (no Column.values/2 call); a budget over generated rows with such a category keeps the rows the same budget over their table keeps, with the same served facts
```

```test:finish-groups-cost
grouping 100,000 rows by a text category of 50 values is under 800,000 reductions and by a bool category under 1,200,000 words; finishing them by the text category to a budget of 2,000 is under 9,300,000 reductions, and given as rows under 16,800,000 reductions and 15,000,000 words, measured on the Elixir path
```

```test:packed-readers-cost
on 100,000 rows, a budget of 2,000 over 50 hosts finishes in under 10,000,000 reductions on the Elixir path and, where the kernels are loaded, under 8,500,000 with them; equal?/2 of two tables a settled chunk's delta apart is under 1,000 reductions and words; the first drain after a snapshot is under 300,000 reductions and 10,000 words; a combined fetch over a sorted part is under 20,000 of each; a static source's identity check is under 20,000 reductions and 5,000 words; a replacement of 1,000 identities over a settled 8,192-row chunk is under 900,000 reductions
```

```test:table-packed-read
for generated tables of every type and form with gaps, several chunks, views cut inside them and a chunk with a delta or a cold base, fold_column/4 reads column/2's values in order, every piece of packed/2 and window/4 folds to its run of them, window/4 to the slice of column/2 with each offset 0 to 7, count_valid/2 counts the present values and extent/2 is the first least and greatest; a name the table does not have is nil to every reader, a range that is no pair of non-negative integers its faults at once, and a run past the end is cut there
```

```test:table-packed-share
packed/2 is each chunk's own encoding, and every buffer of a window over two chunks of every form is a sub-binary of its chunk's, its :binary.referenced_byte_size/1 the parent's, the offset where the run starts in its first byte
```

```test:table-packed-encodings
every encoding of the table, int64, float64, integral, union, the list past int64, UTC at a uniform and a mixed precision, zoned, naive, date, text, binary, a dictionary with and without booleans, bool, point and terms, lies in its buffers byte for byte as the table says
```

```test:table-packed-cost
fold_column/4 over 100,000 int64 values allocates under 2,000 words, its words growing with the chunks and not the rows, over float64 values two words a value more, each float's own, and under 4 reductions a value (7 with gaps), where column/2 allocates words a row; extent/2 over int64 and count_valid/2 allocate under 2,000 and 1,000 words, count_valid/2 under 20,000 reductions
```

### 1.2 The schema {#sources-schema}

**`Macaw.Data.Schema` is a source's schema:** what each of its fields means, whoever draws it, and never how it is drawn. It is `%Macaw.Data.Schema{fields, version, identity}`:
- `fields` maps a field name to its **description**, a map of the keys below. `new/1` takes a name as an atom or a string, as the source's rows spell it, and the struct holds it as its string, as it holds every state and role (§1.10);
- `version` is the schema's version (§1.10);
- `identity` is the declared identity fields of `identity/1` (§1.4), derived by `new/1` so a row's identity is read without walking the fields again; a struct assembled by hand may leave it `nil`, and `identity/1` derives it then.

`Macaw.Data.Schema.new/1` is the only constructor. It takes the map of descriptions, checks it, and returns `{:ok, schema}` or `{:error, faults}` with every fault found, each `{path, reason}` from the schema to the value (`[:latency, :unit]`), ordered by path (§1.8). `new!/1` returns the schema or raises `Macaw.Data.Error` with every fault formatted by `format_error/1`. It is ported from visualize's `Visualize.Data.Schema` (its spec/08 §10.1).

| Key | Value | For a field of type | Meaning |
|---|---|---|---|
| `type` | `:time`, `:number`, `:category`, `:text`, `:point` or `:term` | required, every field | what the column is. A `:time` field holds **instants** (`DateTime`, `NaiveDateTime` or `Date` values, or ISO 8601 strings), never numbers: a count of ticks or a sequence number is `:number`. A `:point` field holds **geographic positions**, `{longitude, latitude}`. A `:term` field holds any value, carried as given and never judged: a color a host keeps is one (§1.7) |
| `unit` | a UCUM code | `:number` | the unit the values are in, a code `Macaw.Units.Unit.parse/1` reads ([03 §1](03-units.md#units-codes)) |
| `quantity` | one of `Macaw.Units.Quantity.all/0` | `:number` | what the unit measures ([03 §8](03-units.md#quantities)) |
| `label` | a string | every type | the field's name for a person: `"Request time"` |
| `order` | a non-empty list of distinct states: strings, atoms or numbers | `:category` | the states in their order, first to last |
| `status` | a map from a state to a role | `:category` | what each state means: `%{"ok" => :good, "warn" => :warning}` |
| `polarity` | `:higher_is_better`, `:lower_is_better` or `:neutral` | `:number` | which way the values are better; `:neutral` reads the distance from `target` either way |
| `target` | a number | `:number` | the value the field is measured against |
| `continuity` | a positive number | every type | the longest gap between two readings that is still one run, along the window field: seconds for a `:time` one, the field's own units for a `:number` one |
| `window` | a boolean | `:time`, `:number` or `:point` | `true`: the field a window is over (§1.5); `false`: not the window field, though it is the only `:time` field |
| `metric_kind` | `:gauge`, `:counter` or `:rate` | `:number` | how the values were measured, which refines what the quantity's additivity allows ([03 §10](03-units.md#quantities-additivity)) |
| `bounds` | `[min, max]`, each a number or `nil`, `min` below `max` when both are given | `:number` | where the values physically lie: a display hint overriding the quantity's, never validation |
| `identity` | a boolean | `:category`, `:text` or `:number` | `true`: the field's value names a thing (§1.4) |
| `values` | a non-empty list of values or value entries, distinct by value | `:category` | **every** value the field takes, a closed set (§1.3) |

`attributes/0` is the fourteen keys in that order. `entry_keys/0` is a value entry's two keys, `value` and `name` (§1.3): metresis reads it to encode schemas (visualize#879), so it is public. `fetch/2` reads a field's description by either spelling of its name (§1.1), `{:ok, description}` or `:error`; `fetch/3` reads one attribute of it.

**What a reader builds a schema from is public** (macaw_data#453), so a reader of a document, macaw's included, needs no hidden function:
- `spell/1` is a name, a state, a role or a word by its spelling, as `new/1` holds it: an atom as its string, anything else, `true`, `false` and `nil` included, as it is;
- `vocabularies/0` is each closed vocabulary of a description by its key, `type`, `polarity` and `metric_kind`, so a reader reads a word through its vocabulary's table and makes no atom from a document (§1.11); `words/0` is all of them together.

```test:schema-reader-api
spell/1 answers an atom as its string and any other value, true, false and nil included, as it is, and is how new/1 holds names and states; vocabularies/0 has the three keys, type's words are the table's types, every word of each is taken by new/1, and words/0 is all of them
```

```test:schema-new
new/1 takes every key with a value it takes, the fourteen keys are attributes/0, type is required and one of the six types, and a key a field's type does not take is refused
```

```test:schema-point
a :point field takes a label, continuity and window, and a unit, an order or identity is refused on it
```

```test:schema-fetch
fetch/2 and fetch/3 read a field and an attribute by either spelling of its name, never making an atom
```

### 1.3 Value entries {#sources-schema-values}

A declared value may say more than that it exists, as a map in place of the bare value: `%{value: v, name: "Display"}`.
- **The keys.** `value` is required and is a value as a bare one is: a string, an atom other than `nil`, `true` and `false`, or a number. `name`, optional, is a string, the value's display name: language, what a person reads of the value, not drawing. No other key is an entry's, and a color key on one is `{:color_key, key}`, as on a description (§1.7).
- **Distinct by value.** The entries' values, bare and map alike, are distinct: `["ok", %{value: "ok", name: "OK"}]` lists `"ok"` twice, `:duplicate` at the later one's index.
- **An entry that says nothing is its value.** `new/1` keeps `%{value: v}` with no `name` as the bare `v`, so the two spellings are one schema of one version.
- **Reading them.** `values/2` is the field's bare values in their declared order, `nil` when the field declares none (an open set). `value_names/2` maps each value with a `name` to its name, `%{}` when none has one. `fetch/3` of `:values` answers the list as declared, entries included.
- **Checked against `order` and `status`.** With `values`, every state `order` lists and `status` names is one of them, compared with the bare values; with `order`, every state `status` names is one of `order`'s. Only a status `status:` accepts is checked, a plain map: any other, a struct among them, is its own `{[name, :status], {:type, :status}}` and is never read beside `order` or `values` (macaw_data#236).

```test:schema-values
values may be entries with a name, read back by values/2 and value_names/2 by either spelling; a color on an entry is refused by name; an entry with only its value is that value, one version; every fault of an entry by path; order and status are checked against the bare values, and a struct status beside them is the status's fault, never a raise
```

### 1.4 Identity {#sources-schema-identity}

Which rows are about the same thing is a fact about the source, so the source declares it: `identity: true` on each field whose value names the entity a row is about. Nothing guesses it.
- **The fields.** `identity` is allowed on a `:category`, `:text` or `:number` field, and never on a `:time` field, which says when, not what, nor on a `:point` or `:term` one (`{:invalid_for, type}`). It is a boolean, and `false` is the same as absent: `new/1` drops `identity: false`, so the two spellings are one schema of one version.
- **Composite.** Several fields may say `true`, together one identity. `identity/1` is the declared fields, as strings in order, `[]` for none.
- **A row's identity.** `identity/2` is bare for one field, a map from field to value for several, each field read by either spelling of its name; `nil` when the schema declares none or the row lacks a value for one of them.

```test:schema-identity
identity is declared on a category, text or number field, never a time one, and only as a boolean; false is absent; identity/1 is the declared fields; identity/2 is bare for one, a map for several, nil when a value is missing
```

### 1.5 The window field {#sources-schema-window}

**The window field** is the field a request's window applies to (§2), by which rows are ordered, trimmed and routed. `Macaw.Data.Schema.window_field/1` is:
- the one field described `window: true`;
- else the schema's **only** `:time` field, unless it says `window: false`;
- else none (`nil`).

A schema with several `:time` fields and none marked has no window field: "the first" is undefined for a map of fields, and a guess would window the wrong one. At most one field says `window: true` (`{:duplicate_window, other}` at the later one).

`window_kind/1` is the window that applies to it: **`:range`** over a `:time` or `:number` field, from one instant or value to another, and **`:box`** over a `:point` field, a region of positions; `nil` when the schema has no window field.

```test:schema-window-field
window_field/1 is the marked field, else the only time field not marked false, else nil, a point field included; a second marked field is refused; window_kind/1 is a range over time or number and a box over a point
```

### 1.6 Measures, status and continuity {#sources-schema-measure}

**A measure is checked against the vocabulary**, so a misspelled unit or an unknown quantity is refused where the source describes itself:
- **`unit`** is a non-empty string (else `{:type, :unit}`) that `Macaw.Units.Unit.parse/1` reads, else `{:unit, code, reason}` with its reason. A symbol a person types (`°C`, `KB`) is not a code; a source reads it with macaw_format's `Macaw.Format.Alias.parse/1` first ([03 §3](03-units.md#units-aliases)).
- **`quantity`** is an atom other than `nil`, `true` and `false` (else `{:type, :name}`) that is one of `Macaw.Units.Quantity.all/0`, else `{:unknown_quantity, quantity}`.
- **The pair.** A field giving both, each good, is checked by `Macaw.Units.Quantity.resolve/1`: a unit not of its quantity's dimension is `{:quantity, quantity, code}` at `[name, :quantity]`.

**`status`'s roles** are a theme's words (`:good`, `:warning`, `:bad`, `:info`, `:neutral`), carried by their spelling and not checked against a list, so a role a theme adds needs no change here. A role is a word, never a color (§1.7). **`continuity`** is carried for the components that draw a source; gaps follow it.

```test:schema-measure
a misspelled unit, a symbol a person types, an unknown quantity and a unit that does not measure its quantity are refused where described; a pair is checked once each is good; every quantity in its base unit and every Telemetry unit pass; any role word is carried
```

### 1.7 No color: meaning, never drawing {#sources-schema-colors}
A description says what a field means, and the rendering side chooses the color of a meaning. **macaw_data holds no color anywhere** (macaw_data#446, dco-tek/macaw/macaw#478 decision 3): not in a description, not on a value entry, not as a type, and it calls no color module.
- **A description never names a color.** A key `color`, `colour`, `colors`, `colours`, `palette`, `fill` or `stroke` in a description is `{:color_key, key}`, whose line names the keys that carry the meaning instead (`status`, `order`, `polarity`, `quantity`). A value entry takes the same keys as the same fault (§1.3). <!-- spelling: allow -->
- **Intent is a word.** What a value means is its `status` role (`:good`, `:warning`, `:bad`, …, §1.6), and the theme resolves a role to a color. A role is an atom (other than `nil`, `true`, `false`) or a non-empty string, else `{:type, :status}`; a tuple, a map or a struct in a `status` is no role, and a role spelled like a CSS name (`:orange`, `"red"`) is a role like any other.
- **A color that is data is a `:term`.** A value a host keeps that happens to be a color, a team's color stored with its row, is a `:term` field's value: carried as given and never judged here. The rendering side reads it as a color, and refuses one that is not where it binds it.
- **A `:term` field takes only `label` and `continuity`;** any other key is `{:invalid_for, :term}`.
- **Where a value's color comes from instead:** the rendering side declares it, in the render context, keyed by field; else it is the theme's color of the value's `status` role; else the theme's series color by the value's declared position (dco-tek/macaw/macaw#478).

The principle came first: a schema has described meaning and never drawing since it was specified. visualize's port (macaw#104) still let a value entry carry a color hint and gave colors a type of their own (visualize D-224, D-233), checked first as CSS text and then as macaw_layers' color terms (macaw#187, #188). Both tied macaw_data to the color library and through it to macaw_layers; the package map removes them, and the color hint moves to the rendering side, which keeps D-224's one declaration for every chart and legend alike.

```test:schema-no-color
a value entry's color of any shape is refused at its path by name and says why; a schema answers no colors, value_colors/2 and color?/1 gone; a column of colors is a :term field, which takes only label and continuity; no module of macaw_data names Macaw.Layers.Color
```

```test:schema-color-keys
every color key on a field is refused and says why; a color hides in a status neither as a tuple nor as a map, while any word is a role, one spelled like a CSS name included, and a role read from JSON is a role
```

### 1.8 Faults {#sources-schema-faults}

`new/1` reports every fault, each `{path, reason}`, ordered by path; `format_error/1` words each as a line a person reads.

| Reason | At | Meaning |
|---|---|---|
| `{:type, :schema}` | `[]` | not a map of descriptions |
| `{:type, :name}` | `[name]` | a field name that is not an atom (other than `nil`, `true`, `false`) or a non-empty string |
| `{:duplicate_field, other}` | `[name]` | named twice, as an atom and as its string, which are one column; at the later by term order |
| `{:type, :description}` | `[name]` | the description is not a map |
| `:unknown_key` | `[name, key]` | not one of the fourteen keys |
| `{:color_key, key}` | `[name, key]` or `[name, :values, i, key]` | a color, which a schema never names (§1.7) |
| `:required` | `[name, :type]` | no `type` |
| `{:enum, allowed}` | `[name, :type]`, `[name, :polarity]`, `[name, :metric_kind]` | a value not among the allowed |
| `{:unit, code, reason}`, `{:unknown_quantity, q}`, `{:quantity, q, code}` | `[name, :unit]` or `[name, :quantity]` | the measure (§1.6) |
| `{:invalid_for, type}` | `[name, key]` | a key the field's type does not take |
| `{:type, expected}` | `[name, key]` or `[name, :values, i, key]` | a value of the wrong shape, `expected` one of `:unit`, `:name`, `:string`, `:order`, `:status`, `:number`, `:positive`, `:boolean`, `:bounds`, `:values`, `:state` |
| `:required` | `[name, :values, i, :value]` | a value entry with no `value` |
| `:unknown_entry_key` | `[name, :values, i, key]` | a key of a value entry other than its three |
| `{:duplicate_window, other}` | `[name, :window]` | a second window field |
| `:duplicate` | `[name, :order, i]`, `[name, :values, i]`, `[name, :status, state]` | a state listed twice, or named in `status` as an atom and as its string (at the string), by its spelling (§1.10) |
| `:not_in_order`, `:not_in_values` | `[name, :status, state]`, `[name, :order, i]` | a state the order, or the values, do not list |

```test:schema-faults
the field names and the shape of a schema are checked, every fault is reported by path, new!/1 raises with every fault formatted, and every fault formats as a line
```

### 1.9 Compatibility {#sources-schema-compatibility}

Two schemas can describe the same data in different words: a live feed and a store's history of one metric spell their fields differently (`:t` and `"t"`), label them from different sources, and know different facts. `compatibility(schema, other)` says whether `other`'s rows read as `schema`'s: `:ok`, or `{:error, faults}` with every fault, each `{field, reason}`, the field by its string, ordered by it. The rule is per field of `schema`; `other`'s extra fields are not faults:

| Reason | Meaning |
|---|---|
| `:missing` | `other` has no field of that name, compared as strings |
| `{:type, a, b}` | `other`'s field is of type `b` where `schema`'s is `a` |
| `{:unit, a, b}` | a `:number` field whose units do not convert, `other`'s `b` to `schema`'s `a` by `Macaw.Units.Unit.conversion/2`, or one absent facing a present one; two absent agree |
| `{:identity, a, b}` | the two declare different identity fields, `a` and `b` whether each declares `identity: true` on it. Checked for every field either declares, so an identity field only `other` has is a fault, by its string: reading `other`'s rows as `schema`'s would merge what `other` tells apart |

No other attribute is compared: a label, an implied quantity, `polarity`, `bounds` or `order` is what each source knows, and reading `other`'s rows keeps `schema`'s.

```test:schema-compatibility
names compare as strings and labels, facts and extra fields are not compared; every fault by the field's string, by name; units convert or fault, two absent agreeing; different identity fields fault whichever schema declares them
```

### 1.10 The version {#sources-schema-version}

A schema's version is **the kernel's digest of the schema's term** (`Macaw.Base.Encoding.digest/1` over `%{"fields" => fields}`, the struct's normalized fields, [macaw_base 01 §5](https://github.com/dcoai/macaw_base/blob/main/spec/01-base.md#base-digest)): 64 lowercase hex characters, the SHA-256 of the kernel's canonical, type-tagged encoding of that term (macaw_data#28; answered as `{:ok, digest}` since macaw_data#216, the bytes unchanged, and unchanged again when the encoding moved from macaw_layers to macaw_base, macaw_data#467). `new/1` has judged every field, so the term is data and always has a version. So an unchanged schema has the same version on every node and under every release, and any change of content, a renamed state or a new label, is a new version. `version/1` returns it, computed once by `new/1`. **The version is never computed from a representation:** the JSON form (§1.11) is an adapter at the edge, and a value it can't write fails there, naming it, never in `new/1`.

- **Names, states and roles count by their spelling,** because `new/1` normalizes them once, at construction: every field name, every state in `values`, `order` and `status`, and every role in `status`, is held as its string. So `:latency` and `"latency"` are one field, and `:ok` and `"ok"` one state, one schema `==` the other, of one version. Two spellings of one state in one description are that state twice (`:duplicate`), as two of one field are (§1.8). The words of the vocabulary (`type`, `quantity`, `polarity`, `metric_kind`) stay atoms: they are words, not names. Every function that takes a name takes either spelling. A delivery read on another node then names a version its reader can resolve (§1.12). This differs from visualize's own hash, which keeps an atom state apart from its string; reconciling the two is visualize's, at adoption.
- **Nothing depends on map order:** the kernel's encoding of a map is canonical, its keys in one order however it was built.
- The test suite pins one schema's version as a literal, so a change to the encoding fails a test before it changes a version in the field.

```test:schema-version
the version is pinned for two schemas, is the kernel's digest of the schema's term and not of its JSON form, is the same whichever way a name, a state or a role is spelled, the two schemas equal, does not depend on the order the maps were built in, and changes with any change of content; a state in both spellings is listed twice; a color of any shape in a value entry never crashes new/1, refused by name
```

### 1.11 The JSON form {#sources-schema-json}

**A schema's map and JSON forms are macaw's,** `Macaw.Definition.Schema` ([macaw 15 §1](https://github.com/dcoai/macaw/blob/main/spec/15-definitions.md#definitions-schema)), with their version line, their legacy document and their limits. macaw_data takes and gives the schema as the term it is: its identity, equality and validity are the term's, and its version never goes through a form (§1.10). The forms were macaw_data's until the package map moved them to the edge, where JSON is converted (dco-tek/macaw/macaw#478 decision 2, macaw_data#449, #454); a document macaw_data wrote reads back the same there ([macaw 15 §5](https://github.com/dcoai/macaw/blob/main/spec/15-definitions.md#definitions-compatibility)). What a reader builds a schema from is public (§1.2, macaw_data#453).

### 1.12 The cache {#sources-schema-cache}

Schemas are cached by `{source, version}`: a delivery whose version is known costs a map lookup, and one with a version not seen before makes the holder ask the source once. `Macaw.Data.Schema.Cache` is that cache as a **value**, `%Cache{entries}`, not a process and not a table: whatever owns the sources holds it and passes it in, and gets the grown cache back. A source is any term that names one, one source whichever spelling names it.

`new/0` is the empty cache, `new/1` one holding `{source, schema}` pairs, `put/3` adds a schema under its own version, and `fetch/3` is `{:ok, schema}` or `:error`. `resolve(cache, source, version, describe)`, `describe` being `(source -> {:ok, schema} | {:error, reason})` or `nil`, returns:
- `{:ok, schema, cache}` unchanged when the version is cached: describe is not called;
- `{:ok, schema, cache}` with the schema added when describe answers that version: it is called once;
- `{:error, {:schema_version, source, version, got}, cache}` when describe answers another version, which is still cached under its own;
- `{:error, {:describe, source, reason}, cache}` when describe fails;
- `{:error, {:unknown_schema, source, version}, cache}` when the version is not cached and there is no describe.

The cache never evicts: its owner replaces the value when it wants it smaller.

```test:schema-cache
a cached version costs nothing, an unknown one calls describe once and is cached, another source is another entry, another version is reported and cached, a failing or absent describe is reported, and put/3 keys by the schema's own version
```

## 2. The contract {#sources-contract}

**`Macaw.Data.Source` is the behavior** every source implements: a struct whose module answers

```elixir
@callback describe(source, context) :: {:ok, %Source.Description{}} | {:error, reason}
@callback fetch(source, %Source.Request{}) :: {:ok, %Delivery{}} | {:error, reason}
@callback subscribe(source, pid) :: {:ok, reference} | {:error, reason}   # optional, §4
@callback unsubscribe(source, reference) :: :ok                            # optional, §4
```

- **`describe/2`** takes the host's configuration for the source as its `context`, **never a viewer**: what a source is doesn't depend on who asks. So it is answered at boot and cached until the source's schema version changes (§1.12), and validation reads it without I/O ([macaw_compose 07](https://github.com/dcoai/macaw/blob/main/spec/07-documents.md#documents-validation-time)).
- **The dispatch functions** (`Source.describe/2`, `fetch/3`, `subscribe/2`, `unsubscribe/2`) call a source's module. An answer of the wrong shape is a value too: `{:error, {:bad_describe, answer}}` or `{:error, {:bad_fetch, answer}}`. So is a term that is no source, no struct or one whose module lacks the callback: `{:error, :not_a_source}` from `describe/2`, `fetch/3` and `subscribe/2`, naming nothing of the term, which may hold credentials (macaw_data#191). `unsubscribe/2` on one is `:ok`, as on a source that does not push.
- **`fetch/3` checks the request against the description first** (§2.2): a request with an unknown, missing or illegal parameter is `{:error, {:params, faults}}`, and the source is never called. The source receives every parameter, defaults filled in. A range asked backward is refused the same way (macaw_data#122): a window or a region field's range whose `from` is after its `to` is `{:error, {:window, faults}}`, `Window.check/2`'s `{[:window], {:window, :inverted}}` and `{[:region, field], {:window, :inverted}}` (§2.3). It is the caller's mistake, not a request the source reads as its own, so no source is asked for an empty, backward range; every other fault `check/2` finds reaches the source, which answers it as a value (§9's `:errors`).
- **`subscribe/2` on a source that does not push** is `{:error, :no_push}`, and `unsubscribe/2` on one is `:ok`.
- **`describer/1`** turns a map of named sources, each with its context, into the describe function `Schema.Cache.resolve/4` takes; a name not in the map is `{:error, :no_source}`, and an entry that is no `{source, context}` pair of a source is `{:error, :not_a_source}`.
- **Errors are values.** A source never raises. (visualize.md C1; metresis.md C1.)
- **The viewer is an argument, not a setting.** A source may refuse, filter or tease by it. Macaw never writes a viewer to a document, delivery or record. (dcotek_web.md C11; visualize.md C11.)
- **Preferences are state, not part of the viewer.** A viewer's display preferences (`theme`, `zone`, `units`) are state sources ([macaw_compose 03](https://github.com/dcoai/macaw/blob/main/spec/03-state.md#state-sources)), persisted like any other state and passed to components in their context. The viewer carries identity and access only.

It is a strict superset of visualize's `Visualize.Feed`: an existing feed is a source with no parameters. visualize's `describe/1` answered `{version, schema, supports}` and `fetch/3` took a window and a budget; adapting a feed is visualize's (#112).

```test:contract-describe
describe/2 answers a description from the host's context, a malformed answer is the bad_describe value, and the capabilities are the eight in order
```

```test:contract-fetch
fetch/3 refuses bad parameters, and an inverted window or region range, without calling the source, a wrongly typed window reaching it; it fills defaults for the source, honors the reference source's window and parameter, and a malformed answer is the bad_fetch value
```

```test:contract-push-dispatch
subscribe/2 reaches a pushing source and is no_push for one that does not; unsubscribe/2 is :ok for both; over generated terms, describe/2, fetch/3, subscribe/2 and unsubscribe/2 never raise, answering not_a_source, or :ok from unsubscribe/2, for a term that is no source
```

```test:contract-describer
describer/1 answers a named source's schema, no_source for an unknown name, not_a_source for an entry that is no source, naming nothing of it, and serves Schema.Cache.resolve/4
```

### 2.1 The description {#sources-description}

`%Macaw.Data.Source.Description{schema, params, supports, viewer_independent, lateness, idle_after, chunk_span, sees, cost, chunking}`, built by `new/1` from a keyword list or a map, which reports every fault at once by path (fields that are a list of anything but pairs, or a struct, are `{[], {:type, :keyword}}`, macaw_data#159):
- **`schema`**, required, a `Macaw.Data.Schema` (§1.2).
- **`params`**: the parameters the source takes, by name, each a parameter (§2.2); `%{}` by default. A name is a non-empty string.
- **`supports`**: the capabilities it honors, distinct, among `:window`, `:box`, `:region`, `:latest`, `:order`, `:budget`, `:push` and `:as_of`; `[]` by default. **Every capability is optional:** Macaw finishes a window, box, region, latest, order or budget the source did not honor, and reports it (§2.4). (visualize.md C1, D-140.)
- **`viewer_independent`**: `true` declares that the source answers every viewer the same. It only allows pooling across viewers (§6), which fetches with the anonymous viewer, so a wrong declaration shows everyone the anonymous answer and never one person's rows to another. The conformance kit checks it by asking two viewers. `false` by default.
- **`lateness`**: a hard bound on how late a change may be, for a source that refuses changes past some age (§4.4); `nil` by default, accepting a change of any age.
- **`idle_after`**: milliseconds the source may deliver nothing before a derived source's watermark leaves it out ([02 §8.6](02-derived.md#derived-engine-watermarks)), a positive integer; `nil` by default, never idle.
- **`chunk_span`**: the span of the window field a chunk of the source's table holds (§1.1.3), declared because the source knows its rate: a positive `Duration` of fixed length (no years or months) over a `:time` window field, a positive number in the field's units over a `:number` one. `nil` by default, derived from the resolution (`chunk_span/2`). Another value is `{[:chunk_span], {:type, :duration}}` or `{[:chunk_span], {:type, :number}}`, and one with no window field `{[:chunk_span], :no_window_field}`. Set wrong, chunks are too small or too large, which costs only speed.

**What a source declares for its manager** (dco-tek/macaw/macaw#108, §6.4) is in the description too, so it is known at boot and checked by the kit:
- **`sees`**: what the source's pushes, or its change detector, observe: `:inserts` (rows added only), `[:inserts, :updates]` (rows added and changed in place), or `:all` (deletions too). `nil` by default, no claim. A manager trusts a refresh at the leading edge only as far as this says, and a reader can tell (`Description.sees?/2`, `true` of `:inserts`, `:updates` and `:deletes` exactly as declared, `false` of each under no claim). The conformance kit holds a pushing source to it (§9). Another value is `{[:sees], {:type, :sees}}`.
- **`cost`**: an optional starting estimate for the read planner (§6.4.2), `%{call: overhead, row: per_row}` or that keyword list, both non-negative numbers, in the unit its owner measures; `nil` by default, measured from the first reads. Another value is `{[:cost], {:type, :cost}}`.
- **`chunking`**: reserved for an unordered source's partition key (macaw_data#400); only `nil`, its default, is taken, any other value `{[:chunking], :reserved}`.

```test:description-declarations
a description's sees, cost and chunking default to nil; sees takes inserts, inserts and updates in either order, and all, and sees?/2 answers each kind as declared; cost takes a map or keyword of two non-negative numbers; any other sees or cost, and any chunking, is its fault with every other
```

There is no other key: the earlier `reveals`, a declaration of what a result tells about the viewer for a page's privacy note, was removed (the owner's decision, 2026-10-27): a page notice of what it shows had no use case, and viewer dependence is what `viewer_independent` and the kit already check.

- **Window-less sources are allowed** (thresholds, projects, fragments). (metresis.md C1; dcotek_web.md C1.)

```test:contract-description
a description defaults its parameters, capabilities and independence, and refuses a bad name, a bad parameter, a non-list of capabilities, a non-boolean independence, an unknown key such as reveals, and a missing schema
```

### 2.2 Parameters {#sources-parameters}

**A parameter is the one shape for every typed option,** a source's or a component's: `Macaw.Data.Parameter`. macaw_data owns it (the owner's decision, 2026-10-27), since sources take parameters before any component exists; macaw_compose's components use the same shape ([macaw_compose 05 §1.1](https://github.com/dcoai/macaw/blob/main/spec/05-components.md#components-parameters)).

```elixir
%{type: type,                           # required
  default: value | nil,                 # absent: required; nil: optional, with no value
  values: [value] | nil,                # a closed list of legal values
  legal_for: {slot, field, fact} | nil, # legal values follow from a bound slot's schema
  bindable: false,                      # may it be bound to state? closed by default
  doc: "…"}
```

- **Types:** a data-model type (`:time`, `:number`, `:category`, `:text`, `:point`), `{:document, type}` for a nested document of a document type, or `:term`, a value its owner validates, only for options migrated from untyped forms. A color is no type here: a `:color` parameter is the rendering side's (§1.7). `conforms?/2` says whether a value is of a type: a `DateTime`, a number, a string or non-boolean atom or number, a string, a `{longitude, latitude}` in range, a map, or anything for `:term`; `nil` is a value only of `:term`. Given a parameter rather than a type, `conforms?/2` reads the parameter's type, and `nil` also conforms to a parameter whose default is `nil`.
- **A `nil` default is optional with no value** (macaw_data#172), on any type. A number has nothing to stand for "none", and a sentinel collides with a real value, so absence is said directly: `%{type: :number, default: nil}` is a parameter whose value is `nil` when not given, and `nil` given explicitly is the same as not giving it. `nil` is still no value of the type: only a `nil` default makes it legal, so a required parameter and one with any other default refuse it, and `values` needn't list it, nor may list it for a type it isn't a value of. A required `:term` takes `nil` as a value, as it takes anything. `bindable` is unchanged: `nil` is the value until state has one.
- **`check/1`** reports every fault of a declaration, by path: the type required and known; the default, unless `nil`, and each of the values of the type; the default, unless `nil`, among the values when both are given; `legal_for` a `{slot, field, fact}`; `bindable` a boolean; `doc` a string; no other key. `keys/0` is the six keys.
- **`validate/2`** checks given values against a map of parameters by name, every fault at once: a name no parameter has is `:unknown_param`, a missing parameter with no default `:required`, a value not of its type `{:type, type}`, one outside its values `{:enum, values}`, and `nil` given to a parameter whose default is `nil` is none of these. It answers the values with every missing parameter's default filled in, so a `nil` default answers `nil` whether given or not.
- **Legal values may come from the type.** metresis's aggregation is a category whose values are `legal(metric)`, so no consumer can ask for an aggregation the type forbids; `legal_for` names where such values come from, which the runtime that binds slots resolves. (metresis.md C1.)

```test:params-shape
a declaration of every type, and one with every key, passes; every fault of a bad one is reported at once by path; no type, an unknown type (:color among them), a non-map and empty values are refused
```

```test:params-types
values conform to their types and to nothing else: times, numbers, categories, text, points in range, documents and terms; nil only to a term
```

```test:params-validate
given values are checked by name, every fault at once, defaults filled in; a value in the closed values is accepted and any other refused by name, for generated values
```

```test:params-nil-default
a nil default passes check on every type and beside values that don't list it; nil conforms to a parameter whose default is nil and to no other, the type form unchanged; validate fills nil when absent and takes nil given as absent, with values too; a required parameter and another default still refuse nil; values listing nil is still a fault of a type nil is no value of
```

```test:params-nil-default-fetch
fetch/3 hands a source the same request whether a nil-default parameter is given nil or not given, and a required one given nil never reaches the source
```

### 2.3 The request {#sources-request}

`%Macaw.Data.Source.Request{}`, built by `new/1` from a keyword list or a map, `now` required, every fault at once by field (fields that are a list of anything but pairs, or a struct, are `{[], {:type, :keyword}}`, macaw_data#159):

| Field | Value | Default |
|---|---|---|
| `params` | the parameters by name, checked before the call (§2.2) | `%{}` |
| `window` | `[from, to]` over a `:time` or `:number` window field, either bound `nil` for open (§1.5), `from` not after `to` (an equal pair is an instant) | `nil` |
| `box` | `%{west, south, east, north}` over a `:point` window field, in degrees, latitudes −90 to 90 with `south` at most `north`, longitudes −180 to 180, `west` east of `east` crossing the antimeridian (`box?/1`) | `nil` |
| `region` | ranges over named `:time` or `:number` fields, `%{field => [from, to]}`: a region that is no map, or is empty, is `{[:region], {:type, :region}}`, a range that is no pair `{[:region, field], {:type, :range}}` and a key that is no name (an atom other than `nil`, `true` and `false`, or a string) `{[:region, key], {:type, :name}}` (macaw_data#295) | `nil` |
| `latest` | `true` asks for each identity's latest row (§1.4) | `false` |
| `order` | the order the reader looks at the rows in, `[{field, :asc \| :desc}, …]`, the first key deciding first; with a `budget`, the first rows in it are wanted, not a sample | `[]` |
| `budget` | the most rows the reader wants, a positive integer | `nil` |
| `reduce` | how the reader's rows may be reduced (macaw_data#246): `{name, count}`, a registered reducer by spelling (an atom or a string, held as the string) and its own count, `{"m4", width}` or `{"lttb", n}`; `:none`, never reduced; `nil`, the finishing call's reducer | `nil` |
| `as_of` | the `DateTime` the answer is as of, for a source supporting `:as_of` | `nil` |
| `subscription` | the reference of the push subscription this fetch is a snapshot for, whose position the answer states in `served.position` (§4.1); any other value is `{:type, :reference}` | `nil` |
| `viewer` | the host's viewer, **opaque** here: passed to the source, never stored or inspected; `nil` is the anonymous viewer | `nil` |
| `now` | the instant, given by the surface: a source never reads a clock (§6) | required |

`region` keeps visualize's region (ranges over several fields at once) beside the geographic `box`, so a region-supporting `Visualize.Feed` has an equivalent, and `latest` asks for what `supports: [:latest]` honors; both are the owner's decisions of 2026-10-27.

- **A window is ordered as a region's range is** (macaw_data#122): one rule for both places a range is asked. Once its ends are of the window field's type, `Window.check/2` compares them by `compare/2`, two times of any kinds on the instant scale, and a `from` after its `to` is `{[:window], {:window, :inverted}}`, as an inverted region range is `{[:region, field], {:window, :inverted}}`. An equal pair is an instant, and an open end is never inverted. A window not of the field's type is that fault alone. `check/2` answers it of a request and of the axes alone, so finishing (§2.4), a derived source's request (02) and `fetch/3` (§2) refuse it before any step or source runs.

```test:request-window-inverted
an inverted number or time window is refused by Window.check/2, of a request and of the axes alone, ends of every pair of kinds compared by instant; an equal pair and an open end pass; a window of the wrong type is that fault alone; for generated pairs a window is inverted exactly when a region over the window field is; finish/4, fetch/3 (the source never called) and a derived source's request answer the fault; the conformance kit's inverted probes pass a conforming source
```

- **The budget never widens the window.** A source may refuse to split a bucket's keys, delivering nothing rather than a partial distribution. (metresis.md C1.)
- **The reader names its reducer** (macaw_data#246): what its picture needs, a line M4 at its device-pixel width, a sparse chart LTTB at a point count, a scatter or a sum no reduction. `{name, count}`'s count is the reducer's own count option (`reduces/0`, 04 §7): M4's pixel columns, LTTB's rows. `new/1` checks the shape, every fault at once with the other fields': a `reduce` that is no `{name, count}`, `:none` or `nil` is `{[:reduce], {:type, :reducer}}`, a count that is no positive integer `{[:reduce], {:type, :pos_integer}}`. The name is checked where a registry is, by finishing (§2.4): a host may enable a package whose reducer the request names.

```test:request-reduce
a request's reduce defaults to nil, takes {name, count} by atom or string spelling, held as the string, and :none; a reduce of another shape and a count that is no positive integer are each its fault, reported with every other field's
```

**The order belongs with the budget** (macaw_data#80, from the core's built-in table, macaw#196): both say what the reader will look at. A source caps before the runtime sees a row, so an order known only after the cap could never recover the top rows. A "slowest first" table under a budget would show a sorted sample, not the slowest rows. `Macaw.Data.Source.Order` holds the order's rules:

- **Its shape is the request's:** `new/1` refuses a key that is no `{field, :asc | :desc}` with a name for its field as `{[:order, i], {:type, :order}}`, a field named twice (by either spelling) as `{[:order, i], {:duplicate, field}}`, and an order that is no list as `{[:order], {:type, :order}}`.
- **Its fields are the schema's**, checked against the description as parameters are: `Window.check/2` gives `{[:order, i], {:unknown_field, name}}` for a field the schema does not describe and `{[:order, i], {:invalid_for, type}}` for a `:point` or `:term` field, which have no order. `Source.fetch/3` refuses such an order before calling the source, `{:error, {:order, faults}}`, as it refuses parameters (§2.2).
- **Rows compare by their field's type, never by term order:** a `:time` by its instant, one scale for every kind of time (`Order.instant/1`: a `DateTime`'s UTC instant, a `NaiveDateTime`'s wall clock, a `Date` at midnight, in Unix microseconds; term order would put a `%DateTime{}` by its day before its year), a `:number` by its value, a `:text` by its string, a `:category` by its place in the field's declared `order` (§1.2) and then by its spelling, its atom and its string alike. A `nil`, and a value with no reading for its type, sorts **last in either direction**: absence is no value, and a reader's first rows are rows that have one. The sort is stable, so rows the order cannot tell apart keep their order (`Order.sort/3`, `{:ok, rows}`; an order the schema cannot sort by is `{:error, faults}`, `Order.faults/2`'s, and `sort!/3` raises). `filter`'s orderings compare by the same keys (04 §4.1).

```test:request-order
a request's order defaults to [], its shape faults are reported with every other fault (a bad key, a field twice, a non-list), its fields are checked against the schema by Window.check/2 (unknown, point, term) and fetch/3 refuses such an order without calling the source
```

```test:order-compare
rows sort by their field's type: times by instant across days, months and years, never DateTime's term order, a NaiveDateTime by its wall clock and a Date at midnight on the one scale; numbers by value; text by string; a category by its declared order, then by spelling; a missing reading last in either direction; keys decide in turn; the sort is stable; for generated instants and gaps, ascending and descending
```

```test:contract-request
a request carries every axis with its defaults; every fault of a bad window, box, region range, latest, budget, as_of, now and an unknown key is reported at once; an empty region and a region key that is no name are refused
```

### 2.4 Finishing {#sources-finishing}

**Macaw finishes what a source did not honor** (`Macaw.Data.Source.Finish.finish/3`). Every capability is optional; where the description's `supports` lacks one the request asks, finishing does it to the delivery, in this order, and reports it in `served` (§3):

1. **`:window`**: the rows trimmed to the window field's range, both bounds inclusive, an open bound open; the served window intersected with the asked one. A schema with no window field is not trimmed. **Times compare on one scale whatever their kinds** (macaw_data#124): a bound and a row's value, or two bounds, are compared by `Order.instant/1` (§2.3: a `DateTime`'s UTC instant, a `NaiveDateTime`'s wall clock, a `Date` at midnight), as sort and `filter` compare them, so a `NaiveDateTime` or `Date` bound trims `DateTime` rows, and a list column of mixed kinds, by instant (`Macaw.Data.Window.compare/2`). A value with no reading on a closed bound's scale (a number or a string in a window of instants) lies in no window, as `nil` does; two bounds that share no scale (`Window.comparable?/2`) are not compared, the first kept. No window `Window.check/2` passes makes a step raise.
2. **`:box`**: the rows trimmed to the positions in the box over the `:point` window field, across the antimeridian when `west` is east of `east`; the served window is the box.
3. **`:region`**: the rows trimmed to each ranged field's range.
4. **`:latest`**: each identity's latest row by the window field, the later in order on a tie; a row whose identity or time is `nil` names nothing and is dropped. Rows are placed by their **position** (`Macaw.Data.Window.position/1`, macaw_data#127): a number itself, and a time its instant on `Order.instant/1`'s one scale, integer Unix microseconds whatever its kind (a `DateTime`'s UTC instant, a `NaiveDateTime`'s wall clock, a `Date` at midnight), so naive times a microsecond apart are told apart and a mixed-kind column is placed on one axis.
5. **`:order`**: the rows sorted by the request's order (§2.3), stably, `ordered: :runtime`: every row the source served, in the order, so under a budget its head is the first rows in it. Where the source had already cut its rows, to its own budget (`reduced_by: :source`) or short of the window (`capped`), they are ordered all the same and the delivery says `ordered: :sample`: in the order, but not necessarily the first rows in it. The reader is told, and never shown a sample as the top.
6. **`:budget`**: the rows reduced to the budget, `reduced_by: :runtime`, by **the request's reducer** (§2.3, macaw_data#246), else the one `reduce:` names, else `"lttb"`. Each series (the rows sharing every `:category` field's value) is reduced field by field against the window field's positions (step 4), or the row's place without one, so a series keeps the same rows whichever kind of time it is given as, the rows the `lttb` and `m4` transforms keep over the time column on their time scale ([04 §4.4](04-operations.md#operations-lttb)), by the registered reducer `reduce:` names, by spelling ([04 §7](04-operations.md#operations-reducers)): Largest-Triangle-Three-Buckets (`"lttb"`, the default) or M4 (`"m4"`) in `macaw_data`'s own package, over `Macaw.Data.Reduce`, or any transform an enabled package registers that declares `reduces/0` (`operations:`, the registry, `macaw_data`'s own by default); a name that is no registered reducer is the fault below. Then the union of the kept rows returned whole, in their order. When many series leave the union over the budget, an even stride over it keeps the first and the last: **never more than the budget**. A delivery within the budget, and a schema with no `:number` field to reduce by, come back as they are. **An ordered delivery keeps its head** (`served.ordered` set, by the source or by step 5): its first `budget` rows, whatever reducer is named, since a reader that orders rows wants the first of them, not a shape.
   - **A reducer the request names reduces each series and number field at its own count** (each is a line of the reader's picture), `{"m4", width}` to at most `4 × width` rows of each, `{"lttb", n}` to at most `n`, and the request's `budget`, when it has one, still caps the union by the stride above; with no budget the reducer alone bounds it. The budget alone shares itself among the series and fields as above, by the finishing call's reducer.
   - **`reduce: :none` never reduces:** every row is kept up to the budget, which is then only a ceiling, the stride above keeping the first and the last when the rows pass it.
   - **`served.reduced_with`** is `{name, count}` of the reducer that shaped the rows, the count as it ran (the request's, or the budget's share), and `nil` where the rows were not reduced or only cut (an ordered head, the ceiling under `:none`).
   - The request's reducer is checked before any step, with the request's other faults: a name that is no registered reducer `{[:reduce], {:unknown, :reducer, name}}`, and a count below the least its option takes (`lttb`'s 3) `{[:reduce], {:least, least}}`.

   - **Chunk by chunk, through the caller's cache** (macaw_data#247): `reduce/5` given an `Operations.Cache` in the reducer name's place, and `finish/5` given one after its options, answer `{:ok, delivery, cache}` (`reduce!/5` `{delivery, cache}`). A table's series are reduced by `m4` or `lttb` from per-chunk ladder partials (spec/04 §4.5.1) the cache holds by each chunk's id and version (spec/04 §1.5): per chunk, each series' rows and extent, and each series and field's partial at its level, beside the view's bounds. A chunk held at its bounds and level is reused; one held at a finer level is folded into the coarser one (`Ladder.coarsen/2`), never read again; a view the window cuts anew, and a chunk whose version moved, are computed from their own rows. The partials merge exactly, and a series' level and extent are the step's, so **the answer is the whole reduction's**: the same rows, chunk names and served facts, and a warm call costs the chunks that changed and the merge, not the rows. A delivery that is no table, another package's reducer, and a window field that is neither `:time` nor `:number` reduce whole, the cache as it was. The cache records how the call came by its parts (`last`: `reused`, `updated` for a fold, `computed`), and `Cache.prune/2` given the held table evicts them as it does steps'. On visualize#998's loop (50,000 readings, one 1,000-row frame, the newest 50,000 seconds to 1,000) a warm call by `m4` costs 610,353 reductions where a whole one costs 2,055,820 (25 ms against 89 to 97 on the Elixir path; 207,793 against 829,569 and 7 ms against 30 with the kernels), and by `lttb` 575,783 against 1,867,580 (149,407 against 681,288 with the kernels): what is left is the open chunk and the window's two edges, computed from their rows, and the merge.

```test:finish-chunkwise
for generated tables of number and time window fields, series by categories, gaps, several chunkings and views a window cuts, m4 and lttb at several counts and budgets, finish/5 and reduce/5 through a cache answer exactly what they answer without one, rows, chunk names and served facts, and a second call reuses every part; a new chunk computes only what changed; a coarser level folds the held partials and computes none; rows, another package's reducer and a window field of no time or number reduce whole, the cache unchanged
```

```test:finish-chunkwise-cost
on visualize#998's holding of 50,000 readings one 1,000-row frame on, the newest 50,000 seconds reduced by m4 and by lttb to 1,000 through a cache the frame before warmed computes only the window's edge chunks and the open one, and costs at most a third of a whole reduction's reductions: at most 700,000 on the Elixir path and 250,000 with the kernels
```

```test:finish-reducer
a request naming {m4, width} or {lttb, n} is reduced by it, each series and field at that count, the budget still capping the union, served reduced_with naming it; :none keeps every row up to the budget, cut only by the stride; a budget alone reduces as before, reduced_with the budget's share; the request's reducer wins over reduce:; an unknown name and a count below the least are faults before any step; rows and tables alike
```

A source naming `:order` serves its rows in the order asked, under a budget its first `budget` rows in it, and says so: `served.ordered: :source`. A source that doesn't name it serves as it would without one, capped or reduced as before, and finishing orders what it served (step 5).

A step the source honored is not done again. **Finishing keeps what the source said of its answer** (macaw_data#148): `stale` (§3) passes through every step unchanged, so an answer the source could not refresh is still stale once finished, whatever rows the steps keep. **Finishing only removes rows,** so it never widens the window and never adds a row, and it **keeps the rows' form** (macaw#185): a table stays a table of the same columns and types, and any other source becomes the rows it kept, read by name (`Delivery.named_rows/1`), never packed; a delivery no step acts on comes back as it is. **A table is finished on its columns** (macaw_data#105): a step reads the columns it decides by and keeps rows of the table's chunks, runs of them as views and any other rows gathered by their slots, so it makes no row and repacks nothing. **Rows in another order across chunks** (an `:order`) are gathered by their slots too (macaw_data#128): each column's pieces are joined into one storage where they share a form a join takes (int64, float64, date, UTC and naive buffers, validity and per-value precision joined with them; text and binary data, each piece's offsets moved past the data before it; dictionary codes, moved to one dictionary of every piece's strings where the pieces' dictionaries differ, booleans' side bitmaps joined) and gathered in the order, the output cut into chunks of `Table.chunk_rows/0`; a column whose pieces share no such form is read and packed again, that column alone. `:window` reads the window field's packed buffer where the window's bounds compare with it as it lies (a UTC, zoned, naive or date time column, which holds `Order.instant/1`'s instants, and bounds of any kind of time; an int64 or float64 one with no value missing and numbers), and binary-searches it to one run when the table is sorted by it (`Table.sorted/1`); any other column it reads value by value, by the comparison the rows are trimmed by. `:region` reads each ranged field as `:window` reads the window field, the kept rows those in every range. `:box` reads the `:point` column's positions. `:latest` reads the window field's positions and the identity fields' values. `:order` sorts the row indexes by the order's keys, as `Order.sort/3` sorts rows: by one field, its column's keys (a time buffer's instants as they lie, any other column's values keyed by the field's type) paired with their indexes and sorted stably as `Order.sort_by/2` sorts one key (macaw_data#140); by several, through `Order.sort_with/4`, each field read from its column. When the budget will keep the ordered head, only the head is gathered, `reduced_by: :runtime` as the budget step would record it. `:budget` reads each series' category, window field and number columns, and keeps the head as a slice. **The reducer reads each series' columns where they lie** (macaw_data#146): its x is the window field's column as packed, whose time buffer holds the very positions (a number column the numbers themselves), its y the field's column, beside the rows' indexes, so no series is read as values and packed again; a window field whose column is neither `:time` nor `:number` is read by its positions, value by value. **So a finished table keeps the held table's chunks** (macaw_data#132): the window keeps every chunk inside it as it is, the same chunk by id and version, and cuts only its two edge chunks to views; a delivery no step acts on is the held table itself; a reduced delivery's rows are gathered from the chunks they lie in, **each source chunk's kept rows one reduced chunk named stably** (macaw_data#247, §1.1.3): `{source id, {:reduced, name, count}}` for the reducer and the count it ran at (`served.reduced_with`; `{:reduced, :none, budget}` for the ceiling's stride), whatever rows it keeps, its version the derivation digest of the source chunk's version and the slots kept, and a run of a source chunk kept whole is a view of it. So the id holds on every reduction, and the version moves only when that chunk's kept rows do. A caller's per-chunk cache (`Operations.Cache`, spec/04 §1.5) keyed by chunk id and version therefore reuses every unchanged chunk's part across a finish. No step reads a table's rows (`Delivery.named_rows/1`, `Table.rows/1`), and each keeps exactly the rows finishing the table's rows would keep. **`finish/4` answers `{:ok, delivery}` or `{:error, faults}`** (macaw_data#114, [00 §5](00-overview.md#data-errors)); `finish!/4` raises. Every fault of the request is answered before any step runs. A request the schema cannot answer is `Macaw.Data.Window.check/2`'s faults, `{path, reason}`: a window not of the window field's type, inverted (its `from` after its `to`, compared as a region's range is, §2.3), or with no window field, a box with no `:point` window field, a region field not described, not `:time` or `:number`, or inverted (its two ends compared on the instant scale, so ends of two kinds of time are a range, not a fault), or `latest` with no declared identity or no `:time` or `:number` window field to order by; the request is the caller's. A `reduce:` naming no registered reducer is `{[:reduce], {:unknown, :reducer, name}}` ([04 §7](04-operations.md#operations-reducers)), an option `finish/4` does not take `{[key], :unknown_key}`, a step that must read tuple rows without names `Delivery.named_rows/1`'s `{[:names], :required}`, and a number field's reading the reducer cannot place `{[:rows, field], {:reads, :number}}`. `Macaw.Data.Window` holds the comparisons, trims and positions it uses, ported from visualize's `Visualize.Feed.Window`, and **what a source steps its window by** (macaw#185): `before/4`, the rows in `[from, upper)` (the seam of a combination, an open bound open); `region/2`, the region a window asks of a schema (a range `[from, to]` the window field's region where it applies, else `nil`, the source's own span; a region as it is); `range/2`, a field's range of a window or a region, by either spelling; and `check/2` of the axes alone, a map of `window`, `box`, `region` and `latest`, as well as of a request, any other key `{[key], :unknown_key}`. **An axis of no shape is a fault, never a raise** (macaw_data#295), of the axes alone and of a request built as a struct: the shapes `Request.new/1` judges, one function for both, so a region that is no map is `{[:region], {:type, :region}}`, a range that is no pair `{[:region, field], {:type, :range}}`, a `latest` that is no boolean `{[:latest], {:type, :boolean}}` and a box over a `:point` window field that is none `{[:box], {:type, :box}}`; a region key that is no name names no field, `{[:region, key], {:window, :unknown_field}}`; and an empty region asks nothing, as `nil` does, so visualize's box with no ranges passes. visualize's box `%{ranges, latest}` (its D-168) is a request's `region` and `latest` here.

```test:finish-stale
for generated rows, as a row list or a table, and any window, region, latest, order and budget, each honored or not, a stale delivery is stale once finished and a fresh one fresh, and so is each pooled reader reduced to its own budget; a box keeps it too
```

```test:finish-window
a window the source did not honor is trimmed, an open bound open, the served window intersected; an honored window, and no window, leave the delivery as it is; a time window trims by DateTime, and a number window on a time field is the caller's fault, {[:window], {:type, :time}}; an option finish does not take is a fault too
```

```test:finish-box
a box keeps the positions in it, across the antimeridian too, a missing position dropped; the served window is the box; an honored box is not redone; a box with no point window field is the caller's fault
```

```test:finish-region
a region trims each ranged field, the window field among them; an honored region is not redone; an unknown, a categorical and an inverted range are each named
```

```test:finish-latest
latest keeps each identity's latest row by the window field, dropping a row with no identity; an honored latest is not redone; it needs a declared identity and a time or number window field, a point one refused
```

```test:finish-budget
a budget the source did not honor is reduced, the ends kept, recorded runtime; an honored or unneeded budget is not; series share it; m4 reduces too
```

```test:finish-order
an order the source did not honor is sorted, ordered runtime, and under a budget its first rows kept, not a reducer's shape; an honored order is not redone; rows the source cut by its budget or short of the window are ordered sample; reduce/5 of an ordered delivery keeps its head under every reducer, a table staying a table; for generated rows, orders and budgets, the finished rows are the first of all of them in the order
```

```test:finish-keeps-form
a row list finished by a window stays a list of the same rows, integers and naive times untouched; tuple rows with names come back named; with nothing to do, tuple rows come back as they are; a step that must read tuple rows without names is the fault {[:names], :required}; a table stays a table
```

```test:finish-columns
finishing a table by window, latest or both, by region, order and budget (lttb and m4, after a source's cut too), and by box keeps exactly the rows finishing its rows keeps, Table.equal? to them packed, with the same served facts, over several chunks and partial views, missing values, every kind of time and number, sorted and not, and Derived.window/3 of a request alike; no step reads a table's rows; a one-field order sorts its column's keys exactly as Order.sort/3 sorts the rows, every sortable type, either direction, gaps, ties, one kind of time or mixed kinds, either spelling of the field and a field the table lacks; a window over a table sorted by its window field is one run of its chunks and stays sorted; a table with no window field column keeps no row
```

```test:finish-columns-cost
finishing a 50k-row table to half its window, to each identity's latest row, and to a region, costs fewer reductions than one transpose of it, under pinned bounds, its sorted twin a binary search; an order's head under a budget, a budget and a reorder of fixed-width columns across chunks stay under pinned bounds, and a full order by a number or a time field costs less than one transpose; Derived.window/3 of a request window on it costs less than a transpose too
```

```test:finish-subset-gather
rows in any order across a table's chunks, all, half or a fifth of them, equal the same rows packed afresh, over number, time, text and category columns, gaps, partial views and pieces of different forms across chunks, cut into chunks of at most chunk_rows/0; a reorder of more than a chunk's rows keeps the order; text, binary and dictionary pieces of different dictionaries, with booleans and gaps, join and keep their forms
```

```test:finish-keeps-chunks
for generated held tables of a source's chunks and windows over them, a finished table's views are the held table's chunks inside the window, by id and version, only the first and the last cut; with no step to do the delivery is the held table
```

```test:finish-only-removes
for generated rows, windows and budgets, finishing keeps only rows of the input, all within the window, and at most the budget
```

```test:window-instant-scale
a window bound of another kind of time than the rows (the proposal's snippet, every pair of utc, zoned, naive and date both ways) trims by instant and answers a value; a value with no reading on a bound's scale lies in no window; a region's ends of two kinds compare by instant, only an inverted one refused; for generated rows of every kind, mixed, missing and of no time, and bounds of every kind, finish/4 of rows and of a table, Window.trim/3 and Derived.window/3 never raise and keep exactly the rows an instant comparison keeps
```

```test:window-position-instant
a time's position is its Order.instant/1, integer microseconds for every kind, so naive times a microsecond apart differ and order, a date is its midnight and a number itself; for generated microsecond spacings latest keeps each identity's later time, rows and table alike; for generated series lttb and m4 keep the same rows given as dates, naive times and UTC times, and the rows the transforms keep over the time column
```

```test:window-feed-steps
before/4 keeps [from, upper), an open bound open, a row with no time out; region/2 is the window field's region where the range applies, nil where it doesn't or there is no window field, a region as it is; range/2 reads a region's entry by either spelling and a range as itself; check/2 of the axes alone answers as of a request and names an unknown key; a region that is no map, a range that is no pair, a key that is no name, a latest that is no boolean and a box that is none are each its fault, of the axes and of a request struct, and an empty region passes
```

```test:window-arithmetic
times compare on one scale, instants of any kinds by instant; intersections, positions, the newer seam, applies and the instant and time predicates; nothing but a position is in a box
```

### 2.5 The model: a relation that varies over time {#sources-model}

**A source is a relation that varies over time.** Each value of it is a **Z-set**: rows, each with an integer weight, so a row held twice has weight 2 and identical rows are never one row (Budiu et al., DBSP, VLDB 2023; Flink's changelog row kinds). Every mechanism of this contract is a view of that one relation (Akidau et al., *Streaming Systems*, 2018, the stream/table duality):
- **A delivery is a snapshot** (§3): the relation at what its `served` describes, a row of weight *n* delivered *n* times.
- **A push is the changelog** (§4): each increment a Z-set of changes. An inserted row is +1, a retracted row −1, and an update is a retraction plus an insertion. A **range replacement** is a change too: everything held in a range retracted, the rows given inserted (§4.2).
- **A full snapshot is the limit case of a range replacement:** the whole range, every identity. So a snapshot delivery (`fetch/2`) and a replacement are one idea, and a snapshot handed to a subscription replaces what it holds (§4.1).
- **`Push.held/1` is the integral:** the sum of the changes so far, from the snapshot the subscription handed off from.
- **`:as_of` reads the relation at a past time** (§2.3).
- **A derived source maps relations to relations** ([02](02-derived.md#derived-model)): its function reads its inputs' relations and answers one, recomputed whole when an input changes ([02 §8.2](02-derived.md#derived-engine-pulse)).
- **What is settled is the source's claim, about time, not rows** (§4.4): `complete_until` says below which value of the window field the source expects no further change. Everything after it is provisional; a change before it is still a change.

So late rows, corrections, range replacements and caching are one story, not mechanisms settled case by case: a change of any age is a change to the relation, applied in the changelog's order, and what is settled is what the source says is.

```test:model-integral
the held relation is the integral of the changelog: for a generated changelog of insertions, retractions, moved rows, range replacements and duplicate rows, under any split into increments, any coalescing between drains and any repetition, the held rows equal the relation built directly, a resolution change and its refetch included
```

### 2.6 Where the relation is held {#sources-model-storage}

**`Push.held/1` holds a chunked `Macaw.Data.Table`** (macaw_data#9, §1.1.1–§1.1.4), and an increment is applied to it by `Table.apply/2`, the one seam between this contract and the table's storage. `held/1` is a `Macaw.Data.Delivery`, so what was served (the window, the resolution, `complete_until`, `capped`, `stale`) stays beside the rows. Its rows are the table, with the source's origin: the subscription's name as the source, the resolution held (§4.3), the schema's window field, and the span (`Push.new/3`'s `chunk_span:`, the description's, else derived from the resolution, `Description.chunk_span/2`). Its columns are the schema's fields, by their names and types. The rows are packed as `Delivery.table/2` packs them, so a category's atom reads back as its string and a time column's values as `DateTime`s; rows that don't pack are `{:table, faults}` in `errors`, and not applied.
- **A change that reaches a settled range lands in that range's delta,** in this changelog's form: row retractions matched as §4.2 matches them, range replacements as predicate deletes (applied on read, so a cold chunk needs no fetch), and insertions. The delta is applied when the range is read, and a lazy compaction folds it in (Kudu's delta stores; Delta Lake's and Iceberg's deletion vectors).
- **The change event is the push.** A derived source receives the increment when it arrives, the same increment that went into the delta, replacements included. No other trigger exists.
- **Compaction changes only the layout.** The contents before and after it are equal (`Table.equal?/2`), so it emits nothing, and it moves no watermark: a change before `complete_until` doesn't move it.
- The rows are in the window field's order, rows with no window value last (§4), **and the table says so** (macaw_data#239): `Table.sorted/1` of the held rows is the window field whenever the schema's is a `:time` or `:number` one, with a chunk span or without, after the snapshot and after every increment, and finishing keeps it (§2.4), so a reader finds the newest row at the end without scanning. The snapshot's rows are ordered as the table holds them, each window value read as the edge packs it (`Table.at_edge/2`), so a time given as an ISO string is placed at its instant.

```test:push-held-sorted
for generated holdings with and without a chunk span, number and time window fields, times given as DateTimes and as ISO strings in any order, and in-order and late increments, held/1's rows are sorted by the window field, in its order, nil last; a finished delivery of them keeps it; a schema with no window field holds a table sorted by none
```

```test:push-held-table
held/1's rows are a chunked table of the source's origin, its columns the schema's fields, built and changed through Table.apply/2: a settled range's changes land in its delta, and the held rows still equal the relation; rows that don't pack are recorded and not applied
```

## 3. Deliveries {#sources-delivery}

**`Macaw.Data.Delivery` is one answer of a source,** a snapshot of its relation (§2.5): its rows, and what it actually served, a handful of terms beside the rows, never per row. `%Delivery{rows, names, types, schema, served, origin, retracted, replace}`:
- **`rows`, the rows as the source gave them** (macaw#185): a list of row maps or tuples, a map or keyword list of columns, an `Nx.Tensor`, a `Table.Reader` source, or a `Macaw.Data.Table`, which passes as it is. **Nothing is packed or rewritten when a delivery is made:** a delivery is on the hottest path a live chart has, every tick of every chart reading it, and packing at the edge cost a reader of rows half a second for 50,000 rows (visualize#970), dropped tuple rows, and rewrote values a reader gave (an integer beside floats, a naive time, a sparse row). `new/2` checks only the shape, and answers rows of no shape a source has with a fault.
- **`names`**: the column names of tuple rows or a tensor, in order, or `nil`; **`types`**: column types for packing, `%{}` to infer them.
- **Reading:**
  - `rows/1` (and `Table.rows/1` of a delivery) is the row view, as `Table.rows/1` reads the source: `{:ok, rows}`, a row list itself, uncopied, its tuple rows unchanged; a table, a column map or a tensor one row at a time. Nothing is rewritten. `new/2` checks the rows' shape, so a delivery it built always answers them. Rows of a delivery built another way that `Table.source/1` refuses are its faults under `[:rows]` (macaw_data#130, #158), and `rows!/1` raises them.
  - `named_rows/1` is the rows as maps, for a reader that reads them by name (finishing, push, a reducer): `{:ok, rows}`, tuple rows and a tensor named by `names` (`Table.named/2`). **Tuple rows without names are `{:error, [{[:names], :required}]}`:** they cannot be read by name, and are never dropped for it. Rows that do not fit their names are `{[:names], reason}`, `Table.named/2`'s `{:width, names, width}` or `{:rank, rank}`. `named_rows!/1` raises.
  - `table/2` packs the rows into a `Macaw.Data.Table` (§1.1) for a reader that wants columns, `{:ok, table}` or `{:error, faults}`, with the delivery's `types` and `names` and any `opts` gives; `table!/2` raises. **Packing normalizes, there and only there:** the delivery's rows never change. A source that already holds a table delivers it, and a reader of columns pays nothing.
  - `empty?/1` is whether there are no rows.
- **`schema`**, the **version** of the schema the rows were produced under (§1.10), never the schema itself, which the cache holds by version (§1.12); `nil` when the source has none.
- **`served`**, what this answer served, which may differ from what was asked:
  - `window`: a range `[from, to]` over a `:time` or `:number` window field; a **box** `%{west: w, south: s, east: e, north: n}` over a `:point` one, in degrees, latitudes from −90 to 90 with `south` at most `north`, longitudes from −180 to 180 (`west` east of `east` crosses the antimeridian); or `nil`;
  - `resolution`: the spacing of the rows as served (seconds, or a name such as `:minute`), or `nil`;
  - `capped`: whether the source stopped short of the window it was asked for, `false` by default;
  - `stale`: whether the source answered from a store it could not refresh, `false` by default (macaw_data#148). A source whose upstream failed and that serves its last good answer says so, `stale: true`, so a reader can draw the answer as stale, never as live (macaw_component 02 §2's `stale` drawn state, which macaw's fetch picks from it). It is a fact of this one answer, as `capped` is, not a capability in `supports`: the source knows it could not refresh, so nobody compares `origin.as_of` against a freshness threshold. `note` may say why, for a person;
  - `reduced_by`: who brought the rows within budget: **`:source`** (the source honored the budget) or **`:runtime`** (Macaw reduced a pooled delivery to this reader's budget, finished a budget the source didn't honor, or clamped a budget to the host ceiling); `nil` when nobody had to. A component that draws fewer rows than it was handed says so in its own drawn state ([macaw_compose 05](https://github.com/dcoai/macaw/blob/main/spec/05-components.md#components-states)), not in the delivery;
  - `reduced_with`: the reducer that shaped the rows, `{name, count}` (§2.4, macaw_data#246): finishing's, or a source's that names `:budget` and reduced them itself, `reduced_by: :source`; `nil` when no reducer did (none needed, an ordered head, a cut to the ceiling);
  - `ordered`: who put the rows in the request's `order` (§2.3, §2.4): **`:source`** (the source served its first rows in it), **`:runtime`** (Macaw ordered every row the source served and kept the first), **`:sample`** (Macaw ordered rows the source had already cut, its `reduced_by: :source` or `capped`, so they are in the order but need not be the first in it); `nil` when no order was asked;
  - `params`: the parameters it was answered for, a map, `%{}` by default;
  - `note`: a line for a person (`"coarsened from raw"`), or `nil`;
  - `position`: for a snapshot taken for a push subscription, the number of the last increment it reflects, a non-negative integer (`0` for none); `nil` for any other answer (§4.1);
  - `complete_until`: a value of the window field, a time or a number, below which the source expects no further change, or `nil` for no claim (§4.4).
- **`origin`**: `%{source: name, request: digest, as_of: time}`, the source, a digest of the request (`Macaw.Base.Encoding.digest/1` of it), and the `DateTime` it is as of when used, else `nil`; or `nil`.
- **`retracted`** and **`replace`**: the changes a pushed increment carries beside its inserted rows (§4.2), `[]` by default.

**`new/2` answers `{:ok, delivery}` or every fault, `{path, reason}`** (macaw_data#114, [00 §5](00-overview.md#data-errors)), in the order of the fields; `new!/2` raises `Macaw.Data.Error` in `format_error/1`'s words:

| Fault | Meaning |
|---|---|
| `{[:rows], :delivery}` | a delivery of a delivery |
| `{[:rows], {:type, :rows}}` | rows of no shape a source has |
| `{[:rows \| path], reason}` | a column map's columns of unequal length, or a tensor of rank other than 1 or 2: `Table.source/1`'s fault (§1.1), told without reading a value |
| `{[key], :unknown_key}` | an option that is not a delivery's (`{[:opts], {:type, :keyword}}`: options that are not a keyword list) |
| `{[:served, fact], :unknown_key}` | a fact that is not a served fact (`{[:served], {:type, :keyword}}`: served facts that are neither a keyword list nor a map) |
| `{[:served, fact], reason}` | a value the fact does not take: `window` `{:type, :window}`, `capped` and `stale` `{:type, :boolean}`, `reduced_by` and `ordered` `{:enum, values}`, `reduced_with` `{:type, :reducer}` (no `{name, count}`, `name` an atom or a string and `count` a positive integer, nor `nil`), `params` `{:type, :map}`, `note` `{:type, :string}`, `position` `{:type, :non_neg_integer}`, `complete_until` `{:type, :instant}` |
| `{[:names], {:type, :names}}`, `{[:types], {:type, :map}}` | names that are not atoms or strings; types that are not a map |
| `{[:schema], {:type, :version}}`, `{[:origin], {:type, :origin}}` | a schema that is not a version; a malformed origin |
| `{[:retracted], {:type, :list}}`, `{[:retracted, i], {:type, :row}}` | retracted rows that are not a list, or not row maps |
| `{[:replace], {:type, :list}}`, `{[:replace, i], {:type, :replacement}}` | replacements that are not a list, or a malformed range replacement |

visualize's `Visualize.Data.Delivery` holds these facts flat, with `reduced_by: :feed | :visualize` and no `served` or `origin`; mapping them at adoption is visualize's.

**Absence is never zero:** a source never fills a gap with 0, and a delivery's table keeps every gap `nil` (§1.1). (metresis.md C1.)

```test:delivery-table
a delivery reads rows, columns, keyword columns and a table as rows, empty?/1 answering; a table passes as it is; table/2 packs with the delivery's types, and a value its type doesn't hold is table/2's fault, not new/2's; a value of no source shape and a delivery of a delivery are refused
```

```test:delivery-rows-values
rows/1 of a delivery new/2 built is {:ok, rows}; rows a hand-built delivery holds that Table.source/1 refuses are its faults under [:rows], from rows/1 and named_rows/1, and rows!/1 raises them as Macaw.Data.Error; empty?/1 of such a delivery is false
```

```test:delivery-rows-as-given
50,000 tuple rows read back the same term through rows/1 and Table.rows/1; integers, naive times, ISO strings and a sparse row read back unchanged; only the packed table normalizes
```

```test:delivery-tuple-rows
tuple rows and a tensor read back as given; named_rows/1 and table/2 name them by names (or table/2's names:); without names named_rows/1 answers {[:names], :required}, and with too few it answers the fit; named_rows!/1 raises either
```

```test:delivery-table-unnamed
table/2 of tuple rows or a tensor without names is the fault {[], :unnamed} at the rows' path, never an empty table, and table!/2 raises it in words; rows that do not fit the names are {[:names], reason}, as named_rows/1 answers
```

```test:delivery-absence
for generated values with gaps, every gap reads back nil through the delivery's table, and only the gaps
```

```test:delivery-served
served holds the window, resolution, capped, stale, reduced_by (source or runtime), reduced_with (a reducer and its count, or nil), ordered (source, runtime or sample), params and note, with their defaults; visualize's feed and visualize reductions, a one-element window and every other bad fact are refused
```

```test:delivery-stale
served.stale is false by default and takes true, beside a note; any value but a boolean is {[:served, :stale], {:type, :boolean}}, worded "not a boolean", and new!/2 raises in those words
```

```test:delivery-box
a box window over a point field takes four bounds, may cross the antimeridian, and refuses latitudes out of order or range, a longitude out of range, a missing or an extra bound
```

```test:delivery-schema-origin
a delivery names the schema's version, never the schema; its origin is the source, the request's digest and as_of, nil by default; malformed versions and origins are refused
```

```test:delivery-faults
for generated rows and options, good and bad, new/2 never raises: it answers {:ok, delivery} or every fault, a {path, reason} format_error/1 words; new!/2 raises Macaw.Data.Error in those words
```

## 4. Push {#sources-push}

**A push is the source's changelog** (§2.5). Push is optional and declared (`:push` in `supports`). A pushing source implements `subscribe(source, pid)`, answering `{:ok, ref}`, and `unsubscribe(source, ref)` (§2); `Macaw.Data.Source.subscribe/2` answers `{:error, :no_push}` for a source that doesn't. It sends the subscriber three messages, each tagged with that reference (`Macaw.Data.Source.Push.schema_message/2`, `snapshot_message/2`, `increment_message/3`):

```
{:macaw_source, ref, {:schema, schema}}            first, and again whenever the schema changes
{:macaw_source, ref, {:snapshot, delivery}}        the relation, as of its served.position (§4.1)
{:macaw_source, ref, {:increment, seq, delivery}}  the changelog's change numbered seq (§4.1)
```

The subscriber holds a `Macaw.Data.Source.Push`, a value, not a process: `receive/2` takes each message, `:ignore` for one not under its reference; `snapshot/2` takes a snapshot the holder fetched (§4.1); `drain/2` applies what is buffered; `held/1` is the relation as it stands, the integral of the increments (§2.5); `refetch/1` is `nil`, or why the holder must fetch a snapshot.

**A holder reads a `Push` through its functions, never its fields** (macaw_data#123): `take_errors/1` answers `{errors, push}`, the errors recorded since they were last taken, in the order recorded (a gap, §4.1; a schema `describe` could not answer; a change's fault, §4.2; rows that don't pack, `{:table, faults}`), and the push holding none, so a subscription that lives long holds only what its holder has not read. Taking them changes nothing else. **At most the newest 1,000 errors are held** (macaw_data#364). Who knows the bound? Nobody needs to: errors are held for a holder to read, a holder that takes them after each drain is never near it, and one that never takes them gains nothing from the 1,001st, so the bound is the system's, fixed, not a setting. Past it the oldest are dropped and counted, and `take_errors/1` then answers `{:dropped, n}` first, how many were lost, before the 1,000 kept in the order recorded, so what was lost is said, loudly, never silently. They are held newest first, each drain putting its own before those held, so a drain costs its own errors and never those not yet taken, and `take_errors/1` reverses them once; the list is cut back to 1,000 only once it holds twice as many, so a drain's share of the cut is a constant. A drain recording one error costs 1,014 reductions and 1,201 words on the Elixir path with 10 errors untaken and the same with 10,000, where joining its error after those held cost 1,183 and 21,207 with 10,000, and held all 10,000. `pending?/1` is whether `drain/2` has anything buffered to apply: a snapshot or an increment received or handed in since the last drain, or increments held back waiting on a gap, which apply once the numbers before them or a snapshot arrive (§4.1). A schema message is cached as it is received, so it leaves nothing pending.

**Its cache, its position and a drain's count are read the same way** (macaw_data#202). `cache/1` is the `Schema.Cache` the subscription resolves versions through, which a holder describing the source again hands to `new/3`'s `cache:`. `position/1` is the number of the last message taken, a snapshot's position or an increment's number, consumed whether or not its changes applied (§4.1), `0` before any. `drained/1` is how many snapshots and increments the last `drain/2` applied, each taken and merged with no fault recorded for it. Not counted are:

- a repeat and a stale snapshot, which `ignored` counts;
- a message whose taking recorded a fault in the errors, so an increment with any faulted change among them;
- increments still waiting behind a gap.

An increment applied once its gap fills counts in the drain that applies it. The count is `0` before any drain, and each drain counts afresh.

**A drain says which chunks it changed** (macaw_data#378): `changed(push)` answers `%{changed: [{id, version}], dropped: [id]}` for the last drain, with what any `trim/2` since dropped: each chunk held now whose `{Chunk.id/1, Chunk.version/1}` was not held when the drain began, and each id held then and not now, each once, in no set order. It is what comparing the holding's chunks before and after finds, learned as the drain goes, from each increment's `Table.apply_changed/2` answer (§1.1.4), the chunks the limit's trim drops and, where a snapshot is taken or the holding is laid again under a new schema, every chunk of both. So a holder that publishes or routes new chunk versions (macaw#108) reads them from the drain, never by comparing every chunk. Before any drain it is `%{changed: [], dropped: []}`. From the same changes each held chunk's routing version moves: `write_seq(push, id)` counts the drains that changed the chunk of id `id`, `nil` for one not held (§1.1.3).

```test:push-write-seq
for generated holdings and drains of increments (insertions, retractions) and snapshots, with trims between, each held chunk's write_seq/2 moves by one exactly on each drain that changes it and never otherwise, a chunk laid new starting at 1, a chunk dropped by a drain or a trim having none
```

```test:push-changed
for generated holdings in event time and by row count at a limit, and drains of several increments (insertions in order and late, retractions, range replacements) and snapshots, with gaps, changed/1 is exactly the difference between the holding's {id, version} chunks before the drain and after it, and after a trim/2 that follows
```

**A holder whose window slides trims its holding** (macaw_data#123): `trim(push, from)` answers `{:ok, push}` without the held chunks wholly before `from` in the window field's order, or `{:error, [{[:from], {:type, type}}]}` for a `from` not of the window field's type (a time of any kind for a `:time` field, compared on the instant scale, §2.4; a number for a `:number` one); `trim!/2` raises.
- **Only whole chunks are dropped:** each chunk whose every window value is before `from`, through `Table.trim/2` over those chunks' rows (§1.1.1), so nothing is copied or cut and every chunk kept is the same chunk, by id and version (§1.1.3). A chunk straddling `from` is kept whole, since finishing trims its rows (§2.4). The held rows are in the window field's order (a row of no window value last), so what is kept is a suffix holding every row at or after `from`.
- **A chunk's last value decides** (macaw_data#201): since the held rows are in that order, a run is wholly before `from` exactly when its last value is before `from`, and a last value of none keeps it. So a trim reads one value of each chunk it walks, costing the chunks and never the rows in them. A trim that drops one chunk and reads another of 8,192 rows is under 5,000 reductions.
- **The served window is narrowed, never widened:** it starts at `from`, or at the held start where that is later. Its upper end and `complete_until` (§4.4) are unchanged. A box (§3) has no start to narrow, so it stays as it is, while the chunks still drop (macaw_data#177).
- **It is a no-op** when nothing is held, when the schema has no window field, for a `:point` window field, which has no order, and for a `nil` `from`, an open start.
- **The trimmed start is kept,** and a change before it is counted rather than refused (§4.2).

```test:push-trim
a trim drops the chunks wholly before from and keeps every other by id and version, a straddling chunk whole; the served window starts at from or the held start, its upper end and complete_until unchanged, never widened by an earlier from or a second trim; a time window trims by instant whatever kind from is; nothing held, no window field, a point window field and a nil from are no-ops, a from of the wrong type a fault; for generated holdings, spans and froms the kept rows are a suffix of the held holding every row at or after from, its chunks the held chunks
```

```test:push-trim-last-value
for generated holdings of number and time window fields, every kind of time and mixed kinds, through insertions, late insertions, retractions, range replacements, settled deltas, earlier trims, rows of no window value and runs that are views of a chunk, a trim keeps exactly what reading every value would; a settled chunk's delta is read through, its last row retracted or placed; a trim dropping one chunk and reading another of 8,192 rows is under 5,000 reductions
```

```test:push-trim-box
a trim of a holding whose served window is a box answers, the box unchanged, the chunks wholly before from dropped and the trimmed start kept; for generated deliveries with box windows, trim/2 after drain/2 answers and never raises
```

**`Push.new/3` checks its options' values** (macaw_data#177), every fault at once, so a value it can't use fails at the call and not at a later drain: `cache` a `Schema.Cache`, `{[:cache], {:type, :cache}}`; `limit` an integer, `{[:limit], {:type, :integer}}`, where `0` or below holds nothing; `lateness` `nil`, a number or a well-formed `Duration`, `{[:lateness], {:type, :lateness}}`; `chunk_span` `nil`, a positive number or a positive `Duration` of fixed length, `{[:chunk_span], {:type, :chunk_span}}`. `new!/3` raises those faults. `new/3` knows no schema, so a value of the wrong kind for the window field (a number span over a `:time` field, a `Duration` lateness over a `:number` one) is judged where it is used: `{:table, faults}` and `{:lateness, :incompatible, claim}` in `errors`. A `Description` holds a stricter rule than `new/3` for `lateness`, a non-negative number or a `Duration` by its field, since it has the schema.

```test:push-options
new/3 refuses a cache, limit, lateness and chunk_span it can't use, by path, every one at once, and new!/3 raises those faults; a limit of zero or below holds nothing, a negative lateness and a Duration of any sign or length are kept and drain; a Duration holding no integers is refused for both; for generated options, a push new/3 accepts never raises from drain/2 or trim/2
```

```test:push-accessors
take_errors/1 after a gap, rows that don't pack and an unresolvable version gives them in that order and leaves none, taking again gives none, and nothing else changes; pending?/1 is false when new, after a schema message and after a drain, and true after a received or handed-in snapshot, a received increment, and while an increment waits on a gap until the snapshot that fills it is drained
```

```test:push-readers
cache/1 is the cache new/3 was given and grows with a pushed schema; position/1 is 0 when new and the last number taken after a snapshot, an applied increment and a faulted one; drained/1 is 0 when new, counts a snapshot and in-order increments, does not count a repeat, a stale snapshot, an increment whose rows don't pack, one with a faulted retraction among applied rows, or one waiting behind a gap, counts every increment a filled gap releases in that drain, and starts afresh each drain
```

- **The handshake sends the schema first,** so an increment naming its version resolves from the cache without asking the source.
- **An increment's rows are insertions, merged by the window field.** Its rows after what is held are appended and its late rows placed among the held, every one of them: rows are not deduplicated (§4.1). The rows stay ordered by the window field, and the served window grows to cover them: with none served yet, as after a snapshot, from the earliest value held to the latest held or inserted, the first of equal values (`Window.earliest/2` and `latest/2` over them), read from the window column's positions where they lie (macaw_data#204). A schema with no window field keeps the newest `limit` rows (100 000), marking the delivery `capped` when it drops any.
- **A drain costs the rows it brings** (macaw_data#204): an increment in the window field's order is joined after the open chunk's rows (§1.1.4), so on the live loop's holding (50,000 readings, two number columns, chunks of 8,192 seconds) a 1,000-row drain is under 300,000 reductions however full the open chunk is, and the first after the snapshot under 350,000, its window's ends read from the holding's first and last runs (macaw_data#383); a late one costs the held rows after the first it moves, under 430,000 from 500 seconds before the last row of a nearly full chunk. Each row's window value is read once, for its slot and its place (§1.1.4), and an increment's keys are matched to the header once, not each row's against every column (macaw_data#215). A holding aligned by row count (no window field, a `:point` window, a number window with no span) joins an increment's rows after its last chunk's the same way (macaw_data#233): a 1,000-row drain into 6,000 held rows is under 320,000 reductions with a number window, under 210,000 with none, and grows with the rows held only by hashing the chunk again. **What a drain costs per chunk held is about one reduction** (macaw_data#407): it reads that each view is a whole chunk, and nothing else of a chunk it doesn't write (§1.1.4). The first drain after a snapshot reads its window's ends from the holding's first run and its last runs, cut from the holding's end. So a source manager's holding of hundreds to thousands of chunks costs a one-row change about what the live loop's does. Into 1,000 chunks of 10 rows, a one-row drain into the last chunk costs 4,691 reductions against 3,643 into 32, and the first after a snapshot 5,027 against 3,979 (50,205 and 57,524 at 1,000 before, some 50 a chunk held). A row opening a new slot, a late row, a retraction and a range replacement into 1,000 chunks each cost under twice the same into 32.
- **The holding is as stale as the last answer applied** (macaw_data#148): a snapshot's `served.stale` becomes the holding's, and an applied increment's replaces it, since a source that pushes a change answers as of that change. An increment that is not applied (at another resolution, §4.3) leaves it as it was.
- **Each served fact the holding carries has one rule** (macaw_data#279), so a reader of `held/1` (and a `Macaw.Data.Monitor` reader finished from it, §6.3) is told what the source last said:
  - **`note` is the last applied answer's, as `stale` is:** a snapshot's becomes the holding's, and an applied increment's replaces it, one stating none clearing it. A note is a line about one answer, often why it is stale, so a live increment after a stale snapshot noting "upstream down" holds `stale: false` and no note; a source whose answers stay coarsened or stale says so on each. An increment not applied leaves it as it was.
  - **`capped`, `reduced_by`, `reduced_with` and `params` are the snapshot's:** they say what was done to the rows the snapshot answered and what it was asked, which an increment, asked no window, budget or reducer, does not change, so an increment's own are not read. A holding is thinned (§4.2) until the next snapshot, and a schema with no window field is also `capped` once the limit drops a row.
  - **`ordered` is none:** the holding keeps its rows in the window field's order (§2.6), never a request's, from the snapshot on.
  - **`window`, `resolution`, `position` and `complete_until`** are as §4, §4.3, §4.1 and §4.4 say: grown, the subscription's, the last taken and the latest claim.
- **Pushes between two pulses are coalesced:** they buffer, and one `drain/2` applies them all, in their numbers' order (§4.1), whatever the push rate.
- **`drain/2` answers every delivery `Delivery.new/2` accepts** (macaw_data#166). A delivery checks its rows' shape, not that they can be read by name, and tuple rows without `names:` read fine unnamed; a push reads by name, so `Delivery.named_rows/1`'s faults (`{[:names], :required}`, `{[:names], {:width, n, width}}`, `{[:rows], {:type, :rows}}`) are `{:table, faults}` in `errors`. A snapshot so refused leaves what is held and the position as they were. An increment so refused consumes its number (§4.1) and applies nothing: its rows, its `retracted` and `replace`, its `complete_until` and its `stale` alike. So does an increment under a schema the rows held don't pack under: the held rows keep their schema, as `{:table, faults}`. A value of no kind its field takes is a packing fault; a retraction of one is `{:retract, :not_held, row}`.
- **An unknown schema version falls back to `describe`,** asked once through `Macaw.Data.Schema.Cache.resolve/4` and cached. An increment whose version can't be resolved is dropped and its reason kept in `errors`.

(visualize.md C1; metresis.md C1. The merge is visualize's `Visualize.Feed.Monitor`'s, whose message tag was `:visualize_feed`.)

```test:drain-chunk-term-cost
a one-row change into 1,000 chunks of 10 rows costs at most 2.5 times the same into 32: a drain into the last chunk, its window stated and not (the first after a snapshot, which reads the window's ends), a row opening a new slot, a late row into the middle chunk, a retraction and a range replacement, measured on the Elixir path
```

```test:push-drain-cost
on the live loop's holding, a 1,000-row drain into a nearly full open chunk is under 300,000 reductions and at most 80,000 more than into a nearly empty one, and the first after the snapshot is under 350,000; a late one from 500 seconds before the last row of the nearly full chunk is under 430,000; for generated holdings of times of several kinds and precisions, or of integers and floats, the served window after a snapshot and an increment is the fold of every value's ends, the first of equals
```

```test:push-unread-rows
a snapshot of tuple rows without names is {:table, [{[:names], :required}]} in errors, holding nothing and moving no position; an increment of them is the same fault, its number consumed, and nothing of it applied, neither its retractions, its complete_until nor its stale; tuple rows of another width than their names are {[:names], {:width, n, width}}; named tuple rows apply; an increment under a schema the held rows don't pack under is {:table, faults}, the holding unchanged; for generated deliveries of row maps, tuple rows with and without names, column maps, tables and other lists, with values of any kind and extreme numbers and resolutions, drain/2 answers a push and never raises
```

```test:push-handshake
a subscription's schema message arrives first and is cached, so its increments drain without describe; a message under another reference, or of another shape, is ignored
```

```test:push-unknown-version
an increment naming an uncached version asks describe once and caches it; a version describe cannot answer drops the increment and keeps the reason
```

```test:push-merge
increments merge by the window field, newer appended, late placed, an identical row held again, the served window grown; with no window field the newest rows to the limit, capped; for any split, and any increment repeated under its number, each row once in time order
```

```test:push-stale
a stale snapshot makes the holding stale; a fresh increment clears it and a stale one sets it again; an increment at another resolution, not applied, leaves it; a fresh snapshot clears it
```

```test:push-note
for generated snapshots and increments, stale or not, with notes or none, applied or at another resolution, the holding's stale and note are the last applied answer's; an increment's capped, reduction and params are not read and the snapshot's are kept; an ordered snapshot's holding states no ordered; a push source noting its staleness passes the kit's push and monitor checks, and a monitor reader's note follows its increments
```

```test:push-coalesce
fifty pushes buffer without a merge, and one drain merges them all in order
```

### 4.1 Numbering and the handoff {#sources-push-numbering}

**Each increment carries a sequence number,** a positive integer, increasing by one per subscription from `1`. Idempotence and order are the increment's, never the row's:
- **A repeated or older increment is dropped whole,** one at or below the position held, and counted in `ignored` (`:repeat`). Redelivery is harmless.
- **Rows are not deduplicated.** Two identical rows are two rows of weight 1 (tally taps), so an increment's row is held even when an identical row is held already.
- **Increments apply in the order of their numbers.** Retraction matching and replacement depend on what is held, so the changelog is not commutative.
- **A gap is a lost message.** BEAM delivers messages between two processes in order, so an increment numbered past the next one means some never arrived. It is held back, unapplied. A gap is judged when a drain ends, so increments that arrive out of order between two drains apply in order and leave none; one that remains is recorded in `errors` as `{:gap, from, to}`, the missing numbers, once, and `Push.refetch/1` answers it until a snapshot is taken or the missing increments arrive.

- **A run of increments that only insert is applied as one change** (macaw_data#375). Increments numbered one after another, none retracting, replacing or stating a `complete_until` (which moves the bound later ones are judged by, §4.4), all of one schema version and resolution, into a holding in event time whose served window is set, are each resolved, read by name and judged by themselves (their faults, their lateness, their count in `drained/1`), and their insertions applied at once. A run is cut before any other increment, and one whose rows don't pack is applied one increment at a time. The holding, its served window and `changed/1` are what applying them one by one leaves, every chunk as read with its id and digest, and the position, `stale` and `note` are the last increment's. Change capture delivers this shape, many small increments between drains: 1,000 one-row increments cost a drain about three 1,000-row increments, not 1,000 merges.

**The snapshot hands off to the stream by position.** A snapshot taken for a subscription states the position it reflects in `served.position` (§3): the number of the last increment it includes, a non-negative integer, `0` for none; `nil` for any answer not taken for a subscription. A source sends one with `snapshot_message/2`, on subscribe or on resubscribe. A holder fetches one after a gap or a resolution mismatch, naming the subscription's reference in the request (`subscription:`, §2.3, `nil` by default), and hands it over with `Push.snapshot/2`.
- **It replaces what is held,** as the full replacement it is (§2.5), and the position becomes its own. **A snapshot may arrive packed** (macaw_data#383): one whose rows are a `Table` of the schema's columns is held from its columns, no row map built, where they are in the window field's order (a missing value last); in any other order its rows are read and sorted as maps are. Either way the holding is the one the same rows given as maps make. **The window's ends are read from the holding's ends:** the first drain after a snapshot that states no window takes them from the holding's first run and its last runs holding a value, the holding being in the window field's order, so no drain reads every value for them; they are the least and the greatest value held, each the first of its equals, as `Table.extent/2` answers.
- **Increments at or before its position are dropped** (`:repeat`); later ones apply in order, those held back included.
- **A snapshot older than the position held is dropped whole** (`:stale_snapshot`): it was taken before increments already applied. One that states no position is `{:snapshot, :no_position}` in `errors`, and not applied.
- So **no increment is applied twice or lost** while a snapshot is in flight.
- **Before any snapshot, the relation is empty at position `0`,** so a source that sends no snapshot numbers its first increment `1`, applied to nothing.
- **`Push` is a value, so the holder refetches.** `Push.refetch/1` is `nil`, or why the holder must fetch a snapshot.

**Nothing raises; everything is recorded.** `errors` lists each fault, in order, with its reason, the terms §4.1–§4.4 name; `ignored` counts what was dropped harmlessly, by reason (`%{repeat: n, stale_snapshot: n, unheld: n}`). A fault never fails the rest of its increment.

```test:push-run
for generated changelogs of insertions in order and late, retractions, range replacements, settled claims and rows a column refuses, in order, with a gap and with a repeat, delivered before one drain, every chunk as read with its id and digest, the served window, the position, the ignored counts, the drained count and the errors equal draining after each message, the gap a drain leaves open aside
```

```test:push-run-cost
1,000 buffered one-row increments into a 50,000-row holding cost one drain under 4 times one 1,000-row increment, measured on the Elixir path
```

```test:push-handoff-ends
for generated snapshots of number and time window values with missing values and ties, under spans of 1, 4 and 10, the first drain's window is the holding's extent; a snapshot given as a packed table, in the window field's order or not, is held chunk for chunk, served and errors alike, as the same rows given as maps
```

```test:push-numbered
a redelivered or older increment is dropped whole and counted, increments arriving out of order apply in the order of their numbers, and two identical rows are both held
```

```test:push-gap
a gap in the numbers is recorded with the missing numbers and answered with a refetch; the increments after it are held back, and apply after the snapshot that fills it
```

```test:push-handoff
over generated interleavings of a snapshot and the stream, a snapshot's own position and stale snapshots, no increment is applied twice or lost: the held rows equal the snapshot's plus every later increment's
```

```test:delivery-position
served holds a snapshot's position, nil by default, zero allowed; a negative or non-integer position is refused
```

```test:contract-request-subscription
a request names the subscription it is a snapshot for, nil by default, and refuses one that is not a reference
```

### 4.2 Retractions and range replacements {#sources-push-changes}

**A pushed increment carries its changes beside its inserted rows** (§3): `retracted`, a list of row maps withdrawn, and `replace`, a list of range replacements, each `%{from, to, identities, rows}`; both `[]` by default, and a snapshot carries neither. `Delivery.new/2` checks their shapes and answers a fault (§3) for a retraction that is not a map, a replacement with another key, `identities` neither a list nor `nil`, or `rows` not a list of maps; a replacement's missing keys take `nil`, `nil`, `nil` and `[]`.

**`retracted`: rows withdrawn from what is held.** Identity names an entity, not a row (§1.4): a series or a host. Several held rows can share an identity and an instant (tally taps, label sets collapsed into one entity, duplicate readings), so a retraction matches in steps:
1. **By identity and the window-field value the row was held at:** its old value, when an edit moves the row. That locates the row, and in the chunked table its chunk (§2.6).
2. **By the fields it names beyond those,** each equal to the held row's. A retraction may name only its identity and window fields; where several held rows remain, it names enough of them to choose.
3. **The rows left must be one group of identical rows,** and one copy is retracted per unit of weight: a row retracted twice in one increment withdraws two copies, and two identical taps with one retracted leave one.
- **With no identity declared,** a retraction matches by the whole row, one copy per unit of weight.
- **What is recorded in `errors`,** never applied to a guessed row: a retraction of a row not held (`{:retract, :not_held, row}`); one whose identity is held only at another window value (`{:retract, :moved, row}`); one that can't tell distinct rows apart (`{:retract, :ambiguous, row}`).
- **A thinned holding may lack rows.** Where what is held came from a delivery that was `capped` or reduced to a budget (`reduced_by` set), a retraction naming an unheld row, or one held only at another window value, is a no-op counted in `ignored` (`:unheld`), not an error. Against a complete holding it stays a recorded fault.
- **A trimmed holding has dropped rows on purpose** (§4, macaw_data#123). After `Push.trim/2`, the push keeps the trimmed start, the latest of its trims. A retraction naming a row before it that is not held, or held only at another window value, is a no-op counted in `ignored` (`:trimmed`), not an error; one naming a row still held (in a chunk kept whole across the start) is applied. A replace range wholly before it (its `to`, exclusive, at or before the start) is counted `:trimmed` and not applied, since what it replaces was dropped. A late insertion before the start is still placed, as data the source sent, and the next trim drops it. A change at or after the start applies as before. A snapshot taken replaces the holding and clears the trimmed start.

**`replace`: a range replacement.** Each says that over `[from, to)` of the window field (`from: nil` from the start, `to: nil` open-ended), limited to `identities` (a list of identities as `Schema.identity/2` answers them, `nil` for every one), the relation is exactly `rows`.
- **As a change,** it is a retraction of everything held in the range plus an insertion of `rows`. The receiver computes the retraction from what it holds, so the source never has to remember what it sent. A rollup rebuild ("from T onward, exactly these buckets") and retracting a post with months of backfill are each one replacement.
- **Inside a replaced range, the replacement is the whole truth for that increment.** Any other row insertion or retraction in the same increment that falls inside it is `{:conflict, row}` in `errors`, and not applied; a replacement's own row outside its range or identities is `{:outside, row}`; a replacement overlapping another of the same increment is `{:overlap, range}`, and not applied.
- **A row with no window value** lies inside only a range open at both ends. A schema with no window field takes only that range; any other is `{:replace, :no_window_field}`.
- **A full snapshot is the limit case:** the whole range, every identity (§2.5).
- **What it costs is where it falls** (macaw_data#379). A range wholly covering a slot, every identity, is a chunk swap: the chunk is dropped and the slot's rows, packed once with the increment's (§1.1.4), are its new chunk. A range reaching part of an open chunk takes its rows out by bisection over the window column and cuts the rest where the columns lie, the chunk not written at all where the range takes nothing, and its rows are inserted as any increment's are; part of a settled chunk is a predicate delete (§1.1.4). So **a detector aligns its ranges to slots where it can**: a range of exactly one slot is one chunk swapped, where the same rows straddling two cut and join both chunks (measured 2026-11-19 on settled chunks, 2,921,169 reductions against 4,491,559).
- **Downstream,** a derived source receives the replacement as it is: it is part of the changelog's vocabulary. A consumer that needs a plain Z-set computes it against its own held state.
- **Changes to aggregated or thinned rows go through `replace`.** A source sends a changed bucket as a `replace` over that bucket's span, limited to its identity, which applies whatever the reader holds.

**The order within an increment:**
1. row retractions;
2. range retractions;
3. insertions: the replacements' rows and the increment's other rows.

So an update, even one that moves a row, is one increment.

```test:push-retract
a retraction matches by identity and held window value, then by the fields it names, one copy per unit of weight: of two rows differing in one field exactly the named one, of two identical rows one; with no identity by the whole row; a row not held, one held only at another window value and one that can't tell rows apart are each recorded and change nothing
```

**A retraction is found by its identity, not by a scan** (macaw_data#324). The holding keeps an index from each identity (§1.4) to the chunks holding a row of it. **It is built the first time a drain retracts** (macaw_data#373), from the identity columns where they lie, and again only once the holding is replaced or its fields change and a drain retracts, so a holding that only appends holds none; **and it is held packed, off the heap**: the distinct identities' encodings sorted end to end in one binary and bisected, each one's chunks as ordinals in another, the distinct chunk ids beside them, one a chunk, and the changes since it was packed beside it until they reach an eighth of its entries, when they are packed in. So a holding's heap is independent of its rows whether or not it retracts: macaw_live's reference board of 50,000 rows holds 1,643 words and 1,767 after a retraction, against 503 and 587 at 500 rows, its further chunks' references alone (485,983 and 5,417 with the index a map on the heap, an entry a row). The first retracting drain of 50,000 rows builds it, 1,220,208 reductions on the Elixir path, once; a lookup bisects the keys, so 1,000 retractions into the first 10 of 100 chunks cost 1,939,859, against 1,909,602 at 10 chunks. Every change keeps it in step: a retraction, a replacement, an insertion, the oldest rows dropped for `limit`, and a trim (§4), which so also costs the rows of the chunks it drops. A holding laid in event time needs none, since a retraction's slot names its chunk (§1.1.4).
- **A retraction naming its whole identity is a lookup.** It reads only the chunks the index names (with a chunk span, the chunk of its slot), and in each only the rows its identity columns hold it at: a number identity's int64 or float64 buffer is searched for the bytes the value packs as, and a category identity's dictionary codes for its value's code (macaw_data#342). **No identity decodes its column or its dictionary a retraction** (macaw_data#361): a value's code is found in the dictionary's strings where they lie, its bytes matched in their data and the match placed by bisecting their offsets, and the chunk's codes are read once a drain, each to its slots; every other identity, text, binary, a mixed number column, a category beside booleans and every identity of several fields, is answered from a lookup of each key to its slots, read once a drain from the chunk's identity columns (text and binary from their offsets, each string a slice of its data) and held while the drain matches its retractions, since the chunks stand as it found them until the last is matched. A row found is read alone: a few slots of a dictionary read the strings their codes name, not the dictionary. 1,000 retractions from a 10,000-row table cost 1,471,217 reductions by a dictionary identity and 568,274 by a text one on the Elixir path (96,421,455 and 110,557,507 decoding the dictionary or the column a retraction). The rows an increment withdraws from an open chunk are then cut from its columns where they lie, once, every form but a number union gathered (§1.1.4, macaw_data#342, #362); the chunk is byte for byte the one packing them builds.
- **So an increment costs its changes and the chunks they rewrite, never the rows held.** One of k changed rows costs k lookups and the chunks it writes again, each hashed again (§1.1.2) and so at most `chunk_rows/0` rows. One changed row of macaw_live's 2,500-row board costs under 40,000 reductions, and of a 250,000-row one under 100,000; the scan cost 464,533 and 19,153,331, about 76 a held row. Two holdings whose chunks hold the same rows cost the same, within 2,000, at 28,816 rows and at 250,000.
- **What is matched is unchanged:** the same rows in the same order, so the same row is retracted, the same faults are recorded and the same chunks are built.
- **A fault costs itself** (macaw_data#344). A drain records each fault once, never copying those before it, so a burst of faults, in one increment or one in each of many, costs the same a fault however many there are: 500 or 4,000 retractions of identities never held cost within 15 % of each other a fault, in reductions and in words. Each drain's errors follow those not yet taken, in the order recorded, and a holder takes them (§4).
- **Without an identity, the scan stays.** Under a schema that declares none, a retraction is matched by reading every row of the chunks it can be in: every chunk, or with a chunk span its slot's. So is a retraction that lacks a value for an identity field. There is nothing to look up. Telling a moved row from one not held, a fault's path, searches every chunk's identity columns under a chunk span, since a slot names only its own chunk.

```test:push-retract-identity
for generated holdings with no window field (a number identity, a number and a category, a category), with a number window laid in slots and one laid by row count, and with no identity, of one chunk and of more, and generated increments of retractions (whole rows, an identity alone, an identity as the float equal to it, one never held, a changed or moved row, none), replacements and insertions, capped and thinned holdings and a limit reached, every chunk drain/2 holds is byte for byte what reading every row builds, and its errors and unheld counts are the same; the index the holding keeps is the one built from what it holds, after every drain and every trim
```

```test:retract-identity
for generated holdings in slots and by row count, settled and open, with an identity of every form (int64, float64, mixed numbers, a dictionary with and without booleans and with the empty string, strings that are each part of another, text, binary, a category and a number, text and a number), and retractions of held rows, of an identity alone, of one never held and of generated rows, with insertions, Table.apply/2 and apply_indexed/3 build every chunk byte for byte as the reference does, with its faults and unheld count, and the index kept is the one built from the rows held
```

```test:retract-identity-cost
1,000 retractions from a 10,000-row table by a dictionary identity cost under 3,000,000 reductions and by a text identity under 1,500,000, each past the first under 2,500, measured on the Elixir path
```

```test:push-index-heap
a holding of macaw_live's reference board of 50,000 rows holds, beyond one of 500, at most 250 words a further chunk, with no retraction and after one that builds its index
```

```test:push-retract-cost
one changed row of a board with a number identity, retracted by it and inserted again after one before it has built the index, drains in under 40,000 reductions at 2,500 rows and under 100,000 at 250,000; at 28,816 and 250,000 rows, whose chunks hold the same rows, the two counts differ by under 2,000
```

```test:push-errors-bound
take_errors/1 answers the errors in the order recorded across generated drains and takes, as before, while 1,000 or fewer are held; past 1,000 the oldest are dropped and the answer begins with {:dropped, n}, then the newest 1,000 in order; taking them starts the count again
```

```test:push-errors-cost
a drain recording one error with 10,000 errors recorded and not taken costs under 2,000 reductions, within 50 reductions and 500 words of the same drain with 10, measured on the Elixir path
```

```test:push-fault-cost
a drain of 4,000 retractions of identities never held, in one increment or one in each of 4,000, costs within 15 % a fault of the same drain of 500, in reductions and in words, its errors those retractions' faults in order; errors not yet taken come first, then a drain's own in order, its gap last
```

```test:push-replace
a replacement equals the row retractions and insertions it stands for on any held state; limited to identities it leaves the others in the range; to nil covers everything from from; a conflicting change inside the range, a row outside it and an overlapping replacement are recorded and not applied; retractions apply before replacements, insertions last
```

```test:push-thinned
after a capped or reduced delivery, a retraction of an unheld row is counted in ignored, not errors; against a complete holding it is an error
```

```test:push-trimmed
after a trim, a retraction of a dropped row and a replace range wholly before the start are counted trimmed in ignored, not errors; a retraction of a row still held in the straddling chunk applies, and so do replaces reaching past the start and after it; a late insertion before the start is placed and the next trim drops it; a retraction of a row never held after the start is still a fault; a snapshot clears the trimmed start
```

```test:delivery-changes
a delivery carries retracted rows and range replacements, both empty by default; a retraction that is not a map, a replacement with an unknown key, a non-list of identities and non-map rows are each refused
```

### 4.3 One resolution per subscription {#sources-push-resolution}

**An increment applies only to a held relation at the same resolution** (`served.resolution`, `nil` equal only to `nil`). A source keeps one resolution for a subscription, fixed when it starts.
- **On a mismatch, nothing is merged.** The increment is `{:resolution, held, given}` in `errors`, `Push.refetch/1` answers the same, and the holder fetches a snapshot at the subscription's resolution (§4.1). The increment's number is consumed, so the snapshot hands off as any does.
- **Nothing is ever merged across resolutions:** rows of one spacing applied to rows of another would silently corrupt the relation (metresis#525).

```test:push-resolution
an increment at another resolution than what is held is not merged, is recorded and is answered with a refetch; the snapshot that follows hands off by position and clears it
```

### 4.4 Settled ranges {#sources-push-settled}

**`served.complete_until` is a watermark the source declares** (§3): a value of the window field, a time or a number, below which it expects no further change, or `nil` for no claim. It is an assertion the source makes on each delivery, not a setting.
- **It means settled, not final.** It marks where changes are expected, and so which results downstream are provisional. A change before it is still accepted, unless a hard bound refuses it (below), and lands in that range's delta (§2.6).
- **It never moves backwards within a subscription.** A later delivery, snapshot or increment, with a smaller value is `{:complete_until, :backwards, held, given}` in `errors`; the held claim is kept and the delivery's changes still apply. A new subscription, a new `Push`, starts afresh.
- **`Push` carries it forward:** what is held states the latest claim.
- **Perfect** when the source knows (a closed range), **heuristic** when it estimates (from its ingestion lag).
- **No `complete_until`, no claim:** the source's data is all provisional. That is always correct, just never settled.

**A description may declare `lateness`, a hard bound** (§2.1, `nil` by default), only for a source that really refuses changes past some age: a `Duration` over a `:time` window field, a non-negative number in the field's units over a `:number` one. Another value is `{[:lateness], {:type, :duration}}` or `{[:lateness], {:type, :number}}` from `Description.new/1`, and a `lateness` with no window field `{[:lateness], :no_window_field}`. The holder gives it to `Push.new/3` (`lateness:`).
- **Where declared,** a change whose window value is older than `complete_until − lateness`, the claim held when the increment is applied, is refused: `{:late, row, bound}` in `errors`. A replacement whose range reaches before the bound (`from` earlier, or `nil`) is refused whole, `{:late, range, bound}`, never clipped.
- **Where not declared, a change of any age is accepted.** metresis declares none.
- **A claim the bound can't be taken from,** a time against a number `lateness`, is `{:lateness, :incompatible, claim}` in `errors`, and bounds nothing.
- **A snapshot is the relation itself,** and is never refused.

**What it serves:** a chart draws the part after `complete_until` as provisional; the chunked table marks the chunks wholly before it settled (§2.6); its cold tier prefers settled chunks.

(Watermarks: Akidau et al., *Streaming Systems*, 2018.)

```test:push-settled
complete_until is carried forward; a smaller one is recorded and the held claim kept while the changes apply; a new subscription starts afresh; with none there is no claim
```

```test:push-lateness
a change of any age is accepted without lateness; past a declared bound a row is refused with its reason and a replacement reaching past it refused whole; a snapshot is never refused; a description's lateness is a duration over a time window field, a number over a number one, and refused with no window field
```

```test:delivery-complete-until
served holds complete_until, a time or a number, nil by default; any other value is refused
```

### 4.5 Change detectors {#sources-detectors}

**A source with no change events of its own is given them by a detector** (dco-tek/macaw/macaw#108): a value that polls something cheap and answers change notices (§5.1) for what moved, which a source manager applies as refreshes of exactly that (§6.4.4). A plain SQL table, a directory of files, a log with change times: each can be detected without being re-read.

- **`Macaw.Data.Source.Detector` is the behavior:** `init(source, context, opts)` answers `{:ok, state}` or `{:error, reason}`; `detect(state, ranges)` polls for the slot ranges watched (§6.4.1, a manager's held slots) and answers `{:ok, notices, state}`, or `{:error, reason, state}` with nothing lost; `sees(state)` what it observes, as a description's `sees` (§2.1), so a refresh is trusted only as far as it says. `Detector.new(module, source, context, opts)`, `detect/2` and `sees/1` dispatch to a module of it, a module that is none `{:error, :not_a_detector}`. It is not a process; macaw_live runs detectors.
- **Watermarks per slot.** An adapter implementing `Macaw.Data.Source.Detector.Watermarks` answers `watermarks(source, windows, context)`: for each window `[from, to)` of its window field (either end `nil` for open) a row count and a change marker (`max(updated_at)`, a version column, a checksum the adapter can compute), `{:ok, [{window, %{count: count, marker: marker}}]}`, or `{:ok, :unknown}` when it can't tell.
- **The generic detector,** `Macaw.Data.Source.Detector.Watermark`, watches such an adapter: `opts` its source's `name:`, the slot `axis:` (`Subscriptions.new/1`'s value for the holding's type and span) and `sees:` (`:all` by default, since a count sees deletions). It asks one window per watched slot, aligned to the holding's slots, since a replacement of exactly a slot costs a third of one straddling two (§4.2), and one per open-ended range. A slot whose count or marker moved is a range notice, runs of them merged into one; a slot seen for the first time is one too, since what was read before its first watermark may already have moved; a slot no longer watched is forgotten. `:unknown`, or a window the answer lacks, is `Change.all/1`. So a deletion is seen by its slot's count, an insertion by its count, an update by its marker.

```test:detector-watermark
a changed count or marker gives a notice for that slot alone, merged with its changed neighbors; an unchanged one nothing; a slot seen first a notice; an unknown answer all; a deleted row seen by its count; a module that is no detector refused
```

```test:detector-integral
for a fixture adapter answering watermarks and generated insertions, updates and deletions, subscriptions and moves, a manager applying the detector's notices and its reads holds, once no notice remains, every subscription's window as a direct fetch answers it
```

#### 4.5.1 The file detector {#sources-detectors-files}

**A source over files is detected by each file's mtime and size,** where no watcher runs: `Macaw.Data.Source.Detector.Files`. Its options: the source's `name:` and the files' `glob:`, both required; `map:`, a function of a path answering what that file holds as a notice's `what` (§5.1: `{:range, from, to}`, `{:identities, ids}` or `:all`), `:all` for every file by default; `sees:`, `:all` by default, since a removed file is seen. The file system is read through `list:` (a glob's paths, `Path.wildcard/1` by default) and `stat:` (a path's `{:ok, %File.Stat{}}` or an error, `File.stat/2` with POSIX times by default), so a host may give its own.

- **Each poll lists the files and stats each:** a file new, removed, or whose mtime or size moved is a notice of what `map:` says it holds; a file that can't be stated is removed. Notices of `:all` are one, and notices that are the same are one. The first poll, with nothing seen before, is `Change.all/1`: what was read before it may already have moved.
- **A watcher where the OS has one** (inotify, FSEvents) is a process, so the runtime's: it answers the same notices as they happen.

```test:detector-files
on a temp directory, the first poll is all; nothing changed is nothing; a new file, a rewritten file, a file touched to a later mtime at the same size and a removed file are each a notice of what map says it holds; a file that can't be stated is removed; map's ranges and identities come through; options it needs are required
```

## 5. Change notification {#sources-change}

**"This source's data changed; re-read it."** Any writer (an editing component after a commit, a host after an import) announces a change to a source by name, or the source pushes. Every reader on the page, and on other pages through the notification behavior ([macaw_compose 00](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#overview-goals) goal 3), re-fetches. Components never need to know who else reads the same data. (macaw_compose#9.) The notice says **what** changed, so a reader re-reads only that (dco-tek/macaw/macaw#108).

### 5.1 The notice {#sources-change-notice}

**A change notice is a value,** `Macaw.Data.Source.Change`: the source's name and what changed.
- **`what`** is one of: `{:range, from, to}`, the window field's values from `from` up to but not including `to`, as a range replacement's (§4.2), either `nil` for open, so a range aligned to the chunks' slots names exactly the slots it changed; `{:identities, ids}`, the rows of those identities (§1.4, as `Schema.identity/2` answers them), wherever they lie; or `:all`, everything.
- **`Change.new(source, what)`** answers `{:ok, change}` or every fault at once: a range whose ends are neither both times nor both numbers (an open end aside) is `{[:what], {:type, :range}}`, one whose `from` is after its `to` `{[:what], {:window, :inverted}}`, identities that are no list `{[:what], {:type, :identities}}`, and any other `what` `{[:what], {:type, :what}}`. `range/3`, `identities/2` and `all/1` build each kind.
- **`concerns?(change, subject)`** says, without I/O, whether a notice concerns a reader: `subject` is a `Source.Request`, a window (`nil`, everything, or `[from, to]`, both ends inclusive, either `nil` for open), or `{source, request_or_window}`, which a notice for another source never concerns. `:all` and identities concern every reader of the source (an identity's rows may lie anywhere in a window); a range concerns a window it meets: a value at or after `from`, before `to`, inside the window, compared by instant whatever kinds of time (§2.4), as the window field's values are.
- **A manager applies a notice as a refresh of exactly what it names** (§6.4): a range's slots, the chunks holding an identity, or every held slot.

```test:change-notice
new/2 builds a range, identities and all, and refuses a range of mixed kinds, an inverted range, identities that are no list and another what, every fault at once; range/3, identities/2 and all/1 build the same values
```

```test:change-concerns
for generated number and time ranges, open ends, windows and requests, concerns?/2 of a range is whether some value lies in both, by a direct comparison; all and identities concern every window and request; a notice for another source concerns none
```

### 5.2 Delivering a notice {#sources-change-delivery}

**A notice reaches every manager of its source's name on the host,** and every reader through them, on the page and on other pages, through the runtime's transport ([macaw_live 03 §7](https://github.com/dcoai/macaw_live/blob/main/spec/03-live-data.md#live-data-notify)): a writer announces it by the name the host maps the source under, with a notice's `what` (§5.1), and each manager applies it as `Source.Manager.notify/2`, so exactly the slots it names are read again (§6.4.4).

- **A detector's notices (§4.5) are applied the same way:** the runtime runs its `detect/2` in a turn every `every:` over the manager's held slots and applies what it answers as a notice's ([macaw_live 03 §7.1](https://github.com/dcoai/macaw_live/blob/main/spec/03-live-data.md#live-data-detect)).
- **A detector is host configuration, not a description field:** the host names a source's detector beside its source configuration, by source name. Its options (globs, paths, an adapter's watermark query) are how the host watches the source, which stays out of documents and descriptions (§7); a description says what its events see (`sees:`, §2.1), not how they are watched.

## 6. Running sources {#sources-running}

### 6.1 Budgets: the ceiling and pooling {#sources-budgets}

- **The host ceiling** clamps every slot's budget ([macaw_compose 05](https://github.com/dcoai/macaw/blob/main/spec/05-components.md#components-budget)). A host sets it once; a page may lower it, never raise it. `Finish.ceiling/2` is the rule: `{:ok, {budget, clamped?}}`, a `nil` budget reading at the ceiling; without `host:` it is `{:error, [{[:host], :required}]}`, a budget that is neither `nil` nor a positive integer is `{[:budget], {:type, :pos_integer}}`, and a `host:` or `page:` that is no positive integer is `{[key], {:type, :pos_integer}}`, every fault at once, the budget's first ([00 §5](00-overview.md#data-errors)): a limit that is wrong refuses, never fails open, and no answer holds a budget that is not a positive integer at most the limit. `ceiling!/2` raises them.
- **Pooling:** several readers of one source and request cost one fetch, at the largest budget among them (`Finish.pooled/1`, `nil` when any reader wants every row), and each reader is reduced to its own budget (`Finish.reduce/5`, `reduced_by: :runtime`), an ordered delivery to its own head (§2.4). A pooled fetch is one answer, so each reader keeps that answer's `stale` (§3). Readers pooled share one request but for their budgets and reducers, and so one order. **Readers with different reducers still share the fetch** (macaw_data#246): `pooled/1` takes each reader's budget or its request, and a reader asking `reduce: :none`, or with no budget, wants every row; `reduce/5` takes a reader's request in its budget's place and reduces by that request's reducer, so each reader is reduced its own way from one answer. (visualize.md C1.)

```test:finish-ceiling-pool
the ceiling clamps a budget, reads a nil one at the ceiling and takes a page's lower one, never a higher; a budget that is neither nil nor a positive integer, and a host or page limit that is no positive integer, is each its fault, every fault at once, the budget's first, and no budget is answered; a pooled fetch asks the largest, nil when any reader wants every row; each reader is reduced to its own; requests with mixed reducers pool at the largest budget, nil when one asks :none or has no budget; reduce/5 takes a reader's request in its budget's place, so each reader of an answer the fetch did not reduce, reduced by its own reducer, equals that reader finished alone
```

### 6.2 On pages {#sources-running-pages}

**A source runs on pages through its source manager** (§6.4, dco-tek/macaw/macaw#108): its reads, its holding and what readers read are macaw_data's values, and the processes that run them are the runtime's (§6.2.1).

- **Sources are named and pooled by the page,** and **pooled across pages** (required in v1, macaw_compose#22, decision 9) by subscribing to one manager: every page's reader of a source subscribes its window to the manager of that source, so overlapping windows are one demand and one read (§6.4.1, §6.4.2), held once, and each reader reads its window from what the manager published (§6.4.3).
- **A source that declares itself `viewer_independent` is read once, with the anonymous viewer,** for every page: its manager takes no viewer (`Manager.new/3` refuses one, `{[:viewer], :viewer_independent}`), so its reads are independent of the viewer by construction, whatever the source does with the viewer. A surface whose state is `:shared`, watched by many viewers, then costs one read per change, as a visualize board does today. **A source that doesn't declare it is never pooled across viewers:** its owner keeps one manager per viewer, each reading with its viewer.
- **Fetching never blocks the caller:** a manager plans its reads and takes their answers as values (§6.4.4), so its owner runs them off the caller.

#### 6.2.1 Running them {#sources-running-pages-runtime}

**macaw_data runs them** (§6.4.6, `Macaw.Data.Manager`), and macaw_live's pages read them ([macaw_live 03 §2](https://github.com/dcoai/macaw_live/blob/main/spec/03-live-data.md#live-data-monitor)): a process per source name per host holding this value, its reads in turns, its table read by readers alone. What it must meet:

- **The managers run in processes,** one per source name per host (per viewer where required), their reads in turns with a liveness bound. The first render waits for a bounded time and then draws the loading state. (visualize.md C13 gap; dcotek_web.md C13.)
- **`now` comes from the surface.** One instant per pulse keeps windows, freshness and ages consistent. (visualize.md C1.)

### 6.3 The monitor {#sources-monitor}

**`Macaw.Data.Monitor`: the loop over a set of sources, as a value** (macaw_data#248), so a page, a LiveView or a board runs §6.1's rules without writing them: subscribe where a source pushes, poll where it cannot, ask each source with a request whose `now` is the owner's clock, finish each answer (§2.4), and hand each reader one delivery.
- **It is not a process.** Its owner holds it in its state, calls `tick/2` each frame and `handle_message/2` with each message it receives, and reads `deliveries/1` and `status/1`. The process that made the monitor is the one subscribed, whichever process ticks it, so the pushes arrive in its mailbox. Describe, fetch and subscribe are the contract's calls (§2), made in the caller; running them on pages, off the caller with a liveness bound and pooled across pages, is §6.2's.
- **Sources and readers are named.** `new(sources, readers, opts)` takes each source as a source or `{source, context}`, and each reader as the source it reads and its request fields (`ask`: `params`, `window`, `box`, `region`, `latest`, `order`, `as_of`, `viewer`, `budget`, `reduce`, §2.3). It answers `{:ok, monitor}` or every fault at once: `{[:sources], {:type, :map}}`, `{[:readers], {:type, :map}}`, `{[:sources, name], {:type, :source}}`, `{[:readers, name], {:type, :reader}}`, `{[:readers, name, :source], {:unknown_source, source}}`, `{[:readers, name, :ask, key], :unknown_key}`, `Request.new/1`'s faults under `[:readers, name, :ask]`, and an option's `{[key], {:type, type}}` or `{[key], :unknown_key}`.
- **Readers of one source asking one request but for their budgets and reducers are one pool** (§6.1): one subscription, one holding, one fetch at `Finish.pooled/1` of their requests, the holding finished once for the request, then each reader reduced by `Finish.reduce/5` with its own request through the pool's `Operations.Cache` (§2.4), so each reader's delivery is the answer finished for that reader alone. `ask/2` moves readers' requests: a pool whose readers all move together keeps its subscription and holding, and fetches again unless it pushes and its holding answers the new window (the window field's range starting within what it holds, everything else asked the same, and under `latest` a `to` no earlier); a reader moving alone joins the pool of its new request, and an emptied pool is unsubscribed. A budget or reducer that moves refinishes from the holding, and fetches again where the source honors `:budget` and the pool's largest budget moved. `budget/2`, `put_source/3`, `remove_source/2`, `put_reader/3`, `remove_reader/2`, `refetch/1` and `stop/1` do as they say.
- **One turn:** `tick(monitor, now: ms, at: instant)`, `now` the owner's monotonic milliseconds that polls, retries and staleness count on, `at` every request's `now`, answers `{:ok, monitor}` or its faults (`{[:now], {:type, :integer}}`, `{[:at], {:type, :datetime}}`, an unknown key) with nothing done. Every source, in name order, is described if it is not and its retry is due; every pool of it is asked its request, refused without a call when its schema cannot answer it (`{:down, {:request, faults}}`, `Window.check/2`); subscribed where the source pushes; fetched when it holds nothing, its request moved, its push asks a refetch (§4.1, §4.3) or, pulled, every `every:` milliseconds; its buffered pushes drained into its holding at once; its chunks before the window dropped (`Push.trim/2`); and finished for each reader when the holding or a reader's request changed, an unchanged pool keeping every delivery as it was.
- **When the next tick is due** (macaw_data#321): `due(monitor)` answers `{:at, ms}`, the owner's monotonic millisecond from which `tick/2` has work, or `:idle` when no tick has any until a message arrives or a request changes. It reads the fields the loop reads, so an owner schedules its ticks without reading the monitor's state. A tick before the answer makes no call and changes nothing; one at or after it does. The answer is the earliest of:
  - a source not yet described, at its retry; its pools wait for it;
  - a pool of a pushing source not subscribed, at its retry; a pool holding nothing, at its retry; a pulled pool, at its poll;
  - at once: a pool asked to fetch again (a moved request, `refetch/1`, a gap or another resolution, §4.1, §4.3), one with pushes buffered, one not finished for its readers as asked or whose finishing failed, and one refused its request that still holds or hands out something;
  - a live reader, the millisecond it is past `stale_after:`.

  A due at once is the runtime's first monotonic millisecond, at or before every reading of the clock. A pool its schema refuses waits for a new request, and a pushing pool holding what it asked waits for its pushes: neither is due.
- **The holding is a `Source.Push`** (§4): a fetch is handed to it as a snapshot by its position, a pushed schema is cached without asking, a delivery of an unknown version asks the source once, and an unresolvable one is the pool's error, never applied.
- **Errors and staleness are states,** never raises. `status/1` answers each reader's `:loading`, `:live`, `:stale` or `{:down, reason}`: its source's describe error, a subscribe or fetch error, a snapshot its holding could not take, or a finishing's faults (`{:finish, faults}`), the last deliveries kept meanwhile. A describe, subscribe or fetch that fails is tried again after `every:`, doubled at each failure in a row up to `backoff_max:`. A reader live and unanswered past `stale_after:` is `:stale`, and live again on the next answer. `errors/1` is each pool's last error that left it live, `held/1` each holding, `cache/1` every version a delivery names.
- **Sent, it is shared again by `share/1`** (macaw_data#323). A message copies a term's structure once for each place it occurs, sharing only its binaries, so a monitor sent with N readers of one pool carries a copy of each chunk's structure for its holding, its answers and every reader's delivery (macaw_live's turn answers one so, macaw_live#21). `share(monitor)` answers a value `==` to it in which every table equal to another in the monitor is one term, its chunks with it, and every equal delivery one term too: its words grow with its readers only by their own entries. Tables are matched by their chunks' identity (`Chunk.id/1`, `Chunk.version/1`) and the run each reads, and confirmed by `==`; nothing is decoded, and the work is bounded by the pools, their readers and the chunks.

```test:monitor-pull
a pull source is described and fetched at the first tick and polled at its interval, described once; the monitor finishes what the source does not and does not reduce again what it reduced; every request's now is tick's at
```

```test:monitor-pool
readers of one request share one fetch at the largest budget, each reduced its own way; each pooled reader's delivery is the source's answer finished for it alone (property over budgets, reducers and windows); readers moving together keep their pool, trimming within the holding and fetching before it; one moving alone gets a pool of its own, and an emptied pool is unsubscribed; a moved budget refetches only a pool whose source honors budgets; an unchanged holding keeps every delivery
```

```test:monitor-push
a push source is subscribed by the owner whichever process ticks; pushes buffer and one tick drains them without a fetch; a push overlapping a fetch adds nothing twice and a gap is fetched; a pushed schema is used without asking, an unknown version asks once, an unresolvable one is an error; a push of a dropped subscription is ignored; a sliding window drops whole chunks, copying none; putting, removing and stopping unsubscribe
```

```test:monitor-due
for generated monitors of pulled and pushing sources, through failures and recoveries, pushes, refetches, budgets, refused and restored requests and staleness, along generated clocks, a tick before due/1's millisecond makes no call and changes no status, delivery, error, holding or due, a tick at it does, and an idle monitor's tick does nothing at any time; a pulled pool is due at its poll, a failed source at its backed-off retry, and a pushing pool idle or at its staleness
```

```test:monitor-states
a source that cannot describe is down, retried with backoff, and recovers; a failed poll is down and backs off with the last delivery kept; rows that do not pack are the source's fault; a reader unanswered past stale_after is stale, and live again on the next answer
```

```test:monitor-faults
new/3, tick/2, ask/2, budget/2, put_source/3 and put_reader/3 answer their faults, every one at once, the twins raising them in words; a request the schema cannot answer is not asked, the pool down until one that holds is set
```

```test:monitor-share
a monitor sent to another process with eight readers of one pool, shared by share/1, is == to the monitor sent, its words growing with its readers only by their own entries where the copy grew by each chunk's structure a reader; equal deliveries are one term and the holding's chunks the deliveries' own; a reader reduced to its own budget keeps its own table
```

```test:monitor-cost
a tick with nothing due over ten readers costs a pinned count of reductions
```

### 6.4 Source managers {#sources-managers}

**A source manager is the one owner of a source's data on a host** (dco-tek/macaw/macaw#108): it holds the source's chunks, applies every change to them as an event, and serves every reader's window from what it holds, so readers never cause queries. macaw_data holds its logic as values beside the monitor (§6.3), pure and with errors as values, and runs them in processes of its own (§6.4.6), one manager per source name per host, one per viewer for a source that does not declare `viewer_independent` (§2.1). The parts are the subscriptions and their demand (§6.4.1), the read planner (§6.4.2) the manager, which holds the chunks and publishes them (§6.4.3), its reads and refresh (§6.4.4), its memory and distinct values (§6.4.5), and the processes that run them (§6.4.6).

#### 6.4.1 Subscriptions and demand {#sources-managers-demand}

**Readers subscribe to windows; the manager knows all demand before it reads.** `Macaw.Data.Source.Subscriptions` holds each reader's window of one source and its budget, keyed by any term naming the reader (a page's slot, a surface, a check).

- **The axis is the chunks' slots.** `new/1` takes the window field's `type:` (`:time` or `:number`), its chunk `span:` (§1.1.3: a positive `Duration` of fixed length over a time, a positive number over a number) and the `now:` sliding windows are resolved at. A window is demanded as the slots its chunks lie in, numbered from the fixed origin a table's slots are laid from (§1.1.3): slot *k* holds the window values from *k* spans to *k* + 1, by the arithmetic `Table`'s origin slots rows by, so a chunk's slot names exactly the slot a window demands. A range is `{lo, hi}`, the slots from `lo` up to but not including `hi`, either `nil` for unbounded. A source whose chunks have no span (no window field, a `:point` one, or no span declared or derived, §1.1.3) is **demanded whole**: every window is `{nil, nil}`, and every chunk is covered by every reader. A `type:` or `span:` it can't use is `{[key], {:type, type}}`, every fault at once.
- **A window** is `nil`, everything, rows with no window value included; `[from, to]` of the field's type, either bound `nil` for open, `from` not after `to` (§2.3), every slot it touches; or `{:last, span}`, the span up to `now`, `[now − span, now]`, moved by `at/2`. A budget is `nil` or a positive integer. A window of another type is `{[:window], {:type, type}}`, an inverted one `{[:window], {:window, :inverted}}`, a sliding one with no `now` `{[:window], :no_now}`, a budget `{[:budget], {:type, :pos_integer}}`.
- **`subscribe(subs, reader, window, budget)`, `move/4` and `unsubscribe/2`** answer `{:ok, subs, change}`, or the faults with nothing changed: a reader already subscribed is `{[:reader], :subscribed}` to `subscribe/4`, one not subscribed `{[:reader], :unknown}` to `move/4`; `unsubscribe/2` of one not subscribed changes nothing. `at(subs, now)` moves every sliding window to `now`. `change` is **only the change in demand**: `%{needed: ranges, released: ranges}`, the slots no reader demanded before and the slots no reader demands now, each merged and in order, so overlapping windows (10:00–11:00, 10:30–12:00, 11:45–13:00) are one demanded range before anything is read. A move adds the new window before it removes the old, so slots both cover are never released and needed again.
- **`demand/1`** is the union of every window, sorted, disjoint ranges merged where they meet; `window/2`, `budget/2` and `range/2` a reader's, and `readers/1` every reader.
- **A chunk is pinned while a subscription covers it.** `covering(subs, chunk)` is the readers whose window covers a chunk, given as its id `{source, resolution, slot}` or its slot (the reverse index that routes each event to the readers it concerns); `count/2` how many, its reference count; `pinned?/2` whether any does. A chunk of rows with no window value (the slot `nil`) is covered only by a window of `nil`.
- **`Macaw.Data.Source.Demand`** is the aggregator beneath: sorted, disjoint ranges of slots in a balanced tree, each with the set of readers covering it, its reference count. `add(demand, reader, range)` answers the ranges newly needed and `remove/3` those no longer needed, each splitting and joining only the segments its range touches, and merging neighbors left with the same readers, so a subscribe, a move or an unsubscribe costs O(log n) a segment it touches, whatever the number of subscriptions, and never sorts or merges every window. `ranges/1` is the union, `readers_at/2` the readers covering a slot.

```test:managers-demand
for generated sequences of subscribe, move, unsubscribe and at over number and time windows, open bounds, sliding windows and whole sources, demand/1 equals the union of the live windows' slots, each change's needed ranges were not demanded and its released ranges were and are not, and the changes summed from empty equal demand/1; a window maps to every slot whose span meets it and no other; bad windows, budgets, readers and options are each their fault, nothing changed
```

```test:managers-covering
for generated subscriptions and chunks, given by id or slot, covering/2, count/2 and pinned?/2 agree with a direct scan of every subscription's window against the chunk's span; the slot nil is covered by nil windows only; a whole source's chunks are covered by every reader
```

```test:managers-demand-cost
subscribe, move and unsubscribe of a one-slot window beside 10,000 subscriptions cost at most a small multiple of the same beside 10 (reductions), and less than a linear scan of the subscriptions
```

#### 6.4.2 The read planner {#sources-managers-planner}

**The planner turns demand into as few, well-sized reads as the adapter allows.** `Macaw.Data.Source.Planner.plan(needed, held, opts)` answers the reads to make, each a range of slots (§6.4.1), sorted and disjoint: the slots `needed` lacks from `held` (what the manager holds, and what it has asked and not yet heard back), and only those, but where merging or reading ahead adds held slots on purpose. `Macaw.Data.Source.Ranges` holds the algebra over such lists of ranges (`union/2`, `subtract/2`, `intersect/2`, `covers?/2`, `normalize/1`), sorted and disjoint, merged where they meet, either end `nil` for unbounded.

- **Gaps closer than the merge distance are one read.** Two gaps at most `Cost.merge_distance/2` slots apart are read as one, the slots between them read too, held or not, since one call costs more than reading their rows. No other slot is read but the read-ahead, so nothing held further from a gap is read again.
- **A gap longer than `cap:` slots** (`64` by default) is read in pieces of at most `cap:` slots, in order, so its first part is not held back by the rest. An open-ended read is not split.
- **`ahead:` slots are read ahead on a moving leading edge** (`0` by default): the last read, when its end is bounded, reaches that many slots further, up to the first slot held. The caller asks it when the edge moved forward.
- **An adapter that doesn't honor windows** (`windows: false`) is planned as one whole read, `[{nil, nil}]`, whenever anything is needed and not held.
- **The merge distance is measured, not set.** `Macaw.Data.Source.Planner.Cost` is the cost model the planner is given: `new/1` takes an optional starting estimate, `call:` a read's overhead and `row:` its cost a row, in any unit the owner measures (microseconds, reductions); `observe(cost, rows, measured)` adds a read of `rows` rows that cost `measured`. `estimate/1` is `{call, row}` fitted to the observations by least squares, the newer weighted more (each earlier one by 0.95), once two of different row counts are seen, else the starting estimate, else one call costing a chunk's rows (`row: 1.0`, `call: chunk_rows/0`), so slots one span apart merge. `merge_distance(cost, rows_per_slot)` is the whole slots whose rows cost no more than one call, `read/2` what a read of so many rows costs (an eviction's weight, §6.4). Neither is negative. A value it can't use is `{[key], {:type, :number}}`, every fault at once.

```test:managers-planner
for generated needed and held ranges, open bounds included, merge distances, caps and read-ahead, the reads cover every needed slot not held, are sorted and disjoint, read another slot only between two gaps merged, at most the merge distance apart, or ahead at the last, never past the cap when bounded; gaps within the distance are one read and further ones two; a source not honoring windows gets one whole read, or none; the range algebra agrees with sets of slots
```

```test:managers-planner-cost
for a generated overhead and per-row cost, observations of reads of several row counts fit them back; with one row count or none the starting estimate holds, else a chunk's rows a call; the merge distance is the whole slots one call pays for; bad values are faults
```

#### 6.4.3 The manager: holding and publishing {#sources-managers-holding}

**`Macaw.Data.Source.Manager` is the manager as a value** (as the monitor is, §6.3): it holds one source's chunks in a `Source.Push` (§4), with the subscriptions and their demand (§6.4.1), and is a **writer only**: it applies every change to its chunks and publishes them, and readers read what it published without calling it. macaw_live runs it in a process, one per source name per host, or per viewer for a source that is not `viewer_independent`.

- **`new(name, description, opts)`** answers `{:ok, manager}` or every fault at once: `resolution:` the resolution its relation is held at (§4.3, `nil` by default), so its chunks are `{name, resolution, slot}` and slotted by `Description.chunk_span/2`; `ref:` the reference of the source's push subscription, a new one by default; `now:` the instant sliding windows are resolved at; `params:` and `viewer:` what every read asks (§2.3), a `viewer:` given to a `viewer_independent` source `{[:viewer], :viewer_independent}`, since it is read as the anonymous viewer. `subscribe/4`, `move/4`, `unsubscribe/2` and `at/2` are `Subscriptions`' (§6.4.1), answering `{:ok, manager}` or their faults.
- **What it holds is what it knows:** the slot ranges whose rows it holds as the source has them (`held/1`), and no chunk outside them. A source's snapshot (§4.1) holds the slots of its served window, everything for none. A change reaching slots not held (a push into a range never read) is applied and then dropped with the chunks it made, which `Source.Push.drop(push, ids)` answers: the holding without the chunks of those ids, every other kept by id and version, its routing versions and its changed set (§4) moving as a drain's do. A fault about a row it does not hold (`{:retract, :not_held, row}`, `{:retract, :moved, row}` outside the held slots) is no fault of the source and is not reported; `take_errors/1` answers the rest.
- **`receive(manager, message)`** buffers the source's push messages, `{:ok, manager}`, or `:ignore` for one not under its reference; **`drain(manager, describe)`** applies them as `Source.Push.drain/2` does, at each snapshot judging which slots it holds.
- **`take(manager)` publishes**: `{publication, manager}`, everything changed since the last take, in a shape an owner puts in ETS for readers to read without calling the manager:
  - `index`, a `Manager.Index`: the source, a publication `version` counted from 1, the schema, the table's header and the column it is sorted by, the served facts (§3), the slot axis, and `chunks`, `[{slot, id, write_seq}]` in the table's order, each held chunk's slot number (§6.4.1, `nil` for one of rows with no window value or a source demanded whole), its id and its routing version (§1.1.3): the publication `version` at which it was last put, a chunk put only when its contents moved, so `{id, write_seq}` names one content for good, though the holding drop the chunk and lay it again (where a `Push.write_seq/2` count starts again at 1);
  - `put`, `[{id, write_seq, view}]`, each chunk new or changed since the last take, `view` its `{chunk, first, count}` as the table holds it;
  - `superseded`, `[{id, write_seq}]`, each version a put replaced; `dropped`, the ids no longer held;
  - `readers`, the readers whose windows cover a chunk put or dropped (`Subscriptions.covering/2`), so an owner routes the change to exactly them.

  **What it costs** (measured 2026-11-19 on the Elixir path): beyond the holding's drain (§4), a one-row increment costs the manager 235 reductions at 32 chunks and 252 at 1,000, since it judges only the chunks changed since the last take, and every chunk only when the held slots change; a subscribe 161 at both; a publish one walk of the held chunks, 922 and 18,362, the index's entries moved in place unless a chunk came or went. The holding's own drain grows with its chunks (macaw_data#407).

  An owner keying chunks by `{id, write_seq}` keeps every version an index names until no reader holds that index, so a reader reads one consistent version of every chunk it needs.
- **A reader reads alone:** `Manager.read(index, lookup, request)` answers the reader's window from a published index and `lookup`, a function of `{id, write_seq}` answering the view put under it (`nil` for none, `{:error, {:missing, id, write_seq}}`), never the manager: the chunks whose slots the request's window covers (every chunk for a window of `nil`, or of a source demanded whole) as one table, finished for the request (§2.4) as a source that honors none of it, so its delivery is a direct fetch's finished alike.
- **A reader's served facts are a direct fetch's** (macaw_data#412): what an answer states of its completeness is kept per slot range, since the slots a reader reads may have come from several reads. The index's `served` carries `capped`, the held slot ranges a capped answer held (`[]` for none), and `reduced_by`, those an answer the source reduced itself held (`reduced_by: :source`); each slot says what the last answer holding it said, so a later answer of the same slots that is not capped clears it, and a slot no longer held (dropped, evicted, outside a snapshot) says nothing. A snapshot of a pushing source marks the slots it holds as it was served. `read/3`'s delivery states `capped: true` when any slot it reads was capped, and `reduced_by: :source` when any was reduced by the source, before finishing, so a reader draws `capped` where a direct fetch of the same answer would, and finishing that reduces the rows again says `:runtime` as it would of a direct fetch.

```test:managers-served
for pulled and pushing sources whose every answer is capped, reduced by the source, both or neither, generated changelogs, subscriptions and requests with and without a budget and an order, every reader's capped, reduced_by and ordered read from the publications equal a direct fetch's of the same answer, finished alike; capped is kept per slot range, cleared by an uncapped read of the same slots, set by a capped snapshot over the slots it holds, and gone with an evicted slot
```

```test:managers-integral
for generated changelogs of a pushing source (snapshots with and without a served window, insertions in order and late, retractions, range replacements) drained at any point, and generated subscriptions, moves and unsubscriptions, every subscription's window read from the manager's publications alone by read/3 equals a direct fetch of that window, finished alike; no chunk outside the held slots is published, and drop/2 keeps every other chunk by id and version
```

```test:managers-publish
a publication puts exactly the chunks changed since the last take, at their routing versions, supersedes the versions it replaced, drops the ids no longer held, and names exactly the readers whose windows cover a chunk put or dropped; a take with nothing changed puts nothing; new/3's faults
```

```test:managers-holding-cost
beyond its holding's own drain, a one-row increment costs the manager the same at 1,000 chunks as at 32, under 1,000 reductions, and a subscribe the same; a publish of it walks the held chunks once, at most 25 reductions a chunk over 2,000
```

#### 6.4.4 The manager's reads and refresh {#sources-managers-reads}

**Readers never cause queries; the manager reads what its demand lacks.** The reads run off its process, in turns (§6.4.6), so the value plans them, its owner runs them, and the value takes the answers.

- **`take_reads(manager)`** answers `{reads, manager}`, the reads to run now: the read planner's (§6.4.2) for the demand, avoiding what is held and fresh and what is in flight, at the cost the manager has measured (`Planner.Cost`, the description's `cost:` its starting estimate) and `rows_per_slot:` a chunk's rows; one whole read for a source that doesn't name `:window` or is demanded whole. Each read is `%{id, range, window, snapshot}`, `window` the range's slots as a request's window (`nil` for everything) and `snapshot` whether it is a snapshot read (below), and is in flight until answered. **A pushing source's read reaching the top of the demand reads open-ended**, everything after its start, since the pushes keep that current. `request(manager, read, now)` is the read's request: its window, the manager's `params:` and `viewer:`, and for a pushing source its subscription (§2.3), so the answer states its position.
- **`answer(manager, id, result, opts)`** takes a read's answer: `{:error, reason}` takes it out of flight, recorded as `{:read, id, reason}`, and its slots are planned again; `{:ok, delivery}` is applied at the next drain as a range replacement of exactly the slots it covered (§4.2): its rows in them, the rest dropped, everything held there retracted. `measured:` is what the read cost, observed into the cost model with its rows. An id not in flight is `{:error, [{[:read], :unknown}]}`.
- **A pushing source's answer hands off by its position** (§4.1): it applies when the holding is at its `served.position`, the increments after it applied after it. One that states no position is `{:read, id, :no_position}`. One the stream has passed is applied and the increments since its position applied again after it, each cut to the answer's slots, so no change is lost or applied twice; for that the manager keeps the increments applied since the oldest read in flight was asked, and no more. An answer ahead of the stream waits for it.
- **A pushing source's gap or resolution change is closed by a snapshot read** (macaw_data#413). A range replacement numbers nothing, so it cannot close what `Source.Push.refetch/1` asks (§4.1, §4.3): while it asks, every later push is held back. So while the holding asks one and none is out, `take_reads/1` answers one read marked `snapshot: true` (every other read `snapshot: false`), covering everything demanded or held from its first slot on, everything for a source demanded whole, and no other read; it is not asked again while it is out, and is asked again at the next `take_reads/1` once it fails (`{:read, id, reason}`, or one that states no position) or lands and the holding still asks one. `answer/4` takes its answer as any pushing answer, and the next drain hands it in as `Source.Push.snapshot/2` at its stated position, the stream's messages up to it applied first: it replaces the holding, holds the slots of its read inside its served window, and the increments held behind it apply. An answer of another read from before the position of the last snapshot taken is superseded by it and dropped, its slots read again where nothing holds them, since the increments it would be replayed with may be the ones lost. **A drain judges an answer left waiting for the stream again once it has applied everything it took** (macaw_data#434): a snapshot handed in after it in the same drain, the snapshot read's answer at the same position or the source's own snapshot later, can have brought the holding to its position or past it, so it applies there, or is superseded and dropped, in that drain. Left waiting, its slots would stay in flight, read by nothing until a drain nothing calls for.
- **`Source.Push.change(push, delivery)`** is the change a holder applies itself: buffered, and taken by the next drain at the position held, numbering nothing, judged and applied as an increment is.
- **Refresh by kind.** `poll(manager)` re-reads what a poll can have changed: an ordered source's open chunk and later, its open chunk the first slot not settled (§1.1.4, by `complete_until`), else the last held, so settled chunks keep their ids, versions and routing versions; an unordered source whole, demanded. `notify(manager, change)` refreshes exactly what a `Change` (§5.1) names: a range's slots, the chunks holding an identity (a whole source, everything), or everything held, each where it is held or in flight, so a change during a read is read again after it lands. A notice for another source changes nothing. `stale/1` is the slots held but due a read.

```test:managers-reads
for generated pulled and pushing sources, changelogs, subscriptions, moves and notices, reads answered late, out of order, failed and asked again, and answers the stream has passed, once every read is answered and drained every subscription's window read from the publications equals a direct fetch of that window; a pushing source's reader whose slots are held reads it at every drain
```

```test:managers-gap
a pushing source's gap and its resolution change are each closed by one snapshot read, handed in at its position, after which the pushes held behind it apply; no second snapshot read, and no other read, while one is out; a failed or unpositioned snapshot answer is asked again at the next take_reads; for generated changelogs with lost increments and increments at another resolution, once every read is answered every subscription's window equals a direct fetch
```

```test:managers-poll
a polled ordered source reads only its open chunk and later, its settled chunks keeping their ids, versions and routing versions; an unordered source is read whole; a range notice re-reads only its slots, a notice during a read reads them again after it, an identity notice the chunks holding it, and a notice for another source nothing; a read with no position, an unknown id and a failed read are their faults
```

#### 6.4.5 Memory and distinct values {#sources-managers-memory}

**Chunks no subscription covers are evicted under a budget its owner gives** (a host's, shared among its managers).

- **`evict(manager, bytes)`** answers `{:ok, manager}` holding at most `bytes` of chunks where it can: the chunks no reader's window covers (`Subscriptions.pinned?/2` false) are evicted **oldest uncovered first, weighted by what re-reading them would cost**, `Planner.Cost.read/2` of their rows: the highest of the turns since the chunk was last covered (a chunk never covered, read ahead or past the demand, the oldest) over its re-read cost goes first. **The open chunk** (§6.4.4's, the first slot not settled, else the last held) **and every covered chunk are pinned**, so a holding of only those stays over the budget. A chunk evicted leaves the held slots, so a reader subscribing to it again reads it again; the next publication drops it (§6.4.3). A budget that is no non-negative integer is `{[:bytes], {:type, :non_neg_integer}}`.
- **What it holds is counted by its chunks' sizes as the BEAM sees them** (`:erlang.external_size/1` of each chunk, its binaries at their size), each counted once a version. The process memory a chunk's binaries hold until every reader drops them is the runtime's to report.
- **A held chunk's buffers are its own, so the size counted is what evicting it frees** (macaw_data#417). A read, a burst or a range replacement is packed once and each slot's chunk cut from that packing (§1.1.4), so every chunk of a read would otherwise be a slice of the read's column buffers, and evicting some of them would free nothing while one stayed held. Every cut that lays or remakes a holding's chunk copies each column buffer that is a proper slice of a larger binary (`:binary.referenced_byte_size/1` past its size) with `:binary.copy/1`, once, when the chunk is laid: a slot's run cut from a read's packing, a trimmed edge made whole (§1.1.1) and a withdrawal's cut (§4.2). A buffer that is a whole binary already, as a read of one chunk's is, is kept as it is, nothing copied. Copying is chosen over packing each chunk by itself because it is cheaper: laying a 7,801-row read as 14 chunks costs 0.4 % more reductions copied, and 18 % more packed per chunk. A snapshot is packed a chunk at a time already, and owns its buffers so. **Derived tables keep slicing**: a view, a window or a step's output shares its chunk's buffers by design (§1.1.1, §1.1.6), and no budget evicts them chunk by chunk; a long holder of such a slice copies what it keeps.
- **`info(manager)`** reports what it holds and what eviction cost: `%{chunks, bytes, held, stale, in_flight, evicted, reread}`, `evicted` the chunks evicted so far and `reread` the reads that read an evicted slot again, so a budget set too low shows as re-reads, never silently.
- **`distinct(manager, field, window)`** answers a field's distinct values in a window (`nil` for everything) from what the manager holds, without reading the source, for a request-time check (macaw's `Page.check/3`): `{:ok, values}`, in no set order, `nil` among them where a row lacks one, the rows the window keeps (§2.4) and no other; `{:error, {:not_held, ranges}}` naming the window's slots not held; `{:error, [{[:field], {:unknown_field, field}}]}`. **A dictionary column is read by its codes:** the codes in use are folded into a set from the codes' buffer and only their strings read, each copied out of its chunk; any other column is folded into a set (`Table.fold_column/4`). No per-row list is built.

```test:managers-evict
under a budget, uncovered chunks are evicted oldest uncovered first, weighted by their re-read cost, until the holding fits, covered chunks and the open chunk never; an evicted chunk is dropped from the next publication and read again when a reader covers it, counted in info; for generated subscriptions, moves, reads and budgets, once every read is answered every subscription's window from the publications equals a direct fetch; a bad budget is its fault
```

```test:managers-memory-owned
for generated reads laid as several chunks, no chunk's column binary references a parent beyond its own bytes; a 3,601-row read's seven chunks share no buffer, and evicting all but the open one leaves only its bytes referenced; a trimmed edge made whole and a withdrawal's cut own their buffers; a column that is a whole buffer is kept as it is, and a slice is copied, reading the same
```

```test:managers-distinct
for generated holdings of number, text and category fields with missing values and windows, distinct/3 equals the distinct values of a direct fetch of the window; a window not held names its slots; an unknown field is its fault; over a dictionary column of 50,000 rows it allocates fewer words than the rows
```

#### 6.4.6 The processes {#sources-managers-processes}

**macaw_data runs the manager's value in a process of its own,** `Macaw.Data.Manager`, with its supervisor (#450, #461, dco-tek/macaw/macaw#478 decision 6a), moved from macaw_live so a headless pipeline runs a named source's manager with no macaw_live, LiveView or macaw. What the process took from macaw_live is its supervisor's or a value passed in, so no module of it names `Phoenix` or `Macaw.Live`. macaw_live's pages are its readers.

- **The supervisor,** `Macaw.Data.Manager.Supervisor`, is a host's to start and name: the library starts no process of its own. Its children, each named from its name (`child/2`), are a `Registry` of unique keys (`<name>.Registry`), where each manager registers with its table and whose meta holds the options every manager reads; a `DynamicSupervisor` of the managers (`<name>.Managers`); a `Task.Supervisor` of their turns (`<name>.Tasks`); and the heir of their tables (`<name>.Tables`), which owns the memory budget's table. Nothing is held outside the processes it starts, so two supervisors share no manager, budget or option. Its options are `memory:`, `detectors:` (§5), `notify:` with `topic:`, `told?:` and `grace:`, every fault at once by key: `{[key], :unknown_key}`, `{[:name], :required}`, `{[:memory], {:type, :pos_integer}}`, `{[:detectors, name], {:type, Macaw.Data.Source.Detector}}`, `{[:notify], {:type, :notify}}`, `{[:topic], :required}` beside a `notify:`, and `{[key], {:type, :function}}` for a `topic:` or `told?:` that is no function of one argument.
- **What is passed in.** `notify:` is the change transport, `{module, arg}` whose `subscribe(arg, topic)` subscribes the calling process, and `topic:` a function of a source's name to its topic there: a manager subscribes when it starts, and a `{:macaw_data, :changed, name, what}` on its topic is a change notice of its source (§5), applied as a read of exactly what it names. `told?:` says of a source's entry whether its owner tells its manager when it has an answer (a derived output's): a read such a source answered `{:error, :loading}` waits for that notice, its readers not drawn down, and it is never polled; `fn _ -> false end` by default. The clock is each manager's `clock:` (§6.5), `Macaw.Data.Clock.System` by default.
- **One per source per host,** keyed (`Macaw.Data.Manager.key/4`) by the source's name, the digest of its entry (the SHA-256 of its deterministic external form, `entry_digest/1`: an entry holding its rows is digested at the cost of writing it out once, never of walking each value as a document), the kernel's digest of what every read asks (the request's `params` and `as_of`), and the viewer's, none for a source that declares itself `viewer_independent` (§2.1). Everything else a request asks the reader finishes itself. A manager is started by the first reader that finds none (`ensure/3`; two racing take the one started first) with that reader's `clock:`, `tick:`, `timeout:` and `stale_after:`, and any reader finds it and its table with `lookup/2`, never calling it.
- **A writer only.** It describes its source and subscribes to it where it pushes, plans its reads (`take_reads/1`, §6.4.2) and runs each in a **turn**, a process of its own under `<name>.Tasks`, its answer taken with what it cost in reductions (`answer/4`, `measured:`). A turn is bounded by `timeout:` (5,000 ms), armed on the clock before the work begins, and watches the manager, stopping at its end. A failed read is tried again after `tick:` doubled per failure up to 30,000 ms; a killed or crashed one leaves the status as it was, since a crash is a bug and never a source's answer. It buffers its source's pushes and drains them once per burst (§4), polls a source that doesn't push every `tick:` while a reader reads it (`poll/1`), and runs its detector every `every:` (§5).
- **It publishes** each change in its table, ETS with `read_concurrency`: the chunks under `{id, write_seq}`, then one object of the index (§6.4.3), the held slots, the status and the params its reads ask (its key's, the description's defaults filled in), then the superseded versions deleted.
- **A reader reads alone** (`Macaw.Data.Manager.Reader.read/3`): the table looked up in the `Registry` and its window read with `Macaw.Data.Source.Manager.read/3` over lookups of it, finished for the request; a version superseded meanwhile is read again from the index published since. It never calls the manager, so a manager busy with a write holds no reader. A window not held is `{:loading, nil}`, unless the source is down. The table's heir keeps it `grace:` (60,000 ms) past the manager's end, so a reader that found it reads it whole.
- **Identical asks are finished once** (`Macaw.Data.Manager.Finished`): a finished window is kept in the table under its ask (the request but its `now`, viewer and subscription), its inputs (the `{id, write_seq}` of every published chunk it reads) and the served facts the chunks don't carry. The first asker claims it (`:ets.insert_new/2`) and finishes it in its own process; another reads the entry, or waits for the claimer's answer, or for its end and then takes the ask over. The manager deletes every entry one of whose inputs it superseded, and `info/2`'s `finished` counts the asks finished and the reductions they took.
- **It tells only the readers a change concerns:** after each burst, each process of a reader whose window covers a chunk put or dropped, of a reader whose window has become held or that its source can't answer, and of every reader when its status moved, is sent `{:macaw_data, :source, key, %{reader => status}}`, once per process. A reader is `{pid, name}`. Its status is a monitor reader's (§6.3): `:loading`, `:live`, `{:down, reason}` with the last data kept, and `:stale` once live and unanswered past `stale_after:`; a window the value refuses is that reader's `{:down, {:request, faults}}`.
- **The host's memory budget** (`memory:`, `Macaw.Data.Manager.Budget`): each manager puts its chunks' bytes in the budget's table after each publication. Over the budget, each manager's share is the budget in proportion to what it holds, every manager over its share evicts to it (§6.4.5) and tells the others, and it collects its heap once the work that evicted returns. `Macaw.Data.Manager.memory/1` reports the budget, each manager's bytes, the BEAM's binary memory and the ten processes holding the most, so a reader keeping evicted chunks alive is named. A manager that ends leaves the budget.
- **Lifetime:** while a reader is subscribed, and `linger:` (5,000 ms) after the last leaves, then it stops and unsubscribes its source. It monitors each reader's process, whose readers leave at its `:DOWN`. A crashed manager is restarted by its supervisor. `info/2` answers its state through a call that monitors it: `{:error, {:down, reason}}` for a manager that ended, `{:error, :timeout}` past its bound.
- **What stays in macaw_live** is the pages' side: a page's readers, its read turns, a visitor's overlay read through a manager's table (`Reader.read/4` there) and the reads a page holds in place of rows (`Read`), which name macaw's drawn states and overlay.

```test:managers-process-key
a manager's key names its source's entry by its external form's digest: equal entries one key, entries that differ two, and an entry holding its rows digested at under a fifth of a document walk of them
```

```test:managers-process-union
two readers subscribing overlapping windows of one source cause one manager to read their union, each row once, held once, and each reads its own window from it
```

```test:managers-process-poll
a polled time series is read every tick: only its open chunk and later, its settled chunks kept as they were published
```

```test:managers-process-readers
a reader reads published chunks without calling the manager: a manager suspended mid-write leaves every held window readable, through its key and through a host's reader; a host's reader reads a window not held by subscribing, waiting and reading, then leaves; the published status is read by its key without calling the manager, loading with none running, and info/1 asks the manager at its default bound
```

```test:managers-process-finished
readers asking one window at once finish it once, each answered the same delivery, and a one-off ask is finished in its asker's own process; an entry is deleted once its manager supersedes a chunk it read; a claimer answers every asker waiting, and one that ends leaves the ask to the next
```

```test:managers-process-budget
under the host's budget a manager evicts only uncovered chunks, never a covered or open one; a holder of evicted chunks is named, and once it ends none holds them; a manager that ends leaves the budget; a budget that is no positive integer is the supervisor's fault; a manager's share is the whole budget while the host fits it, and in proportion to what it holds once over
```

```test:managers-process-supervisor
macaw_data's own supervisor runs a named source's manager with no macaw_live, its children named from its name, its child spec a supervisor's under the name given; options it can't use are every fault at once, by key
```

```test:managers-process-notify
a manager subscribes to its source's topic through the transport given and reads what a change notice of its source names, and nothing for another's; a source told? says its owner tells is never polled, and one it doesn't is polled every tick
```

```test:managers-process-no-live
no module of the moved code names Phoenix or macaw_live's modules, and the check sees a planted one
```

### 6.5 The clock {#sources-running-clock}

**The runtime reads the clock in one place** (§6.2): a page once per pulse, its instant the surface's now, every request's `now`, every cell's context `now` and every event's `time`; a source manager (§6.4) once for the reads of a burst, their `now`, since it serves every page of the host. No source, component, cell or turn reads a clock. The clock moved here from macaw_live with the managers that read it (dco-tek/macaw/macaw#478 decision 6a, #450, #460).

`Macaw.Data.Clock` is a behavior over an argument, so a test's clock holds its state without a global. A clock is given as `{module, arg}`:

```elixir
@callback now(arg) :: DateTime.t()                     # UTC
@callback monotonic_ms(arg) :: integer()               # for debounces, ticks, backoffs, timeouts
@callback send_after(arg, pid(), term(), non_neg_integer()) :: reference()
@callback cancel(arg, reference()) :: :ok
```

- `Macaw.Data.Clock.clock?/1` says whether a value is a clock: `{module, arg}` of a loaded module exporting the four callbacks. A `clock:` option that isn't one is `{[:clock], {:type, :clock}}`.
- **`Macaw.Data.Clock.System`** is the system's (`DateTime.utc_now/0`, `System.monotonic_time(:millisecond)`, `Process.send_after/3`), the default, `{Macaw.Data.Clock.System, nil}`.
- **`Macaw.Data.Clock.Manual`**, shipped in `lib/` as test code the rules allowlist names: `start_link(at: datetime)`; `advance(clock, ms)` moves the wall and monotonic time and fires every timer due by then, in due order (two due at once in the order they were armed), each sent before it answers; `set(clock, datetime)` moves the wall time alone; `pending/1` the armed timers; `reads/1` how often the wall time was read, so a test shows a pulse reads it once. Every call waits for the clock with no timeout of its own. A test drives every debounce, tick, backoff and timeout with it and never sleeps ([macaw 00 §4.4](https://github.com/dcoai/macaw/blob/main/spec/00-overview.md#core-tests-state) rule 1).

```test:running-clock
the manual clock fires every timer due by an advance in due order whatever order they were armed in, cancels, moves the wall time and counts its reads; clock?/1 holds for the system and the manual clock and not for another module or term; the system clock reads UTC and a canceled timer never fires
```

## 7. Credentials {#sources-credentials}

<!-- surfex: deferred dco-tek/macaw/macaw_data#245: the host maps a source name to its configuration in the page runtime -->

Credentials and source configuration never appear in documents. A page names a source; the host maps the name to a configured source (its **source configuration**). For metresis, that is a per-domain token, ideally scoped (metresis#555). (visualize.md C1, D-141; metresis.md C11.)

## 8. The interaction event {#sources-event}

Every component emits interaction in **one struct**, `Macaw.Data.Event`, defined in `macaw_data` so that an adopter using no other Macaw library (visualize standalone) emits the same value it emits on a Macaw page (macaw_compose#22, decision 4; visualize#941):

```elixir
%Event{
  name:      String.t(),               # a name the component declares
  instance:  String.t(),               # the emitting instance's id (macaw_compose spec 01)
  element:   %{frame: id | nil, item: id | nil, path: [id]},  # path innermost first
  identity:  %{field => value} | nil,  # the declared identity of the item, when it maps to data
  value:     term,                     # the event's own value: a window, a chosen option
  initiator: :visitor | :system,
  time:      DateTime.t(),             # the surface's (or standalone holder's) now; never a clock read
  point:     {x, y} | nil,             # where, in the drawing; live only
  modifiers: [atom],
  row:       map | nil                 # the data row, delivered to the host, never recorded
}
```

`name`, `instance`, `initiator` and `time` are required to build one; the rest default: `element` to `%{frame: nil, item: nil, path: []}`, `modifiers` to `[]`, and `identity`, `value`, `point` and `row` to `nil`.

```test:event-struct
the struct can't be built without name, instance, initiator and time, and its defaults are the ones this section lists
```

- **The recorded form,** `Macaw.Data.Event.recordable/1`, drops `row` and `point`. Records, observation and state snapshots only ever see the recorded form, so **row values never reach them**. The `identity` and the event's own `value` do, and they can be personal; whether they are recorded is decided per state source by capture level ([macaw_compose 08](https://github.com/dcoai/macaw/blob/main/spec/08-records.md#records-stores)).
- **Building one:** `Macaw.Data.Event.new/1` builds an event from a keyword list or a map, checking every field: `name` and `instance` non-empty strings, `initiator` `:visitor` or `:system`, `time` a `DateTime`, `element` a map of `frame`, `item` and `path` with `path` a list (missing keys default to `nil`, `nil` and `[]`), `identity` and `row` a map or `nil`, `point` a pair of numbers or `nil`, `modifiers` a list of `:shift`, `:alt`, `:ctrl` and `:meta`. It returns `{:ok, event}` or `{:error, faults}`, a fault per bad field, **every one at once**, and a field the struct doesn't have is a fault too (`"is not an event field"`), never silently dropped. `Macaw.Data.Event.fields/0` lists the fields in this section's order, which an adopter's interim definition is checked against (macaw_compose spec 00 §5).

```test:event-fields
the struct's fields are exactly name, instance, element, identity, value, initiator, time, point, modifiers and row, and fields/0 returns them in that order
```

```test:event-new-defaults
new/1 with the four required fields builds an event whose element is %{frame: nil, item: nil, path: []}, modifiers [] and point nil
```

```test:event-new-faults
new/1 with a bad name, instance, initiator, time, point, modifiers, element and row and an unknown field returns every one of them as a fault, the unknown one as "is not an event field"
```

```test:event-new-valid
every event with non-empty name and instance, either initiator, a DateTime, modifiers from the four and a list path is accepted (property)
```

```test:event-recordable
recordable/1 drops row and point and keeps every other field, identity and value included
```

```test:event-recordable-no-row
no value of the row ever appears in the recorded form (property over rows carrying a unique marker)
```

### 8.1 Rules for the components that emit events {#sources-event-rules}

<!-- surfex: class component-rule -->

These bind the component that draws, not this library's code; each emitting library's conformance kit checks them (macaw_compose spec 12).

- **`element`** locates what was acted on: the component fills it. `item` is the element's stable id ([macaw_compose 05](https://github.com/dcoai/macaw/blob/main/spec/05-components.md#components-declares)); `path` lists **the item and its enclosing elements, innermost first** (a visual's mark is `[item]`; a prose component's element, its sections around it), aligned with visualize's established meaning (macaw_compose#65); `frame` is set only by components with an inner coordinate tree (a visual's frame), and is `nil` otherwise.
- **`initiator`**, which the component sets, separates the steps of a view path (a visitor did something) from its markers (the system did something) ([macaw_compose 08](https://github.com/dcoai/macaw/blob/main/spec/08-records.md#records-paths)). A paused animation is a system event.
- **`time`** is the holder's now, passed to the component; a component's event code never reads a clock for it. A Macaw surface always supplies its own clock, which tests and replays control, so a recorded path replays with its times. A **standalone holder** (a visualize chart outside any surface, whose host is its holder) may default its now to the host's wall clock, if the default stays injectable and is checked to answer a `DateTime` (macaw_compose#73, #91; visualize#955).
- **The drawn-token rule:** an event on an element that maps to data resolves against the drawing it landed on. Each drawing carries a token; an event whose token is not the current drawing's is dropped, never resolved against newer data. (visualize D-170.)
- **Identity is the declared identity** of the item (§1). Inference from other fields is allowed only for a visitor's one-off pick, never for tracking or recording. (visualize D-167.)

## 9. The conformance kit {#sources-conformance}

Every source runs **one kit**, `Macaw.Data.Source.Conformance`: the contract of §2–§4 as checks, so a provider proves conformance by running it rather than by reading this file. It is visualize's `Visualize.Feed.Conformance` (visualize spec 08 §12), with the checks a source's superset of a feed needs.

**Two layers.** `check(check, source, opts)` answers one check's **findings**, `{check, reason}` terms, `[]` for a source that passes; `check(source, opts)` runs them all, in the order of `checks/0`; `format/1` words a finding as a line a person reads. `use Macaw.Data.Source.Conformance, source: …` inside a module that uses `ExUnit.Case` writes one test per check, in a `describe` block, failing with the findings. The kit itself references no ExUnit function (`describe`, `test` and `flunk` appear only in the code `use` writes), so it loads in production. `use` refuses a missing `source:` and an unknown option at compile time; `check/3` answers its own options' faults as findings, never a raise (macaw_data#114, [00 §5](00-overview.md#data-errors)), so the test `use` writes fails with their words: `{check, {:unknown_check, checks}}` for an unknown check, `{check, {:option, key}}` for an option the kit does not take, `{check, {:request, ask}}` for a request with a key outside the seven below, and `{check, {:viewers, :two}}` for viewers that are not two.

**The nine checks:**

| Check | Holds |
|---|---|
| `:describe` | `describe/2`, given the host's `context:`, answers a description `Description.new/1` accepts as it stands; its schema is one `Schema.new/1` accepts, its version the content hash (§1.10); a measure the vocabulary refuses is its own finding, naming the field; a source naming `:window` has a `:time` or `:number` window field, one naming `:box` a `:point` one; a second describe answers the same description |
| `:deliveries` | each request, at each budget, answers a well-formed delivery (§3) naming the described version: every row field described; the window field holding values of its type; every other `:time` field instants; every declared identity field present; every row within the served window; no two rows of a series closer than the served resolution; the served window complete (an open fetch holds no row inside it that the delivery lacks); `capped` true only with a shortfall and false only without one; `stale` a boolean, as `capped` is (`{:malformed, probe, :stale, value}`); `reduced_by` `:source` only when the source reduced, and never `:runtime`, which is Macaw's (§2.4); `reduced_with` a `{name, count}` or `nil`, and stated only beside `reduced_by: :source` (`{:reduced_with, probe, value}`, macaw_data#246); `ordered` never `:runtime` or `:sample`, which are Macaw's too; `position` `nil`, since a probe names no subscription and only a snapshot taken for one states a position (§3, `{:position, probe, got}`, macaw_data#271) |
| `:supports` | `supports` is distinct capabilities, and each it names is true: the window kept (served within, no row outside), the box kept, every region range kept, `latest` one row per identity and none older than its last, an `order` kept (the rows in it, `ordered: :source`, and under a budget the first rows of the answer without one, compared by the order's readings, so rows it ties may be any of them), the budget never exceeded, `as_of` answered as of the instant asked (an origin names it, and an hour's later `now` changes nothing), `:push` subscribable; a source not naming `:push` refuses `subscribe/2` |
| `:push` | the handshake's first message is the schema; every pushed schema is valid; every pushed snapshot and increment is well formed, within its served window, and after the schema it names; a snapshot states its position (`{:snapshot_position, got}`), and the increments are numbered one past it, or from `1` with none, each one past the last (`{:numbering, expected, got}`); every increment is at the subscription's resolution (§4.3, macaw_data#269), the `served.resolution` of its first snapshot, pushed or fetched: the check fetches the snapshot a holder hands off to (§4.1), the first request with no budget and `subscription:` its reference, after what arrived with the handshake, so a snapshot pushed on subscribe comes first; one at another is `{:resolution, expected, got}` (`nil` equal only to `nil`), and a subscribed fetch answering no delivery is a finding; that fetch states its position as a pushed snapshot does (§3, §4.1, macaw_data#271), a non-negative integer, else `{:subscribed_position, got}`, and the increments after it are numbered past it, or past what was numbered already where it is older (a stale snapshot, which a holder drops); `push:` makes an increment arrive (§4); and every increment shows only the kinds of change the description's `sees` declares (§2.1, dco-tek/macaw/macaw#108), else `{:sees, declared, kind, seq}` for each kind it shows beyond them: a retraction whose identity the same increment inserts again is an update, any other retraction a deletion, a replacement a deletion unless it names its identities and gives a row of each (an update), and its other rows inserts; no `sees`, no claim and no finding |
| `:errors` | requests no source can read (a window of no times, of either kind, mixed; an inverted window of numbers and of two kinds of time, which `fetch/3` refuses itself, §2.2; a box; a region over an unknown field with `latest`) answer values, a delivery or an error, never a crash; an undeclared parameter never reaches the source (`{:error, {:params, faults}}`, §2.2); `unsubscribe/2` of an unknown reference is `:ok`; a `down:` source answers errors to `describe`, `fetch` and `subscribe`, never a stale answer (a `{:ok, delivery}`, stale or not, is `{:answered_down, call, answer}`) |
| `:unsubscribe` | after `unsubscribe/2`, a push made by `push:` delivers nothing |
| `:determinism` | one request, one `now`: two fetches give one answer, the same rows and served terms. A row stamped after `now` arrived between them and is not compared. An answer depends on the request, never on a clock the source reads |
| `:viewers` | a source declaring `viewer_independent` answers the two `viewers:` alike, which pooling across viewers (§6) relies on |
| `:monitor` | each request, at each budget, read through a `Macaw.Data.Monitor` (§6.3) as one reader: a tick makes it `:live` (`{:monitor_status, probe, status}`), its delivery is the answer finished for it alone, every row without a budget and as many rows, each one the answer holds, under one (`{:monitor_rows, probe, got, expected}`); a source naming `:push`, after `push:`, keeps the reader live with no error and holds more (`{:monitor_push, probe, why}`): a snapshot claiming increments it does not reflect, or increments at another resolution than its fetches (§4.3), fail it; a probe the monitor refuses is `{:monitor_faults, probe, faults}` |

```test:conformance-sees
the push check refuses a pushing source whose increments delete under sees inserts or inserts and updates, or update under inserts, naming the kind and the increment, and passes the same source declaring all, or none; a retraction its increment inserts again is an update, a replacement naming identities it gives rows for an update and any other a deletion
```

**Requests.** `requests:` lists what is asked, each a keyword list of request fields among `params`, `window`, `box`, `region`, `latest`, `order` and `as_of` (`[[]]` by default), each fetched at every one of `budgets:` (`[nil, 5]`), at `now:` (the moment the check starts by default) and as the first of `viewers:`. A capability the source names that no request probes is a finding (`{:no_probe, capability}`), and so is a request the schema cannot answer (`{:probe, ask, faults}`): both are the run's to fix. **A parameter whose default is `nil`** (§2.2) is also asked given `nil`, on the first request, under `:deliveries`, whatever `requests:` names, so a source that declares one and cannot read `nil` is a finding. The other options are `context:`, `as_of:` (a day before `now` by default), `push:`, `down:`, `timeout:`, `reductions:`, `processes:` and `quiet:`.

**Isolation.** Every callback runs in a process of its own (`Macaw.Data.Bounded`), so a raise or an exit is a finding (`{:raised, call, reason}`), not a crash of the check, and a raise logs no error-level message: the process is spawned through `:proc_lib`, and the finding is its report ([02 §6.4](02-derived.md#derived-runner), macaw_data#79). A callback is judged by the **reductions** its process spends against `reductions:`, the source author's cost budget (`nil` makes no cost claim), with the reductions of the named `processes:` during the call added for a source that works in a server; liveness is a separate wall-clock bound, `timeout:`, for a call blocked in `receive`, which is `{:hung, call, timeout}`. A budgeted callback still working when `timeout:` passes is left to its budget, so a slow one on a loaded host is judged by its count, never hung (macaw_data#33); a callback with no budget has only the clock, and past it is hung whatever it is doing. **Load changes no verdict:** nothing is judged by the clock but a hang.

The kit is **ported, not reinvented**, so visualize's feeds keep their checks when they become sources; the adapter that runs it over them is visualize's (macaw_compose#58, #112).

```test:conformance-honest
an honest source passes every check, with a down source and declared identities too; a source that cannot describe stops each check with the reason; a finding reads as a line naming its check
```

```test:conformance-flaws
every flaw of the broken sources fails the check it targets with the finding that names it, every check is failed by some flaw, and every finding formats as a line
```

```test:conformance-nil-default
a source declaring a nil default that reads nil passes every check; one that can't is a raised finding under deliveries even when every request names the parameter with a value; a source with no nil default is asked nothing more
```

```test:conformance-errors
a down source that answers describe, fetch and subscribe is three findings; a source raising on an unreadable request is a raised finding, not a crash, and logs no error-level message
```

```test:conformance-stale
a source serving stale answers passes every check; one whose stale is not a boolean is a malformed finding naming stale; a down source answering a stale delivery is answered_down
```

```test:conformance-probes
a capability no request probes is a no_probe finding for the window, budget, push, region and box; a request the schema cannot answer is a probe finding; a request key outside the seven is refused
```

```test:conformance-order
a source that orders its rows passes; one serving them out of the order, one not stating ordered: :source, one serving a sorted sample under a budget, and one stating :runtime each fail with their finding; a source naming :order with no request to probe it is no_probe; an order the schema cannot answer is a probe finding
```

```test:conformance-use
use writes one test per check into each describe block, refuses a missing source and an unknown option at compile time, and an unknown check, an unknown option, a request key outside the seven and viewers that are not two are each check/3's finding
```

```test:conformance-load
idle and with every scheduler saturated the verdicts agree: a correct source passes, a budget of one reduction fails describe while a generous one passes, an endless fetch is stopped at its budget, a blocked one is hung at the bound, and work in another process counts only when that process is named
```

```test:conformance-monitor
every source the kit runs passes the monitor check; a snapshot claiming increments it does not reflect fails it with monitor_push; a source whose rows do not pack is a monitor_status finding; one whose answer moves between fetches is a monitor_rows finding; every finding formats as a line
```

```test:conformance-push-position
a snapshot fetched for the subscription stating no position is a push finding, and the increments after one are numbered past it; an answer to a probe stating a position is a deliveries finding; each formats as a line; an honest source states the count of increments sent to the subscription and none to any other fetch, and passes
```

```test:conformance-push-resolution
an increment at another resolution than the subscription's first snapshot, fetched for the subscription or pushed on subscribe, is a push finding naming both, and formats as a line; an honest source passes
```

## 10. Sources macaw_data ships {#sources-shipped}

The sources every host reaches for first, built on the contract alone, each passing the kit (§9). They are ported from visualize's feeds, so visualize adopts them in place of its own (visualize's overlap review, macaw_data#248 to #250). Each constructor answers `{:ok, source}` or every fault at once, with a `!` twin ([00 §5](00-overview.md#data-errors)).

### 10.1 Generated signals {#sources-signal}

**`Macaw.Data.Source.Signal`: rows that are a pure function of the tick** (macaw_data#250), so a design under construction moves and replays without a host supplying any data.
- **A signal** is a kind, `:sine`, `:square`, `:random` or `:discrete`, its fields, the first the tick and the rest values, and a wave's shape: `window` (rows in a tick's own window, 24), `period` (12), `min` and `max` (0 and 100) and `seed` (0). `rows(signal, tick)` is one row a tick from `tick − window + 1` to `tick`, none below zero; `rows(signal, from, to)` one row a tick over a span. Each value column follows its kind, shifted from the last so no two columns are one line: a sine between `min` and `max` from the midpoint; a square at `max` the first half of each period; a random value drawn from a stream of its own per seed, column and tick, so a tick's value never depends on the window it is seen through; a discrete count from `min` that wraps past `max`. The rows are visualize's for the same tick, bit for bit.
- **As a source** it is pulled, never pushed, and honors `:window`. Its present tick is fixed (`tick:`), or read from the request's `now`, `every:` milliseconds a tick from `origin:` (the Unix epoch by default): one request with one `now` has one answer (§2.3). Its schema describes the tick as the `:number` window field labeled `"Tick"`, every other field `:number`, under `describe:`'s descriptions merged field by field. A window is ticks, served up to the present tick, at most `limit:` rows (10,000) and `capped` beyond; a window that is not ticks is `{:error, {:window, window}}`. Its rows are a chunked table of the signal's origin, a tick its resolution, so a tick's row sits in one chunk on every fetch.
- **Its faults** are `{[:kind], {:enum, kinds}}`, `{[:fields], {:type, :fields}}` for anything but distinct atom or string names, at least one, `{[key], {:type, type}}` for an option of the wrong type, `{[key], :unknown_key}` for one it does not take, and the schema's faults under `[:describe]`.

```test:signal-rows
the rows are visualize's for the same tick, bit for bit, for every kind; a sine starts at the midpoint, a square alternates each half period, a random replays under its seed and a tick's value never depends on the window, a discrete counts and wraps
```

```test:signal-source
the present is the fixed tick or the request's now counted from the origin, a window is ticks served up to it and capped past the limit, a window that is not ticks is the source's error; the kit passes for a fixed and a clocked signal; one request, one now, one answer, a tick's row the same through every window (property)
```

```test:signal-faults
a bad kind, fields or option is each its fault, every one at once, an unknown option and a description the schema refuses too; new!/3 raises them in words
```

### 10.2 A combined source, routed by window {#sources-combined}

**`Macaw.Data.Source.Combined`: one source over several, routed by window** (macaw_data#249), so live data and its history read as one source: an in-process source holding the last hour in front of a store holding everything.
- **Parts, freshest first,** each a source described with no context, or `{source, context}` described with its own. `new(parts, opts)` answers `{[], {:type, :parts}}` for anything but a non-empty list, `{[i], {:type, :part}}` for an element that is neither, and `{[key], :unknown_key}` for an option (it takes none).
- **One schema, the first part's, whole.** Every later part's schema must be compatible with it (§1.9) and window over the same field; otherwise describe and fetch answer `{:error, {:combined_schema, faults}}`, each `{position, field, reason}`, a later part windowing over another field `{position, field, {:window, first, later}}`. A first schema with no `:time` or `:number` window field is `{:error, :combined_window_field}`. A later part's rows are read in the first's words: keyed by the first part's spellings, numbers converted into its units, a window over a field in other units converted both ways, and fields only the later schema describes dropped. The first part's rows are never touched. A later part's rows that cannot be read so are `{:error, {:combined_part, position, faults}}`.
- **Its description is its parts'** (macaw_data#277), each fact of §2.1 by one rule, so `fetch/3` checks a request against what every part takes:
  - **`params`, the first part's, and every later part takes each of them:** every part is asked the request's parameters as they are, the first's defaults filled in, and a part refuses a parameter it does not declare (§2.2). So each later part declares each of the first's parameters, taking every value the first's takes: of its type or a `:term`, within its closed `values` if it has any, and `nil` where the first's default is `nil`. Otherwise describe and fetch answer `{:error, {:combined_params, faults}}`, each `{position, name, :missing}` or `{position, name, {:narrower, first, later}}`, the two declarations. A later part's own other parameters are not the combination's, and it is asked them at their defaults. Asking each part only the parameters it declares would mix rows the parameter chose with rows it never touched.
  - **`viewer_independent` only when every part declares it:** one part answering by viewer makes the union do so, and pooling across viewers (§6) would show one person's rows to another.
  - **`lateness`, `idle_after` and `chunk_span`, the first part's:** they bound a subscription's increments (§4.4), say when its deliveries may pause (02 §8.6) and size its held chunks (§1.1.3), and the subscription, its increments and the schema's units are the first part's.
  - **`schema` and `supports`** as above and below.
- **Routing:** the first part is asked the window; what it served starts at its served window's `from`, else its earliest row, and the rest of the window, before that, goes to the next part, and so on until a part covers the window's `from`. A part keeps its rows in `[from, upper]` while no fresher part has served (the window's `to`, inclusive), and in `[from, served)` after, at least the first part's resolution before `served` (below): a row at a seam comes from the fresher part alone, and a part serving from after the window's end hands on that end. A part's error is the combination's. The window is capped when no part reaches its `from`, and an open window takes what every part holds.
- **The request** goes to every part with only the window routed, its `subscription` to the first part alone. **What finishing does over the union no part is asked** (macaw_data#273): a part's request has no region, no `latest`, no `order`, no `budget` and no `reduce`, so each part answers every row it holds in its window and finishing (§2.4) orders and reduces the union once, by the reader's reducer, never past the budget. A part's own cut would be no cut of the union: it would reduce its slice alone, to the whole budget, at a seam the reader never sees, and the combination could not say what was done to its rows. `as_of`, `params`, `viewer` and `now` say which relation is read, not what is done to its rows, and reach every part as they are. The combination honors `:window`; `:push` when its first part does, its subscription, and so its pushes, the first part's; and `:as_of` when every part does, so the union is as of the instant asked.
- **Its delivery states what the parts said of their answers** (macaw_data#275), each served fact (§3) by one rule, so a reader of the union is told what a reader of each part would be:
  - **`stale`, when any part asked answered stale,** whether it kept rows or none: such a part may lack rows of the window it was asked, so the union may be out of date. A part the window never reached was not asked and says nothing of the answer.
  - **`note`, every part's,** each line once, the freshest part's first, joined by `"; "`; `nil` when no part has one.
  - **`params`, the first part's:** every part is asked the one request's parameters.
  - **`capped`, when the oldest part asked stops short of the window's `from`, or says it is capped:** no later part stands behind it. A fresher part's cut is handed on to the next, which serves it.
  - **`complete_until`, the least claim of every part asked,** a later part's read in the first's units, and none when any part claims none: below it no part expects a change. A snapshot taken for a subscription, its `position` stated, claims the first part's: one subscription's claim never moves back (§4.4), and its increments are the first part's.
  - **`position` and `resolution`, the first part's,** its subscription's (§4.1, §4.3).
  - **No later part's rows are finer than that resolution** (macaw_data#278). A resolution is one fact of an answer, and a subscription keeps one (§4.3), so the union states the first part's and its rows must not lie closer together than it says (§3, the kit's `:deliveries`). Where the first part's resolution has a spacing (a positive number in the window field's units, seconds over a `:time` field, or `:second`, `:minute`, `:hour`, `:day` or `:week` over a `:time` field, as the kit reads it), every later part that kept rows states a resolution at least as wide, a number read in the first's units; one finer, or one with no spacing to compare (none, or a name the field has no span for), is `{:error, {:combined_resolution, position, theirs, first}}`. A coarser history, a rollup behind raw live data, combines. A part that kept no rows says nothing of the union's spacing, and a first part stating no resolution claims none, so any later part combines behind it. Resolution is known only per answer, never described, so the fetch is the earliest it can fail; stating the finest instead would tell a pull and a subscribed reader of one relation two spacings, and coarsening a finer part's rows would need an aggregation per field no part asked for.
  - **No row lies closer than that resolution to a fresher part's** (macaw_data#282). Two parts at one resolution need not share a grid: a history at 10 from 0 holds 50, a live part at 10 from 55 starts there, and the union's 50 and 55 would be closer than the 10 it states. So a later part keeps only its rows at least the first part's spacing (as above, read as the kit reads it, with its tolerance) before the fresher part's served start: `served − t ≥ spacing`, a `:time` field's in seconds. Only rows in `(served − spacing, served)` are dropped: none where the grids align (a row exactly a spacing before is kept), and, since a later part's rows of a series lie at least a spacing apart, at most one of each series. A first part stating no spacing drops none. What a part reached (its served window's `from`, else its earliest row the window kept, dropped or not) is judged before the drop, so dropping a row changes no coverage and caps nothing. Between two parts at one resolution, the fresher's first row at its served start, the seam is then under two spacings wide, narrower than one missed reading on either grid; and a reader draws a gap by the field's `continuity` (§1.6), never by the resolution, so only a source declaring a continuity narrower than that sees a break there. Keeping the near row instead would break the stated spacing for every reader; stating no resolution for an answer whose seam is off its grid would tell a pull and a subscribed reader of one relation two spacings, since the subscription's snapshot keeps the first part's (§4.3); and judging the spacing within each part alone would weaken what the resolution promises every reader of the union (§3).
  - **`window`, routed** as above.
  - **None of `reduced_by`, `reduced_with` and `ordered`:** no part is asked a budget, a reducer or an order, so what a part says of them is no fact of the union, and finishing states them of the union. **No `origin`:** a part's names that part and the request it was asked.
  - The schema's version is the first part's, and `names` and `types` the concatenated rows' own. A part's fact that no delivery takes, a `stale` that is no boolean, say, is not dropped: it is `{:error, {:combined_delivery, faults}}`.

- **Tables stay tables:** where every part kept a table of the same columns, the combination's rows are one table of their chunks, each kept run a slice, copied nowhere; a part of rows makes the combination's rows rows.

```test:combined-route
the freshest part serves what it holds and the next the rest; a window the freshest covers is not asked of the history; a history ignoring the window gives only what is older; an unreached window is capped and an open one takes everything; a part's error and a served fact no delivery takes are the combination's; tables are concatenated as their chunks; over gaps, open bounds, seams and every kind of time each time appears once, from the freshest part holding it (property); the kit passes
```

```test:combined-schema
a compatible schema of another version combines and the first's is the combination's; no window field is refused; a later part's rows read in the first's names and units, extra fields dropped, an undescribed column left; every incompatibility is reported with its part's position, a window over another field among them; a window field in other units is converted both ways; rows that cannot be read are the part's fault
```

```test:combined-push
a combination pushes when its first part does, its subscription the first part's, its snapshot for it at that part's position and any other answer at none, and the kit passes it; one over parts that do not push refuses a subscription
```

```test:combined-request
every part is asked the window alone, with no region, latest, order, budget or reducer, and as_of, the viewer and now as they are; the union is ordered and reduced once by finishing, never past the budget; :as_of is named exactly when every part names it; a combination of parts honoring a budget passes the kit at a budget
```

```test:combined-served
a stale part, the freshest or the history, rows or none, makes the combination stale and one never asked does not; for generated stale flags over parts the combination is stale exactly when a part asked was (property); notes are joined each once, the freshest first, the params the first part's; an oldest part capped though it reaches the window's start is capped, a fresher one's cut is not; complete_until is the least claim of the parts asked, none with any none, the first's for a subscription's snapshot, a later part's converted into the first's units; no reduction, order or origin is a part's to state; a stale that is no boolean is the combination's fault; a combination with a stale part passes the kit and is stale on every probe
```

```test:combined-description
a combination takes the first part's parameters, and fetch/3 asks every part a value given; a later part lacking one, or taking less of it, is the combined_params fault from describe and fetch; it is viewer independent only when every part is, and its lateness, idle_after and chunk_span are the first part's; a combination of parameterized, viewer-independent parts passes the kit with a request naming a parameter
```

```test:combined-resolution
a later part keeping rows finer than the first part's resolution, by a number, a name over a time field or after converting its units, or stating no resolution behind one that does, is the combined_resolution fault, worded; a coarser or equal part combines and the first's resolution is the union's; a part keeping no rows and a first part stating none impose nothing; the kit finds the fault for a finer history and passes a coarser one
```

```test:combined-seam
a later part's row less than the first part's resolution before the fresher part's start is dropped, as rows and as a table, a row exactly a resolution before kept and aligned grids losing none; a coarser history and a first part stating no resolution likewise; a named resolution over a time field is its seconds; dropping a part's only row changes no coverage; for generated resolutions, offsets, series and windows no two rows of a series are closer than the resolution, aligned grids drop no row and at most one row of a series is dropped (property); the kit passes two parts at one resolution on offset grids
```

```test:combined-faults
new/2 refuses what is no non-empty list, a part that is no source or pair, and an option; new!/2 raises the faults in words; a part that is no source is describe's not_a_source
```

### 10.3 Telemetry {#sources-telemetry}

**`Macaw.Data.Source.Telemetry`: an in-process `:telemetry` collector, one push source per metric** (macaw_data#250), so a dashboard reads Phoenix, Ecto or a host's own measurements with nothing written.
- **The collector** is a process the host starts and supervises: `start_link(metrics: definitions)` attaches one handler for the definitions' events, judges every definition and option in the caller first, and answers `{:ok, pid}` or every fault with nothing started (`{[:metrics], :required}`, `{[:metrics], {:type, :metrics}}`, `{[:metrics, i], {:type, :metric}}` for an element that is no definition, `{[:metrics, i | path], reason}` for a fact the schema refuses or a fact key it does not take, an option's `{[key], {:type, type}}` or `{[key], :unknown_key}`). A definition is a `Telemetry.Metrics` struct read by its fields and its struct's name, so the library takes no dependency on `telemetry_metrics`. **`:telemetry` is optional** ([00 §3](00-overview.md#data-dependencies)): without it the module compiles and `start_link/1` answers `{:error, :no_telemetry}`. Options: `keep:` (rows kept per metric, 10,000), `every:` (the push interval in milliseconds, 1,000; `nil` pushes only on `flush/1`), `clock:` (microseconds, the system's by default), `name:` and `facts_key:` (`:macaw`).
- **A metric's source** (`sources/1` by dotted name, `source/2`; two definitions of one name keyed by their kind as well) has rows `%{t: DateTime, value: v}` plus the metric's tags, and a schema saying so: `t` the `:time` window field, `value` labeled with the definition's description (else its name), in its unit as a UCUM code ([03](03-units.md)) with the quantity it implies (a counter `"1"`, a `:native` unit none), its `metric_kind` `:counter` for a counter or a sum and `:gauge` otherwise, each tag a category. The definition's `reporter_options[facts_key]` adds exactly `polarity`, `bounds`, `target` and `metric_kind`. A counter's value is the count so far for its tags, a sum's the running total, every other kind's the measurement; a definition's `keep` and a measurement function apply, and an event without the measurement is no row.
- **Rows are stamped on receipt** by the collector's clock, strictly increasing, and the newest `keep:` kept. A window of `DateTime` bounds is honored, served up to the request's `now` and never past it, so one request with one `now` has one answer (§2.3); a window before the kept rows is capped; any other window is `{:error, {:window, window}}`, an unknown metric `{:error, {:unknown_metric, name}}`.
- **Pushes** (§4): the schema at subscription, then every `every:` an increment of the rows new since the last flush, numbered from 1 for each subscription; a fetch under a subscription is its snapshot at the last increment's number, without the rows waiting for the next. A subscriber that exits is dropped.
- **Calls answer values:** a collector that is gone is `{:error, :noproc}`, one that stops during a call `{:error, {:down, reason}}`, one that does not answer in time `{:error, :timeout}`; the caller is never linked to the collector's fate, and a stopped collector's handler is detached.

```test:telemetry-schema
the schema from the definitions: labels, UCUM units, the quantity, a counter's count, a tag's category, each kind's metric_kind, the facts under the facts key with an explicit metric_kind winning, another reporter's options unread; a combination keeps the telemetry source's facts in front of a history
```

```test:telemetry-rows
a summary row is the measurement converted, a counter's the count per tag, a sum's the running total; keep and a measurement function apply and a missing measurement is no row; a window of DateTimes is honored up to now and capped before the kept rows; a window that is none and an unknown metric are errors; one request, one now, one answer
```

```test:telemetry-push
the schema arrives first, then the rows new since the last flush, numbered from 1 per subscription, nothing after unsubscribing; a fetch under a subscription is its snapshot at its last increment without the rows waiting; a subscriber that exits is dropped; every: flushes on its own; the kit passes
```

```test:telemetry-faults
start_link judges every definition and option in the caller, every fault at once, nothing attached; start_link! raises them in words
```

```test:telemetry-life
calls answer values when the collector is gone and its handler is detached; a collector that stops during a call is a value, not an exit
```

#### 10.3.1 Units {#sources-telemetry-units}

`Macaw.Data.Source.Telemetry.unit/1` maps the unit atom a `Telemetry.Metrics` definition carries — or the `to` of its `{from, to}` conversion — to a code. macaw_data does not depend on `telemetry_metrics`; this is a table of atoms:

| Atom | Code |
|---|---|
| `:second` | `s` |
| `:millisecond` | `ms` |
| `:microsecond` | `us` |
| `:nanosecond` | `ns` |
| `:minute` | `min` |
| `:hour` | `h` |
| `:day` | `d` |
| `:byte` | `By` |
| `:kilobyte` | `kBy` |
| `:megabyte` | `MBy` |
| `:gigabyte` | `GBy` |
| `:kibibyte` | `KiBy` |
| `:mebibyte` | `MiBy` |
| `:gibibyte` | `GiBy` |
| `:bit` | `bit` |
| `:kilobit` | `kbit` |
| `:megabit` | `Mbit` |
| `:percent` | `%` |
| `:unit` | `1` |
| `:hertz` | `Hz` |
| `:celsius` | `Cel` |
| `:fahrenheit` | `[degF]` |
| `:kelvin` | `K` |
| `:meter`, `:metre` <!-- spelling: allow --> | `m` |
| `:watt` | `W` |
| `:kilowatt` | `kW` |
| `:joule` | `J` |
| `:pascal` | `Pa` |

It returns `{:ok, code}`, a code of [03 §1](03-units.md#units-codes), `{:error, :native}` for `:native` — a measurement in the VM's native time unit has no fixed size, and a definition converts it first (`unit: {:native, :millisecond}`) — and `{:error, {:unknown, atom}}` for any other atom, so a misspelled unit is refused rather than turned into an annotation. `:unit` is `Telemetry.Metrics`' own default, the dimensionless `1`. (`Telemetry.Metrics` converts `:kilobyte` by 1,000, which is UCUM's `kBy`.)

```test:units-telemetry-map
every Telemetry.Metrics unit atom of the table maps to its code, a {from, to} pair to its target, and :native and an unknown atom are refused
```

### 10.4 Static {#sources-static}

**`Macaw.Data.Source.Static`: a source of fixed data** (macaw_data#308), so a tutorial, a test fixture or a demo reads rows written once with no source of its own (research #36's static source).
- **`new(rows, opts)`** takes rows in any shape a delivery takes (§3): row maps, tuples or a tensor with `names:`, a map or keyword list of columns, or a `Macaw.Data.Table`. Its schema is `schema:`, a `%Schema{}` or the fields `Schema.new/1` takes (a schema's map form is macaw's to read, §1.11); without one, the schema is inferred, each column of the type `Table.column_types/1` reads, a column it leaves out (mixed or empty) `:text`, and the one `:time` column, when there is exactly one, the window field. The description's other facts are its options (§2.1): `params:`, `viewer_independent:` (`true`), `lateness:`, `idle_after:` and `chunk_span:`.
- **The rows are judged against the schema** as the kit judges a source's answer (§9's `:deliveries`), so a static source passes the kit as built: a column the schema does not describe is `{[:rows, name], :undescribed}`, a value its field's type does not pack `{[:rows, name, i], {:type, type}}` (a table's column of another type `{[:rows, name], {:type, type}}`), and a declared identity field without a value in some row `{[:rows, name], :no_identity}`. Tuple rows without names are `{[:names], :required}`.
- **Its faults** are besides `{[], {:type, :keyword}}` and `{[key], :unknown_key}` for its options, `Delivery.new/2`'s for the rows and names, the schema's under `[:schema]` (`{[:schema], {:type, :schema}}` for a term that is neither a schema nor a map of its fields), and `Description.new/1`'s.
- **As a source** it is pulled, never pushed, and `describe/2` reads the value alone, no I/O. It answers every request with its rows as given, naming its schema's version and serving the request's parameters, defaults filled in. **`supports` is what the stored answer honors without recomputing it:** one stored answer honors no capability for every request, so it is `[]`, and a window, box, region, `latest`, order or budget a request asks is finished by the runtime (§2.4), which only removes rows. A static source never trims, re-orders or reduces its own rows. **It reads no clock:** the request's `now` is the only time there is, so one request has one answer whatever its `now`. It answers every viewer alike. It is a plain value, holding no process.

- **`capture(delivery, description)`** takes a delivery as some source answered it and that source's description. Fetched again, it answers **the same delivery**: the same rows and every served fact (`window`, `resolution`, `capped`, `stale`, `reduced_by`, `reduced_with`, `ordered`, `params`, `note`, `position`, `complete_until`) and its `origin`, so a printout (macaw#334) draws the states it was taken with (`stale`, `capped`), never a fresh `live`, and `as_of` is the captured one. Its description is the captured source's, its parameters, `lateness`, `idle_after` and `chunk_span` kept, with `supports: []`, so a request asking another window, order or budget is finished by the runtime and the stored rows are never recomputed, and `viewer_independent: true`: a captured answer is the rows of the viewer it was taken for, shown to whoever reads the static source. Its faults: `{[:delivery], {:type, :delivery}}` and `{[:description], {:type, :description}}` for a term that is neither; each one's own, judged again by `Delivery.new/2` and `Description.new/1` under its key, since a struct built by hand may hold anything; `{[:delivery, :retracted], :increment}` and `{[:delivery, :replace], :increment}` for a pushed increment's changes, since a captured answer is a snapshot (§2.5); `{[:delivery, :schema], {:version, named, described}}` for a delivery naming another schema version than the description's; and the rows' faults against the schema, as `new/2` judges them, under `[:delivery, :rows]`.
- **Its map and JSON forms are macaw's,** `Macaw.Definition.Static` ([macaw 15 §3](https://github.com/dcoai/macaw/blob/main/spec/15-definitions.md#definitions-static), macaw_data#454), so a captured static source travels in a bundle macaw writes. It reads one back by the parts below, which judge what it read as `capture/2` judges an answer.
- **`new/2` and `capture/2` never raise on untrusted input** ([00 §5](00-overview.md#data-errors)): each answers `{:ok, source}` or `{:error, faults}`, with a `!` twin raising exactly those faults.
- **Its parts are public** (macaw_data#453), so a reader of a document builds the source it read from public functions alone:
  - **`assemble(delivery, description, opts)`** takes the parts as `Delivery.new/2` and `Description.new/1` answer them and judges neither again, as `capture/2` judges an answer another source gave. It checks only what holds them together: the delivery names the description's schema version (`{[:delivery, :schema], {:version, named, described}}`), the description supports nothing (`{[:description, :supports], :static}`), and the rows are the schema's, their faults under `[:delivery]`. Its one option, `captured:` (a boolean, `false` by default), says whether the delivery is a captured answer. A part that is none is `{[:delivery], {:type, :delivery}}` or `{[:description], {:type, :description}}`, options that are no keyword list `{[], {:type, :keyword}}`, an unknown one `{[key], :unknown_key}`, and a `captured:` that is no boolean `{[:captured], {:type, :boolean}}`, every fault at once;
  - **`judge(delivery, schema)`** holds a delivery's rows to a schema as the kit does: `{:ok, table}`, the table they pack into under the schema's types, which `new/2` and `assemble/3` judge with and a writer of the rows writes; or every fault of the first check that fails, in order: the rows' names, then a column undescribed, then a value its type doesn't pack, then an identity without a value. A delivery or a schema that is none is `{[:delivery], {:type, :delivery}}` or `{[:schema], {:type, :schema}}`.

```test:static-new
rows as row maps, tuples with names, a column map, keyword columns and a table, under a schema given as a struct or its fields, answer as given and name its version; an inferred schema types each column by column_types/1, a mixed or empty one text, a sole time column the window field; the description's options are a description's, supports empty and viewer independence true by default
```

```test:static-source
the kit passes for rows inferred, tuples with names, columns under a schema with parameters, and a table; it is pull only, describe reads the value alone, and fetches at any now and by any viewer answer alike; it is a plain value; the request's parameters are served; a window, an order and a budget are finished by the runtime, the source's rows untouched; for generated rows and requests the rows come back as given
```

```test:static-faults
an unknown option, options that are no keyword list, rows of no shape, a schema that is none, tuples without names, a schema's own fault, an undescribed column, a value its type does not pack, a table's column of another type, an identity without a value and a description's fault are each answered; new!/2 raises them in words
```

```test:static-capture
a signal's, a combination's and a stale answer, captured, fetched at any now and by any viewer, answer the same delivery and, finished for their request, draw alike; the kit passes for a captured signal and a captured stale answer; the captured description keeps the parameters and spans, supports nothing and is viewer independent; another window, order or budget is finished by the runtime, the stored rows untouched; for generated deliveries of every served fact, capture then fetch answers an equal delivery, drawn alike; what is no delivery or description, an increment, another schema version, a malformed hand-built delivery and an undescribed column are each refused, every fault at once, and capture!/2 raises them in words
```

```test:static-assemble
a source's own parts assemble to the source new/2 built, captured when asked; a delivery naming another version and a supporting description are answered together, rows the schema doesn't describe under the delivery; parts that are none, options that are no keyword list, an unknown option and a captured: that is no boolean are answered at once, never raised
```

```test:static-judge
the rows pack under the schema's types into the table, or the first failing check's faults: a value its type doesn't pack before an identity without a value; a delivery or a schema that is none is answered, never raised
```
