# 04 — Operations {#operations}

The operations a design applies to its data and the operations a derived source may call are **the same code**, here in `macaw_data` beside derived sources (macaw_compose#22, decision 11; R18 of `design/visualize-alignment.md`). A computation therefore moves between a design and a derived source unchanged, and a metresis feed and a visualize chart reduce data the same way. This file is visualize's spec/14 §5.4.1 (the data steps) and its proposals visualize#886 (the transform behavior) and visualize#909 (the aggregate behavior), both folded into Macaw by the owner on 2026-10-26, adapted to Macaw's contracts (macaw_compose#83):

- **a transform reads and returns a `Macaw.Data.Table`** ([01 §1.1](01-sources.md#sources-table)), the currency of deliveries; rows are a view at the edge;
- **names are strings, matched by spelling.** A document's op name, option key, enum value or column name is read by spelling against the library's own vocabulary, and no atom is ever made from one. A column a step adds is named by the node's `as`, as it spells it, else by the step's default name, a string (`"count"`, `"x0"`): visualize's defaults are atoms, Macaw's are strings, as derived sources' joined fields are (02 §1.4);
- **the registry is explicit and default closed** (§2): `macaw_data`'s own package is always in, and anything else only when a host enables its package;
- **transforms that need geometry** (layouts, geographic operations) implement the same behavior and declare it (`needs: [:frame]`, §1.1). They live in the package that draws, never here, and are never reachable from a derived source, which has no frame.

| Module | What it is |
|---|---|
| `Macaw.Data.Transform` | the transform behavior (§1.1) |
| `Macaw.Data.Aggregate` | the aggregate behavior (§1.2) |
| `Macaw.Data.Operations` | `macaw_data`'s own package, the registry, and running nodes and aggregates (§2, §3) |
| `Macaw.Data.Operations.Option` | option declarations, their types and their checks (§1.3) |
| `Macaw.Data.Operations.Transforms.*`, `Macaw.Data.Operations.Aggregates.*` | one module per table operation (§4) and per statistic (§5); `Aggregates.all/0` lists the statistics |
| `Macaw.Data.Stack`, `Macaw.Data.FFT` | the engines of `stack` and `spectrum`, ported from `Visualize.Shape.Stack` and `Visualize.Data.FFT` (§4.8, §4.11) |
| `Macaw.Data.Ops` | what a stored function calls (§6) |

## 1. The behaviors {#operations-behaviors}

Each behavior is a module's declaration of what it reads and what it answers, so **one declaration** feeds the validator (§3.1), the drawer's builder forms and vocabulary, the JSON forms and the sandbox (§6); a member is never described a second time anywhere else. **A member is pure and deterministic:** the same node and table give the same table, with no processes, ETS, NIFs, `Regex`, clock or randomness (the portable set, visualize#918). Anything a member needs that varies comes in its node or its context.

### 1.1 Transforms {#operations-transform}

`@behaviour Macaw.Data.Transform`:

| Callback | Contract |
|---|---|
| `name() :: String.t()` | the op a node names, unique in a registry (§2) |
| `options() :: [{String.t(), Option.t()}]` | every key the op reads, in order, each declared as §1.3 says |
| `needs() :: [:frame \| :projection \| :text]` | the context the op requires beyond §3.2's: `[]` for a table operation; `[:frame]` for a layout (the plot's size and center), `[:projection]` for a geographic projection, `[:text]` for text measurement |
| `outputs(node, columns) :: [{name, type}]` | the columns, in order and with their `Macaw.Data.Table` types, of the table `run/3` answers for a node (checked, §3.1) over input columns (`[{name, type}]`) |
| `run(node, table, context) :: table \| {:error, {key, reason}}` | the step: the table after it, or its fault over the input, at the option `key` (§3.1) |
| `reduces() :: {String.t(), pos_integer()}` *(optional)* | a **reducer**: the option holding the target count, and the rows each unit of it keeps at most (`lttb`: `{"n", 1}`; `m4`: `{"width", 4}`), so a budget can name it (§7) |
| `check(node) :: [{key, reason}]` *(optional)* | the faults **between** the node's options that no one option's type shows (`aggregate`'s `fields` and `fn` of unequal lengths), given the node checked option by option, answered by validation with every other fault (§3.1); `[]` when they agree |
| `prepare(nodes, table, context) :: term()` *(optional)* | computed once per design and shared by every mark that reads it (a force layout's positions), passed to `run/3` in the context under `prepared`; the drawer's, never called here |
| `class/1`, `reads/0`, `bind/3`, `resolve/3`, `chunk/3`, `keyed/1`, `combine/3`, `finish/3` *(optional)* | a **column-native step**'s class, the context it reads, its part per chunk and its merge (§1.4) |
| `update(node, part, change, resolved)` *(optional, a combine's)* | its **inverse update** where exact (§1.5): a chunk's part from its base's part and its delta's changes, `{:ok, part}` or `:recompute` |

`run/3` is given **the node checked** (§3.1): its keys strings, each of the op's options present with its default filled in, an enum value its declared atom, a frame-bound value resolved to a number. `outputs/2` is given the same node. `outputs/2` holds for `run/3`: for every fixture of the op's tests, the columns `run/3` answers are, by name and type, the ones `outputs/2` names.

```test:operations-transform-callbacks
a transform declares its name, options, needs and outputs and runs a checked node over a table; an optional reducer, prepare and the column-native step's callbacks are declared only by the ops that have them; outputs agree with what run answers on every fixture
```

### 1.2 Aggregates {#operations-aggregate}

`@behaviour Macaw.Data.Aggregate`: a statistic, the reduction of one column's readings to one value.

| Callback | Contract |
|---|---|
| `name() :: String.t()` | the name a node's `fn` or a stored function names, unique in a registry |
| `options() :: [{String.t(), Option.t()}]` | the keys the aggregate reads (`quantile`'s `p`), declared as §1.3 says. None may be a key of the step that names it (`op`, `field`, `by`, `as`, `fn`, `thresholds`, `values`): the registry refuses it (§2) |
| `output(type, options) :: type` | the output's `Table` type for an input column of `type` |
| `keeps_unit?() :: boolean()` | whether the input's unit and quantity carry to the output (§5) |
| `reduce(values, options) :: term()` | the value of the readings, **`nil` readings already dropped**: a gap is absence, never zero (01 §1.1) |
| `init(options)`, `step(state, value, options)`, `finish(state, options)` *(optional, together)* | the streaming form chunked windows use, over the same readings in the same order: `finish(Enum.reduce(values, init(options), &step(&2, &1, options)), options)` equals `reduce(values, options)` |
| `reads() :: :number \| :comparable \| :point \| :any` *(optional)* | what every reading is read as (§5): numbers; numbers, or times of any kinds, compared on one scale (§5); a number or a point `[x, y]`; or anything, the default. The readings are checked against it before any is reduced (§3.1), so `reduce/2` and `step/3` take readings of that kind only |
| `merge(state, state, options)` *(optional, with the streaming form)* | the **combining form**: the state of two runs of readings, the first before the second, from each run's state. It is associative, so a step's per-chunk states merge under any grouping (§1.4): `merge(state(a), state(b))` finishes to the value of `state(a ++ b)` |
| `columns() :: [String.t()]`, `summary(values, options) :: tuple() \| nil \| {:error, reason}` *(optional, together)* | a **statistic of several numbers** (`box`, §5): the default names of the float columns a step writes its value into, one a number, and the readings' value as a tuple of one number (or `nil`) a column in their order, `nil` of no readings. A step naming it writes those columns, each packed as float64 directly (§4.9, §4.10), never one column of a term |
| `retract(state, state, options)` *(optional, with the combining form)* | its **inverse, where exact** (§1.5): the state of a run's readings with some removed, from the run's state and the removed readings' state, `{:ok, state}` equal to the state of the readings that remain, or `:inexact`. `count` has it; `sum` has it while every reading is an integer (once a float is among them the sum is a float, where the remaining integers' would be an integer); no other statistic has it |

```test:operations-aggregate-callbacks
an aggregate declares its name, options, output type and whether it keeps the unit, and reduces readings with nils dropped; where it has the streaming form, the stream equals reduce on every fixture, chunked at every split; where it has the combining form, merging the states of two runs equals the state of both
```

### 1.3 Options {#operations-options}

An option is declared `{name, %Option{type: type, default: value, required: boolean, frame: :width | nil, doc: String.t()}}`. A required option has no default; an optional one's `default` is filled in when the node omits it (`nil` is a default). `frame: :width` makes it **frame-bound** (§3.2).

| Type | Holds |
|---|---|
| `:field` | a column name, a string or an atom; read by either spelling |
| `{:list, type}` | a list of `type` |
| `{:list, type, min, max}` | a list of `min` to `max` of `type` |
| `{:pair, type}` | a two-element list of `type` (`fields: [x, y]`) |
| `:name` | the name of a column the step adds, a string or an atom, kept as written |
| `:number` | any number |
| `{:number, low, high}` | a number in `low..high`, both inclusive |
| `:positive` | a number above zero |
| `:integer` | any integer |
| `{:integer, min}` | an integer at least `min` |
| `:power_of_two` | a positive integer power of two |
| `:boolean` | `true` or `false` |
| `{:enum, atoms}` | one of `atoms`, written as the atom or its string |
| `{:one_of, types}` | a value of the first of `types` that holds it |
| `:duration` | `[n, unit]`, `n` a number and `unit` one of `second`, `minute`, `hour`, `day`, `week`, `year` (§4.3) |
| `:aggregate` | the name of an aggregate in the registry (§2) |
| `:aggregates` | the name of an aggregate, or a list of one or more; checked to its module, or the list of theirs, an unknown name `{:unknown, :aggregate, name}` |
| `:interval` | a span of time, checked to its seconds: a number above zero; `"<n><unit>"`, `n` a positive integer and `unit` one of `s`, `m`, `h`, `d` and `w` (`"15m"`, `"1h"`, `"1d"`); or a `:duration` above zero |
| `:term` | any value that is data: no function, PID, reference, port or improper list (spec/00 §5) |

`Option.check(registry, option, value)` answers `{:ok, value}`, the value as `run/3` is given it (an enum's atom, an aggregate's module, an interval's seconds), or `{:error, reason}` (§3.1).

```test:operations-option-types
every option type holds the values it names and refuses the rest with a reason naming the type; an enum is read by spelling into its atom; a frame-bound option takes "plot" or its own type
```

### 1.4 Steps: a part per chunk, and a merge {#operations-steps}

**A table is chunked** ([01 §1.1.1](01-sources.md#sources-table-chunks)), and each of `macaw_data`'s table operations works it **a chunk at a time** (macaw_data#9 §5): a part per chunk, then a merge of the parts into the step's table. No step transposes: it decides from only the columns it reads, then gathers every column, a packed column by slicing or copying its buffers. No step calls `Table.rows/1` or `Operations.table/2` inside a chain; `rows/1` and `row/2` are the row view at the edge. A chunk's part depends on that chunk and on the context as it resolves for it, so a caller may keep it across frames, changes and compaction ([01 §1.1.3](01-sources.md#sources-table-chunk-identity)). `Macaw.Data.Operations.Step` runs a step so; a transform without the callbacks below is run whole by `run/3`, as a host's may be.

A column-native step declares, beside §1.1's callbacks (each optional, together):

| Callback | Contract |
|---|---|
| `class(node) :: :row \| :combine \| :global` | its **class**, which decides its merge |
| `reads() :: [atom()]` | the keys of the context it reads (§3.2): only those reach it |
| `bind(node, table, context) :: map() \| {:error, {key, reason}}` *(optional)* | the declared context resolved over the whole input, once: `window`'s `now`, the newest reading when the caller gives none. It is where a step refuses its input before any chunk is read: a reading of the wrong kind, a context it cannot read, `{:error, {key, reason}}` (§3.1). Without it, the declared context as it is |
| `resolve(node, view, bound) :: term()` | the context **as it resolves for one chunk**, from the bound context and the chunk's place (`:at`, the input's row its view starts at, and `:rows`, the input's count). It reads that chunk's columns alone |
| `chunk(node, view, resolved) :: part` | the chunk's part |
| `keyed(node) :: map()` *(optional)* | the node's options a chunk's part depends on, when not all: the step key holds them in place of the whole node (`m4` and `lttb` leave out their count, which only the merge reads) |

A view is `{chunk, first, count}`, the run of a chunk the input reads (`Table.chunks/1`).

- **Per row** (`:row`): `filter`, `take` and `window` without `latest`. Each chunk is worked by itself, and **the merge is concatenation**. A per-row step's part is a selection of its view's rows: `:all`, the view passed through unchanged, its chunk the input's; `:none`, dropped; `{:run, first, count}`, a run of it, cut without copying; or `{:rows, indexes}`, those rows (a list of indexes counted from the view's first row, or the same packed as one binary of little-endian u32, as `filter` answers them, §4.1.1), every column gathered into a new chunk by copying its slots (`Table.Chunk.gather/5`), whose id is `{input's id, step key}`. The output keeps the input's columns and the column it is known to be sorted by (`Table.sorted/1`).
- **A combine** (`:combine`): `sum`; `m4` and `lttb` (§4.5.1); `bin` with no `fn` or one with the combining form (§1.2: `count`, `sum`, `mean`, `min`, `max`, `extent`, `first`, `last`), and `aggregate` whose every `fn` has it; `window` with `latest`; and `density`, its bandwidths bound over the whole input (§4.12). Each chunk's part is a **partial**, and the step declares `combine(node, a, b)`, the partials of two runs merged, the first's chunks before the second's, and `finish(node, merged, %{input, key})`, its table from the merged partial (`nil` for an input of no chunks). `combine/3` is **associative**: the partials are merged in the input's chunk order, and any grouping of them, any tree, gives the same merged partial, so per-chunk partials may be kept and merged again, and any chunking gives `Table.equal?/2` results. Where a step's order matters (groups in order of first appearance, `latest`'s ties, `bin`'s readings) the merge keeps it: the first run's before the second's. A combine's output is one chunk over every input chunk (`Step.output/3`, `Table.Chunk.combine/3`), its key the step's identity over every part's key, or gathered rows named by the rows they hold (`latest`). An exact sum is what makes a floating-point sum combine: any grouping of the same readings gives the same bits (§5).
- **Global** (`:global`): `sort`, `stack`, `spectrum`, `cumulative` (§4.13), `outliers` (§4.15), and `aggregate` and `bin` with an `fn` that has no combining form (`median`, `quantile`, `box`, `distinct`, `variance`, `deviation`, `slope`, `delta`). Each chunk's part is what the step reads of it (its readings, the group keys); the merge is stated by the step: `finish(node, partials, %{input, key, context})`, given every partial in chunk order, runs over the whole input. **A global output's id is its step key over its inputs:** one chunk over every input chunk (`Step.output/3`, `Table.Chunk.combine/3`), named by the step's identity over the parts' keys and the inputs' ids and versions, so the same input gives the same id run after run, and a step after a global step still caches. Rows a global step keeps are **gathered across the chunks** (`Step.gather/5`) from their buffers, nothing decoded (§1.4.1), a dictionary's codes moved into one dictionary of every chunk's strings.
- **Reshapes:** `fold`, `time_parts`, `unpack`, `explode` and `bucket` are per row, each part `{:reshape, indexes, added}`: the view's rows at `indexes`, repeats allowed, its carried columns gathered at them by copying slots and its added columns packed from their values, or kept as the step wrote them packed, an int64 or float64 number column or a UTC time column (`Table.Chunk.reshape/7`), under the step's `outputs/2`. `stack` gathers across chunks with repeated indexes, one row per series per datum, and adds its columns. With these, **no step transposes**.
- **The step key** of a chunk is the step's identity (`step_digest/2`'s, the kernel's digest of its module and its checked node, or of `keyed/1`'s options when the step names them), the context as it resolved for the chunk, and the run of the chunk the view reads when that is not the whole chunk. Keying on raw context would miss on every frame, so the key changes only when the chunk's part could: a cache keys a part by `{Chunk.id/1, Chunk.version/1, step key}`. `Step.parts/4` lists each chunk's view, resolved context and key, computing no part; `Step.chunk/3` computes one and `Step.merge/6` merges them, given the parts' keys and the context; `Step.run/4` is the three.
- **The identity is computed once for many runs** (macaw_data#422). It is a function of the module and the checked node alone, so a caller running one step over many tables computes it once, `Step.identity/2`, and gives it in each run's context under `:step_identity`, as `:parallel` is given: a series reduction (01 §2.4) digests its reducer's identity once a read, never once a series. It is the step's own key, never part of the context the step reads (`reads/0`), and a step uses it only when it was computed from the very module and node it runs, else computes its identity again, so every step key, output id and table is the same with it or without it.
- **The chunking never changes a result:** the same rows chunked any way give `Table.equal?/2` results.

```test:operations-step-classes
every column-native step declares its class and the context it reads, and only that context reaches it; a per-row step's merge is concatenation, its output's chunks the input's passed through, cut to a run, or gathered under the id {input id, step key}, in order, the input's sorted column kept
```

```test:operations-step-combine
for generated rows over about 40 seeds, sum, aggregate with count, sum, mean, min and max by groups, bin counting and reducing, and window with latest give equal? results under every chunking and every grouping of their partials merged in chunk order, equal to the rows' answer; a float sum is the same bits whatever the grouping
```

```test:operations-step-global
for generated rows over about 40 seeds, sort, fold, stack, spectrum, and aggregate and bin with median, quantile and distinct give equal? results under every chunking, equal to the rows' answer
```

```test:operations-step-global-cache
a global step's output chunk is named by its step key over its inputs, the same run after run and another when an input changes, so the next step's keys hold; a category column whose chunks have different dictionaries is sorted across them with every value read back as given
```

```test:operations-step-no-transpose
a chain through every table operation calls neither Table.rows/1 nor Operations.table/2
```

```test:operations-step-chunking
for generated rows over about 40 seeds, filter, take and window give equal? results over the same rows chunked a row a chunk, 7 rows a chunk, canonically, and as one chunk, equal to the rows' answer
```

```test:operations-step-keys
a chunk's step key is the step's identity, the context as it resolved for the chunk and the run its view reads; window keys a chunk wholly inside it without now, so the key holds across frames, drops one wholly outside, and keys an edge chunk by its slice bounds
```

```test:operations-step-identity-once
for generated steps of every class, nodes and tables, parts/4's keys, merge/6's output and run/4's table, output ids included, are the same bits with the identity computed once and given as without it, and an identity of another node or module is ignored; a series reduction answers what it answered with each series digesting its own, and digests its reducer's identity a constant number of times however many series it reduces
```

```test:operations-step-cost
take n: 100 reads only the chunks it returns, its work growing by a step a chunk and never with the rows; a chain of filter, window and take calls neither Table.rows/1 nor Operations.table/2
```

#### 1.4.1 Inputs read where they lie {#operations-steps-in-place}

**An operation reads its inputs where they lie, never decoding a column to compute** (macaw_data#317, #319). A step that computes over a column folds each chunk's packed run of it ([01 §1.1.6](01-sources.md#sources-table-packed)) by matching its buffers: `Transforms.fold_view/4` for a step, and for a statistic with the streaming form (§1.2) `Aggregates.Packed.over/6`, which answers the state `step/3` folded over the run's readings gives. A statistic that reads only a run's count, sum, extent or ends reads only those: `count` its validity bits, `sum` and `mean` of an int64 run its buffer summed as an integer, so exact as before, `min`, `max` and `extent` the run's extremes, `first`, `last` and `delta` its first and last present values. A step's part or output that is a row's own (a group's state, `bin`'s readings, `cumulative`'s running column) is built, as output is; the input is not copied into a list to build it. The native kernels (§1.7) read the same buffers, and the two paths' answers are equal.

What still decodes, and why: `median`, `quantile`, `box`, `outliers` and `density`'s bandwidth sort every reading, so their part is the readings; `unpack` and `explode` read the terms they split; `time_parts` reads each time's wall clock; `sort`, `stack`, `fold`, `spectrum`, `lttb` and `m4`'s finishes read the values they reorder; a pair field `[x, y]`, a `by` of more than one column or of a column not a dictionary, and `cumulative` with `order` or `by` zip their columns' values row by row.

The allocation gate, over 100,000 rows in 13 chunks on the Elixir path, in words of heap (`Macaw.Data.Test.Work.words/2`), its one-row output included, measured 2026-11-17:

| Operation | Words | Before | Bound |
|---|---|---|---|
| `count`, `first`, `last`, `delta` (int64) | 10,672 to 10,969 | 217,094 to 3,419,180 | 1,200 a chunk |
| `sum`, `mean`, the `sum` step (int64) | 11,196 to 12,247 | 518,034 to 820,139 | 1,200 a chunk |
| `min`, `max`, `extent` (int64) | 11,879 to 12,115 | 218,894 to 620,577 | 1,200 a chunk |
| `variance`, `deviation` (int64) | 1,012,304, 1,013,291 | 4,214,469, 4,214,869 | 11 a row: Welford's floats |
| `slope` (int64) | 2,211,902 | 5,464,829 | 23 a row: its floats |
| `sum`, `mean` (float64) | 2,056,331, 2,356,600 | 2,375,527, 2,677,707 | 21, 24 a row: the exact sum's map |
| `min` (float64, ascending) | 211,884 | 420,827 | 3 a row: a new extreme's float |
| `aggregate` `sum` by a dictionary column | 1,519,813 | 1,933,391 | 17 a row: the group's state |
| `bin` | 6,845,281 | 7,562,686 | 72 a row: its partial and `values` |
| `cumulative` along the rows | 2,530,756 | 4,036,854 | 26 a row: its column and its picks |
| `bucket` of a UTC column | 247,776 | | 3 a row: its carried columns' slots; the starts a packed buffer |
| `aggregate` `box` by a dictionary column | 2,786,843 | 5,905,330 | 30 a row: each group's readings, sorted; its five columns a float a group |
| `aggregate` of a candle's four by a bucket | 2,251,358 | 17,378,069 | 25 a row: each group's states along its run of rows |
| `Step.gather/5`, half the rows (int64) | 4,134 to 5,173 | 658,204 | 600 a chunk |
| `density` | 320,842,805 | 321,278,395 | 3,250 a row: 100 points' kernels |

**A global step's gather repacks its rows from the input's buffers** (`Step.gather/5`, `Table.Chunk.gather_views/5`, macaw_data#326). Each column the output carries is built by one walk over the picks, appending to a binary the walk owns: a run of picks lying end to end in one chunk is a `binary_part/3` slice of its buffers, and a scattered pick's slots and validity bits are copied as bytes, never decoded into terms. A text or binary column copies each pick's bytes and writes its offsets again from 0. A dictionary, `:terms` or zoned column keeps its codes where every chunk has the same dictionary, terms or zones, and otherwise moves each code into one dictionary of every chunk's, in first-appearance order. A union's picked slots are copied into children of their own, and a point column is its coordinates'. A column whose chunks hold it in different forms, or as a list of values, is read value by value and packed. The table is the one reading every value back and packing it gave: the same chunk, by id and version, and the same values.

```test:operations-step-gather-buffers
over generated tables of every packed form, chunks of one form and of several, views cut inside them, a chunk with a delta or a cold base, and picks in runs, scattered, reversed, repeated and none, Step.gather/5's table is the one reading every value back and packing it gave, chunk for chunk, every value === to the one read; a dictionary's codes move into one dictionary of every chunk's strings; gathering half of 100,000 int64 rows allocates at most 600 words a chunk on the Elixir path, whatever the picks
```

```test:operations-step-reads-in-place
count, sum, mean, min, max, extent, first, last and delta over 100,000 int64 rows, with and without gaps, allocate at most 1,200 words a chunk on the Elixir path, their words growing with the chunks and never with the rows; the statistics whose arithmetic makes a float a row, grouping, bin, cumulative and density stay within their pinned words a row; a statistic folded over any packed run, at any offset, is its step folded over the run's readings
```

### 1.5 Caching: owned by the caller {#operations-cache}

**The operations are pure** (macaw_data#9 §6): they hold no cache and no hidden state. The caller owns the cache of steps' per-chunk parts, since the frame or the feed knows when a chunk leaves its window. `Macaw.Data.Operations.Cache` is the example caller, a plain value the caller holds and passes back.

- **The key** of a part is `{logical id, version, step key}`: `Chunk.id/1`, where the chunk sits ([01 §1.1.3](01-sources.md#sources-table-chunk-identity)); `Chunk.version/1`, its content digest, or a step output's derivation digest; and the part's step key (§1.4). **The version decides validity:** any rebuild of the same contents (a re-fetch, a restart, another process) has the same digest and hits, and different contents never do. **The logical id scopes eviction:** `Cache.prune/2` keeps only the parts of chunks the tables given still hold, at their version or their base version.
- **A digest is never computed on lookup.** The version is read from the chunk, computed once when its state was made. A chunk whose digest is pending has no version and never matches a key.
- **`Cache.run(cache, module, node, table, context)`** answers `{:ok, table, cache}`, or the step's fault `{:error, {key, reason}}` with nothing cached (§3.1); `Cache.run!/5` answers `{table, cache}` or raises: for each of `Step.parts/4`'s parts, the part held under its key is **reused**; else a chunk with a delta whose base's part is held is **updated** by inverse, where that is exact; else the part is **computed** (`Step.chunk/3`). Only the merge (`Step.merge/6`) is recomputed. The table equals `Step.run/4`'s, a per-chunk run with cached parts equal to a full run. `Cache.run/5` records how the last run came by its parts (`last`: `reused`, `updated`, `computed`).
- **Compaction keeps every cached part:** it changes neither a chunk's logical id nor its content digest (01 §1.1.4).
- **What is reused frame after frame:** scale-domain extremes, M4 and `lttb` partials within a bucket level (§4.5.1), and any per-chunk part of a settled chunk. **Finishing holds its parts here too** (macaw_data#247, 01 §2.4): a budget reduced by `m4` or `lttb` through `Finish.reduce/5` or `finish/5` and a cache keeps each chunk's series and each series and field's partial under the same `{logical id, version, key}` shape, so `prune/2` given the held table evicts them with the steps' parts. A drawn path segment is not free: it is reusable only if the caller applies the scale as a transform when drawing, which is the caller's concern.

**A delta's change to a cached part** (01 §1.1.4):

- **Inverse update, where exact.** A chunk with a delta keeps the version of its base (`Chunk.base_version/1`, its content digest before the delta), under which a cache held the base's part. `Step.update(module, node, part, base_part)` computes the part as `base ⊕ part(inserted) ⊖ part(removed)`: the step's `update/4` is given the parts of the base rows the delta removes and of its side rows, under the context the chunk's part resolved to, and where each base and side row lies in the chunk as read. Its result **equals the part the chunk as read computes**, so every path gives the same result. A delta is always over its base, so successive changes never update an update, and nothing drifts. Only the delta's rows are worked. It applies only to a part of a whole chunk (a view of a run recomputes). The exact domains:
  - **counts:** `aggregate` with `count`, by groups or none;
  - **`bin` counts:** `bin` without `fn`, each bin's readings kept in the order they read;
  - **integer sums:** `sum`, and `aggregate` with `sum`, while every reading is an integer (`retract/3`, §1.2).

  A group's order of first appearance is kept: a group none of whose rows remain is gone, and the groups are ordered by where their first rows read. A group whose first row was removed has its next first row unknown without reading the chunk, so that chunk recomputes.
- **Recompute otherwise:** a floating-point sum or mean, min and max, M4's extremes, `lttb`'s preselection and every other step recompute that one chunk, once per content digest. Subtraction drifts in floating point, which would break the property that every path gives the same result.

**What a frame costs** (macaw_data#9 item 7). A synthetic frame loop modeled on visualize's (`Macaw.Data.Test.FrameLoop`) holds a live source's 50,000-row window, appends a canonical chunk's worth of readings a frame and trims the oldest, and runs a chart's steps over it: `take n: 100`, `filter`, a `window` then `m4` to 1,000 pixels, a `window` then `lttb` to 1,000 points, and `sum` by series. It runs two ways: recomputed in full, and per chunk through a cache. The default suite states the per-chunk recompute's cost as work, in reductions: its changed chunks cost at most a full run over one chunk's readings, and its whole frame, merges included, at most half the full recompute. A wall-clock run is `@tag :benchmark` (`mix test --only benchmark`) and gates nothing; its results, and the decision on native kernels they inform, are recorded on macaw_data#9. The real loop's number is visualize's to measure. Its pure-Elixir cost is pinned as well (macaw_data#41): at most 1,100,000 reductions a per-chunk frame and 600,000 for its merges alone. **A frame's garbage collection:** the ladder's partials, the bulk of the cache, are packed binaries off the caller's heap (§4.5.3, macaw_data#46), so the frame loop's cache is about 11,000 words of heap (it was about 824,000 words of terms) and a collection no longer copies it. What a frame at the default heap still collects is its own working garbage, the terms a merge builds as it reads; a caller that sizes its frame process's heap (`:erlang.spawn_opt/2`'s `min_heap_size`) pays almost none of that. The benchmark reports both.

**Through the source layer** (macaw_data#132, #133; visualize#998). `Macaw.Data.Test.LiveLoop` is a viewer's loop: a push source's holding of 50,000 readings (`t` a UTC time, `v` and `w` floats) through `Source.Push`, one increment of 1,000 a frame, the holding finished for the newest 50,000 seconds and a budget by `Source.Finish`, and `m4` and `lttb` of `t` and `v` to 1,000 through a cache. Unreduced, a frame reuses 10 of its 14 parts (8 when a new chunk starts), and on the Elixir path its cached frame costs about 666,000 reductions against 1,427,000 in full. Reduced by `m4` the finished rows keep their chunks' identity where the kept slots don't move, and a frame reuses 8 to 10 parts; reduced by `lttb`, whose picks move with the window, none. The budget itself reads the holding's columns where they lie (spec/01 §2.4, macaw_data#146): reduced to 4,000 by `lttb` the finish costs about 2,272,000 reductions on the Elixir path and 755,000 with the kernels, where it cost 8,788,000 and 8,218,000.

```test:operations-cache-live-loop
visualize#998's loop through Source.Push, Source.Finish and a cache: unreduced, every frame reuses at least 8 of its 14 parts and its outputs equal a full recompute's; reduced by m4 under a budget, frames reuse parts and the outputs equal a full recompute's
```

```test:operations-cache-frame-heap
the frame loop's cache, on either path, holds at most 50,000 words on the frame process's heap: the ladder's partials sit beside it as packed binaries
```

```test:operations-cache-frame-budget
the synthetic frame loop's per-chunk frame costs at most 1,100,000 reductions and its merges alone at most 600,000, so a regression in a per-row path fails the default suite
```

```test:operations-cache-frame
a synthetic frame loop at 50k rows with one new chunk's worth of readings a frame: every frame the per-chunk recompute equals the full recompute and computes only the changed chunks' parts; in reductions its changed chunks cost at most a full run over one chunk's readings, and its whole frame at most half the full recompute's
```

```test:operations-cache-reuse
a per-chunk run with cached parts equals a full run, for every combine, per-row and global step; a second run over the same table reuses every part and hashes no content; a rebuilt table of the same contents hits every part, and one with a chunk's contents changed computes that chunk alone; a chunk whose digest is pending is warmed before its key is read
```

```test:operations-cache-inverse
for generated settled tables and changes to them over about 40 seeds, count by groups, bin counts and an integer sum update each changed chunk by inverse from its base's cached part, equal to the part the chunk as read computes, and the run equal to a full run
```

```test:operations-cache-recompute
a float sum, a mean, min, max, m4 and lttb recompute a changed chunk rather than update it, equal to a full run; a group whose first row is removed recomputes its chunk
```

```test:operations-cache-prune
prune keeps the parts of the chunks the tables hold, at their version or base version, and drops a chunk's that left the window or a version no chunk has
```

#### 1.5.1 What a frame costs with the native kernels {#operations-cache-native-frame}

**With the native kernels loaded (§1.7), the frame loop's per-row work runs in them** (macaw_data#38, #54): the ladder partial (§4.5.2), the finishes (§4.5.4), the exact sum by group (§5.1), and the filter's mask and gather (§4.1.1). What is left on the BEAM is the steps' plumbing: their keys and the cache, `window`'s search, building output chunks and the merged partials' few terms. Measured on #26's loop (macaw_data#54, `mix run` and the `:benchmark` test, a shared box under load 5–19, so wall times are ranges):

| Frame | Reductions, Elixir path → kernels | ms at the default heap, Elixir → kernels | ms, frame heap sized (4M words), Elixir → kernels |
|---|---:|---:|---:|
| per chunk | 958,680 → ~181,000 | 36–47 → 7–10 | 13–16 → 6–8 |
| every part reused (merges alone) | 552,014 → ~175,000 | 23–40 → 6.5–10 | 9 → 5–7 |
| recomputed in full | 1,931,845 → ~186,000 | 55–58 → 9–11 | 30–33 → 7.4–11.4 |

So with the kernels a frame is within visualize's ~17 ms budget at the default heap, per chunk and recomputed in full: sizing the frame process's heap (§1.5) is no longer needed to meet it, though it still trims a millisecond or two. Without them, the Elixir path's cost and pins above stand. A kernel call on a normal scheduler counts a fixed few reductions, so the frame's reductions with the kernels are pinned too, as a guard that the kernels keep answering it. They are counted with every kernel call on a normal scheduler (`Native.normal_schedulers/1`, §1.7): a frame's `m4` and `lttb` finishes read more than `finish_buckets/0` buckets and run dirty, and a dirty call is charged by its time, so counted as they serve the frame's reductions rose with the load, from about 180,000 idle to 264,775 on a loaded box (macaw_data#60). Counted on normal schedulers they are the same idle and loaded, within a few reductions (#60, on a box at load 6: per chunk 168,617–168,620, merges alone 167,549–167,553, in full 179,210–179,211, idle and with every scheduler saturated):

```test:operations-cache-native-frame-budget
with the kernels loaded, the synthetic frame loop's per-chunk frame, its merges alone and its full recompute, every kernel call on a normal scheduler, each cost at most 250,000 reductions, so a kernel that stops answering a step of the frame fails the default suite
```

```test:operations-cache-native-frame-load
with the kernels loaded and every kernel call on a normal scheduler, the frame loop's per-chunk frame, its merges alone and its full recompute count the same reductions, the least of three counts each within the counter's 0.2 % residue, idle and with every scheduler saturated, each at most 250,000
```

### 1.6 Execution: inline by default, parallel on request {#operations-parallel}

**A step runs its chunks inline by default** (macaw_data#9 §7): a caller such as a frame task already runs many charts at once, and parallel work inside one step would compete with them.

- **`parallel: true`** in the context (§3.2) asks `Step.run/4` and `Cache.run/5` to work the chunks' parts across the schedulers, one task a part (`Step.chunks/4`). It is a per-call choice: the caller knows its own concurrency. It is no step's declared context, so it never reaches a step's key.
- **Above a size threshold only.** A run goes parallel when asked and its input holds at least two chunks and `Step.parallel_rows/0` rows: two canonical chunks' worth (16,384). Below it, a process per chunk costs more than the chunk's work, so the run is inline. The threshold is fixed, not a setting (`Step.parallel?/2`).
- **The merge has a fixed shape.** Inline or parallel, the parts reach the merge in chunk order, and the merge folds them in that order, one tree whatever ran them. Floating-point merges in another order would differ in the last bits, breaking both identical results and the derivation digest's precondition (01 §1.1.3). So **a parallel run is bit-identical to the inline run**, and the chunk size never changes a result (§1.4).
- **Set wrong, it only slows down:** the results are the same.

```test:operations-parallel-identical
for every column-native table operation over generated rows of several chunks, a parallel run and an inline run give identical tables, the same values bit for bit, including floating-point sums and means, and a cached run asked for parallel equals both
```

```test:operations-parallel-threshold
asked for parallel, a run above parallel_rows/0 with two chunks or more works its parts in other processes, in chunk order; below the threshold, with one chunk, or not asked, every part is worked in the caller's process
```

### 1.7 Native kernels: optional, and identical {#operations-native}

**A step's per-row work may run in a native kernel** (macaw_data#9 §8, #38): Zig, compiled through Zigler, or, while the kernels are ported to it (macaw_data#476), Rust, compiled through Rustler, `Macaw.Data.Native`. A kernel reads a column's packed Arrow buffers in place (01 §1.1): int64 and float64 values, LSB-first validity bitmaps, date32, timestamp[us] and dictionary int32 codes. It neither decodes a column to values nor expands a bitmap. The macaw forms (`macaw.integral`, the int/float union, per-value precision, `:list`) stay on the Elixir path, which every step keeps for them, for a build without the kernels, and for steps that have none.

- **Identical results.** A kernel answers exactly what the step's Elixir path answers, term for term and bit for bit, so a run with kernels equals one without. Its floating point is Zig's strict mode, its default, or Rust's, its only mode: no expression is reordered, contracted into a fused multiply-add or assumed finite, and each follows the Elixir path's order of operations. Where the Elixir path would answer with an integer past 64 bits, or raise, the kernel answers `:fallback` and the Elixir path runs, so the edge cases are the Elixir path's own.
- **Optional, and visible.** The kernels are built when the build has Zigler and a Zig of the version Zigler targets, both pinned in `.tool-versions`. Zigler is an optional dependency: an adopter that wants the kernels lists `:zigler` with `runtime: false`, at the requirement this library's mix.exs names. The Rust kernels, in a build that selects them (the two backends, below), are built when it has Rustler, the crate (`native/macaw_data_kernels`) among its sources, and a `cargo` on the `PATH`, as Rustler runs it, whose `rustc`, asked in the crate's directory as rustup resolves it, is at least the crate's `rust-version` (Cargo.toml: Rustler 0.38's own floor, 1.91). Rustler is an optional dependency like Zigler, a build tool only. Debian's packaged `rustc` is older than that floor, so CI installs a pinned toolchain through rustup, its version named once, `RUST_VERSION` in `.gitlab-ci.yml`; a host with an older `rustc` is told so by the check, not by a failed cargo build. The package carries no crate while it ships the Zig kernels (macaw_data#476), so an adopter's build has no Rust toolchain. Without the toolchain the build prints a warning, not a compiler diagnostic, so a `--warnings-as-errors` build without it still succeeds, and every step runs its Elixir path. **`Macaw.Data.Native.loaded?/0`** is decided once, when the application starts, and held in `:persistent_term`: built kernels are asked their interface version, and a build without them is not asked, so it starts with nothing logged at error level (macaw_data#76).
- **Each build stages its own.** Zigler builds a module in a staging directory, by default one `/tmp/<module>` shared by every checkout, worktree and build path on the host, so two builds at once overwrite each other's `build.zig` and `module.zig`. The kernels, and the suite's panicking kernel, are staged under the build's own path, `<build path>/zigler/`, unless `ZIGLER_STAGING_ROOT` names another root (macaw_data#72). Cargo builds the Rust crate in the build's own path too, `<build path>/cargo/` (`CARGO_TARGET_DIR`), never the crate's `target/`; Rustler then copies the library to the project's `priv/native/` (untracked), which the build's `priv` takes.
- **The loaded library is this build's** (macaw_data#300). The start asks the kernels their interface version, `abi/0`, and their sources' digest, `digest/0`: the CRC-32 of the kernels' sources in name order, computed when they compile: the Zig files, which `kernels.zig` embeds and lists, or the crate's `src/*.rs`, which its `build.rs` reads (`Macaw.Data.Native.Kernels.Build.sources/0` names the files of the build's backend). `Macaw.Data.Native` computes the same CRC of the sources it compiled beside, and a library answering another digest is `{:stale, built, loaded}`, refused like any failed load: the start fails under `:required`, and warns and runs the Elixir path under `:optional`. The version is bumped by hand and only for a change of interface, so it can't see a kernel's body change; the digest needs no bump. A stale library was reachable: Mix loads every module that defines `__mix_recompile__?/0` before it compiles, to ask it, and the kernels' module defined one (to recompile when the toolchain changes). Loading it opened the previous build's library, and the rebuilt library, written to the same path, then bound that one still, so the first `mix test` after a kernel change tested the old code. The toolchain is now asked of `Macaw.Data.Native.Kernels.Build`, a module with no NIF in the same file, so a toolchain change still rebuilds the kernels and Mix never loads them to ask. The digest also refuses what remains: an IEx `recompile` with the old library already open.
- **Two backends while the kernels move to Rust** (macaw_data#476, #477). A build compiles one backend's kernels into `Macaw.Data.Native.Kernels`, chosen at compile time by **`config :macaw_data, native_backend: :zig | :rust`**, default `:zig`. It is this project's own switch, so the suite runs against either: this project's config sets it from `MACAW_DATA_NATIVE_BACKEND` (`zig` or `rust`; any other value fails the config), and CI's `test-rust` job selects Rust: on the pinned toolchain it builds the crate under `native: :required` and runs the whole suite against it, with the Zig `test` job's crash trail ([00 §3](00-overview.md#data-dependencies)). CI's `rust-lint` job holds the crate to `cargo fmt --check`, to `cargo clippy` with every warning an error (Clippy's pedantic group included), with every feature (its probes and the BEAM allocator) and without, and to its own unit tests (`cargo test`); `native-required` fails a Rust build without the toolchain as it fails a Zig one. It is not an adopter's setting: a package carries no crate, so `:rust` in an adopter's build finds no toolchain, and it goes with Zig (macaw_data#482); the two never ship side by side in a release. A backend other than `:zig` or `:rust` fails the build under either `native:` setting, naming it. The callers' interface, `Macaw.Data.Native`, is the same under both, and no caller asks which backend runs. **Each backend runs every kernel** (macaw_data#480): `ladder`, `m4_finish`, `lttb_finish`, `group_sum`, `filter_mask`, `take`, `take_bits` and `extremes`, each with its `_dirty` twin and, built with the probes, its allocation and timing probes. While the port was under way a kernel not yet in Rust was a stand-in in `Kernels` answering `:fallback`, every caller's reading of "the Elixir path answers"; none is left, and no kernel of either backend answers `:fallback` but where the Elixir path would answer otherwise than a kernel can. A kernel in Rust keeps the Zig kernel's name, arity, normal and `_dirty` pair, answers and faults, and the interface version. `Native.runs?/1` (`@doc false`) answers whether this build's kernels are loaded and run a kernel, or every kernel of a list: the suite asks it where a test holds a kernel, or a pipeline of them, to its own answer, faults, allocations, time or cost, so each such test, the whole-pipeline cost guards included, holds either backend's kernels. The setting is read at compile time like `native:`, so a build switched without recompiling is refused at its start by Mix's check of compile-time settings; CI builds each backend in a job of its own, and a checkout builds the other in a build path of its own (`MIX_BUILD_PATH`).
- **`config :macaw_data, native: :optional | :required`**, default `:optional`. It is read at compile time. The deployer knows whether this build is expected to be fast. Set wrong, it fails loudly: `:required` without the toolchain of the build's backend fails the build, naming what is missing (Zigler or a Zig of its version; Rustler, the crate, a `cargo`, or a `rustc` below the floor), and `:required` with kernels that don't load fails the application's start. `:optional` degrades to the Elixir path, visible through `loaded?/0`. **It, `native_backend:` (above) and `native_probes:` (below) are build settings, the one recorded exception to the family's rule against reading application environment** (dco-tek/macaw/macaw#280 rule 3, macaw_data#288): each decides what is compiled, and a build has one set of kernels, so none is a value a call could be passed, and two instances in one node share the build either way. Each is read once, by `Macaw.Data.Native.Kernels.Build`, which every other module asks; `ci/rules_allowlist.exs` holds the three reads to `lib/macaw/data/native/kernels.ex`.
- **The 1 ms rule.** A kernel reads a row in nanoseconds, and builds its answer's terms at tens of nanoseconds each, so a call's time follows its rows and the size of its answer. A call over at most `Native.sync_rows/0` rows (8,192, one canonical chunk) runs on a normal scheduler, within the BEAM's 1 ms even when every row answers a term of its own. A larger one, a one-chunk table built from rows, runs the same kernel on a dirty CPU scheduler (`Native.scheduler/1`). Each kernel's test states its call's time, **judged by the CPU time of the scheduler thread that ran it** (macaw_data#297). Each timed kernel has a probe twin, `<kernel>_timed`, built only under `native_probes: true` like the allocation probes below, that reads the thread's own CPU clock (`CLOCK_THREAD_CPUTIME_ID`) before and after the kernel (the Rust kernels read it through `nix`'s safe `clock_gettime`, a dependency of their `probes` feature alone) and answers `{answer, ns}`. The test holds the least of 21 calls, after 5 to warm, under 1,000,000 ns, and the twin's answer equal to the kernel's (`Macaw.Data.Test.KernelTime`). A wall clock read around the call counts whatever else the host ran meanwhile: with six suites at once on 16 cores (`ci/stress.exs`), the least of 21 wall timings of a `group_sum` that takes 288 µs idle reached 1,063 µs. The thread's clock stops while the OS runs another thread. What it still feels, other threads sharing the core and its caches, only adds, and stays inside the bound: 290 µs idle and 420 µs with every scheduler of the VM busy.
- **Reductions count no kernel's work on a normal scheduler.** A statement of work in reductions, such as the frame's (§1.5), is measured on the Elixir path: `Native.elixir/1` runs a function with every step in it on its Elixir path, and `Native.active?/0`, which each step with a kernel asks, is false inside it. The Elixir path is also the reference each kernel is held equal to.
- **A scope is a process** (macaw_data#101). `Native.elixir/1` and `normal_schedulers/1` put their flag in the caller's dictionary and cleared it after the function, so a raise the caller caught left the flag set for the rest of the process's life. Each now runs its function through `Native.scope!/2`, the twin of `scope/2`: in a process spawned for it alone, holding the scope's flag, the caller's other flag, its `$callers` and its minimum heap sizes. `scope/2` answers `{:ok, result}` or `{:error, {:down, reason}}`, and `scope!/2` passes a raise, throw or exit on to the caller as it ended the function's process. The caller's dictionary is never touched, and the scopes nest. A function's reductions are then its own process's, so a count is taken inside that process: `Macaw.Data.Test.Work.reductions(fun, native: :elixir | :normal_schedulers)` sets the scope in its counted process (`Native.enter/1`), which ends with the run. **`Native.enter/1` is the public entry for a host's own counted process** (macaw_data#224), such as visualize's `Visualize.Work.reductions/2`: it puts the flags of its scope, and whichever of the two the process already holds, in the calling process for the rest of its life, so it is only for a process that ends with the scope; `scope/2` is the scope for any other caller, since nothing clears the flag. A scope outside `:elixir | :normal_schedulers` is a `FunctionClauseError`, as at `scope/2`.
- **A dirty call is charged by its time** (macaw_data#60). A kernel called on a normal scheduler costs its caller a fixed few reductions (7 for `ladder` or `take`, whatever they read). The same kernel on a dirty CPU scheduler is charged about four reductions a microsecond it ran, so its count moves with the load: `m4_finish` over one partial counted 1,577 to 7,355. So a count with the kernels in it, such as the frame's pinned budget (§1.5.1), is taken inside **`Native.normal_schedulers/1`**: every kernel call in its function runs on a normal scheduler. `scheduler/1` and `finish_scheduler/1` answer `:normal`, and `entry_limit/0` lifts the limit past which a normal `group_sum` call hands itself to a dirty one. The same kernel runs; only the scheduler changes. A call past the 1 ms rule then holds a normal scheduler longer than the rule allows, so the scope is for measuring, never for serving. The suite's counter, `Macaw.Data.Test.Work`, traces the counted run's scheduling and refuses a count with a dirty call in it, as it refuses one with a collection. Its trace goes to a process held suspended through the run, since a tracer woken by each trace message was now and then charged to the counted process, 4 reductions at a time (macaw_data#66). A count is then exact, the per-chunk frame's one count every time in a VM, idle, but for one BIF: `:maps.from_list/1` building a map of more than 32 keys, as `MapSet.new/1`, `Map.new/1` and `Map.filter/2` do, is charged a few reductions more or less from call to call, the same work (20 to 22 for 33 keys, 616 to 748 for 1,000 over 5,000 counts): it sorts the keys' hashes with a quicksort whose pivot is random past 128 items, and charges the sort's steps (macaw_data#86). That is inherent to the runtime, and moves the frame's counts by 4 at most.
- **A derived function's column reads use them too** (macaw_data#107, [02 §2.2](02-derived.md#derived-input-windows)). `Macaw.Data.Derived.Columns`' `sum`, `count` and `mean` read the exact-sum kernel, `group_sum`, ungrouped. Its `min` and `max` read `extremes`, which answers a view's first least and first greatest present slot of an int64, float64 or int32 buffer by index. The interface version is 9 (8 before the gathers took packed indexes, macaw_data#484).
- **A panic is never silent.** The Zig kernels are built ReleaseSafe in every environment, so a bounds or overflow fault panics rather than reading past a buffer. The Rust kernels are safe Rust, the crate forbidding `unsafe` code of its own (Rustler's generated glue is the only unsafe code linked), built in release mode in every environment with `overflow-checks` on, so a slice read is bounds-checked and an overflow panics there too. Each kernel checks its buffers' sizes and answers a fault for a malformed input (next). A panic is then a bug. A Zig panic takes the node down with its message and stack trace on standard error. A Rust panic unwinds to the NIF's edge (`panic = "unwind"`), where Rustler catches it and raises `:nif_panicked` in the calling process, an `ErlangError` that reaches the step's caller through `Native.kernel/3` like any raise, its message on standard error; it never answers a value, and the node and its kernels go on answering. The suite holds each: a Zig kernel's panic in a BEAM of its own, and the Rust crate's `panic_probe/1`, built with its probes, in the suite's own.
- **A fault is a term, never a Zig error, nor a raise in Rust** (macaw_data#101). Zigler turns a NIF's error return into an `ErlangError` through its error-return trace, whose debug-info globals it initializes on first use without a lock, so two first errors at once in one VM could corrupt them. No kernel returns one: a buffer, piece or form a kernel can't read is `{:fault, reason}` (`:short_buffer`, `:not_a_binary`, `:not_a_piece`, `:unknown_form`), and memory it can't get is `{:fault, :out_of_memory}`. A compile-time check in `kernels.zig` refuses a surface function whose return type is an error union. The Rust kernels keep the same answers: a kernel reads its binaries as terms and answers `{:fault, reason}` itself (`buffers.rs`' `answer`), so a binary it can't read is `:not_a_binary`, never Rustler's `ArgumentError`. Every call is made through `Native.kernel/3`, which reads the answer: out of memory is `:fallback`, so the Elixir path answers; any other fault is a defect in this library's own packing, since the Elixir side packs every buffer a kernel reads, and raises naming the kernel and its arguments' shapes. Zigler's race itself is upstream's to fix.
- **No allocation outlives its call** (macaw_data#101). Every kernel allocation is made through `buffers.zig`'s `alloc`, `realloc` and `free`, and freed by a `defer`, or an `errdefer` where a constructor allocates twice before its caller's `defer` is registered (`group_sum`'s `Table.init`). A probe counts one call's allocations and fails the Nth: it is thread-local and set only inside a probe NIF's own call. The probe NIFs, `<kernel>_probe(fail_at, ...)`, answer `{answer, allocations, live}`, and are built only under `config :macaw_data, native_probes: true`, this project's test configuration, so an adopter's build exports none. The suite fails every allocation of each kernel that allocates in turn. The Rust kernels keep the same probes and the same answers. A kernel's growing lists are `buffers.rs`' `Grow`, a `Vec` grown by doubling through `try_reserve_exact`, its memory the BEAM's own allocators' as the Zig kernels' `enif_alloc` is (Rustler's `EnifAllocator`, the crate's `beam` feature, on in every build Mix makes and off for `cargo test`, which runs outside a BEAM): with the system allocator, which maps and unmaps a large block on every call, the page faults made the ladder's largest call four times the Zig kernel's, 1.25 ms on CI against the 1 ms rule (macaw_data#479), so memory it can't get is `{:fault, :out_of_memory}`, never an abort; each list's first block and each growth are counted by the call's `Allocs`, which the kernel is handed as an argument (no thread-local state), and its block is freed when it drops, on every return. Its answer is one fresh binary (`OwnedBinary`), which a binary the runtime can't give answers as out of memory too. `<kernel>_probe` hands the kernel an `Allocs` that fails its `fail_at`th allocation, built with the crate's `probes` feature.

```test:operations-native-loaded
loaded? is a boolean held in persistent_term, decided when the application starts, true exactly when the kernels were built; a build under native: :required has them loaded, and a start whose kernels fail to load is refused under :required and runs the Elixir path under :optional
```

```test:operations-native-stale
the loaded kernels answer the digest of the sources this build compiled beside; a library answering another digest is {:stale, built, loaded}, refused under :required and warned of under :optional, and an older interface version is refused as before; the kernels' module defines no __mix_recompile__?/0, which a NIF-less module defines instead
```

```test:operations-native-quiet-start
the application starts with no error-level message logged, the kernels built or not; a build without them is not probed
```

```test:operations-native-config
the toolchain and the native: setting decide the build: built with a toolchain, the Elixir path and a warning without one under :optional, a failed build without one under :required, and any other setting refused; the Rust toolchain is Rustler, the crate among the build's sources and a cargo whose rustc is at least the crate's rust-version, an older rustc or a build without the crate answering why it is absent
```

```test:operations-native-staged
a build stages the kernels under its own build path unless ZIGLER_STAGING_ROOT names a root, and a build with the toolchain staged them there; cargo builds the Rust crate under the build's own path, cargo/, and a Rust build with the toolchain built it there
```

```test:operations-native-scheduler
a kernel call over at most sync_rows/0 rows, 8,192, runs on a normal scheduler, and a larger one on a dirty CPU scheduler
```

```test:operations-native-elixir
active? is loaded? outside Native.elixir/1 and false inside it, and back after it; a step with a kernel run inside it takes its Elixir path, whose work reductions count
```

```test:operations-native-normal-schedulers
inside Native.normal_schedulers/1 every kernel call is on a normal scheduler whatever its size, and outside it the schedulers are sync_rows/0's and finish_buckets/0's again; a count with a dirty kernel call in it is refused, naming the cause, and the same call counted inside the scope counts the same every time
```

```test:operations-native-faults
every kernel, on either scheduler, answers a buffer, piece or form it can't read as {:fault, reason}, never an ErlangError; Native.kernel/3 answers :out_of_memory as :fallback and raises any other fault naming the kernel and its arguments' shapes
```

```test:operations-native-allocations
each kernel that allocates, run with each of its allocations failed in turn, answers {:fault, :out_of_memory} with no block live when it returns, and with none failed answers its own answer with none live
```

```test:operations-native-scopes
a raise, throw or exit in Native.elixir/1 or normal_schedulers/1 reaches the caller and leaves active?/0, scheduler/1, finish_scheduler/1 and entry_limit/0 as they were; scope/2 answers the exit as a value; the scopes nest, and a raise in the inner leaves the outer's flag
```

```test:operations-native-enter
Native.enter/1 in a spawned process sets its scope's flag there for the rest of that process and never in the caller; entered after another enter/1 or inside a scope it keeps the flag the process already holds; a scope outside the type is a FunctionClauseError and sets nothing
```

```test:operations-native-panic
a Zig kernel that panics, run in a BEAM of its own, takes that node down with the panic's message on standard error, never silently
```

```test:operations-native-rust-panic
a Rust kernel that panics raises ErlangError :nif_panicked in its caller, directly and through Native.kernel/3, never answering a value; the same kernel below its bound answers, and the kernels answer correctly on either scheduler after the panic
```

```test:operations-native-backend
a build compiles one backend's kernels, :zig or :rust, and either runs every kernel: each kernel and its dirty twin answers its own term, never :fallback, for arguments it can't read; runs?/1 is loaded? for one kernel or every kernel of a list; the digest covers the backend's own sources in name order; a backend other than :zig or :rust fails the build under either native: setting
```

## 2. Packages and the registry {#operations-registry}

**A package is a module with `__members__/0`**, the list of its modules that implement a behavior of this file or of any other Macaw behavior (macaw_compose spec/12 §1). Which behavior a member implements is read from its own `@behaviour` declarations, so a package author maintains one list. `Macaw.Data.Operations` is `macaw_data`'s own package: the nineteen table operations of §4 and the sixteen statistics of §5.

`Macaw.Data.Operations.registry(packages)` builds the registry, a `%Macaw.Data.Operations.Registry{}`, from an **explicit list** of package modules:

- **Default closed.** `macaw_data`'s own package is always in, since it is the library's own pure code, as `Enum` is the allowlist's (02 §6.2). Anything else is what the list names and nothing more: a module that is merely loaded is not reachable, and no application environment is read.
- **Duplicates fail at build.** `registry(packages)` answers `{:ok, registry}` or every fault (00 §5): two members of one behavior with one name are `{[kind, name], {:named_twice, module, other}}`; an aggregate declaring a step's key as its own option (§1.2) `{[:aggregate, name], {:step_key, key}}`; a module `__members__/0` lists that implements none of the behaviors `{[package, member], :no_behavior}`; and a module that is not a package `{[module], :not_a_package}`. A package listed twice is listed once. `registry!/1` raises `Macaw.Data.Error` in `format_error/1`'s words, and `registry/0`, `macaw_data`'s own package alone, cannot fail.
- **Names are strings, matched by spelling,** and the registry maps each to its module: `transform(registry, name)` and `aggregate(registry, name)` answer `{:ok, module}` or `:error`; `transforms/1` and `aggregates/1` every name, sorted; `packages/1` the packages, `Macaw.Data.Operations` first; `digest/1` the kernel's term digest of every member's name and module (`Macaw.Base.Encoding.digest/1`, never `term_to_binary`, which need not agree across OTP releases), which a compile cache keys by (§6.2); it does not depend on the order members were registered in.
- **A checked step has a canonical identity,** `step_digest(registry, node)`: the kernel's term digest of the transform module its name resolves to and the node `validate/3` checked, options by their strings with defaults filled in, `{:ok, digest}`. Two nodes that mean the same step have one identity whatever the order their options were written in; the same name resolved to another module has another. A node naming no transform is `{:error, {["op"], {:unknown, :transform, op}}}`, one with no op `{:error, {["op"], :required}}`, and one holding a term that is not data (a function, a PID, a reference, a port, an improper list; a node `validate/3` checked holds none) `{:error, {path, :not_data}}`, its path in the node, where the kernel's digest raised before macaw_data#216; `step_digest!/2` raises. It is what a cache of a step's results keys by (macaw_data#9's step keys build on it).
- macaw_compose's registry (step 8) builds on this one for its other behaviors and does not replace it. It knows the packages a host lists but has not enabled, so it is what names the providing package in an unknown name's fault (`transform "sankey" is not available: enable visualize_layouts`); here an unknown name is a fault without one (§3.1).

```test:operations-registry-build
the registry holds macaw_data's own package and exactly the packages listed; a duplicate name, an aggregate declaring a step's key, a member implementing no behavior and a module that is not a package are each a fault naming what collides, every one at once, and registry! raises them; names resolve by spelling to their module and the digest changes with the members
```

```test:operations-step-digest
the registry's digest is the kernel's term digest of its names and modules; a checked step's identity is the same for the same step written with its options in any order, differs with an option's value and with the module its name resolves to, and a node naming no transform, or none, is a fault
```

## 3. Running {#operations-run}

| Function | Contract |
|---|---|
| `Operations.validate(registry, nodes, context)` | `{:ok, checked}`, every node checked (§3.1), or `{:error, faults}` |
| `Operations.apply(registry, nodes, table, context)` | the context `%{}` by default; the nodes run in order over the table, each step's output the next one's input: `{:ok, table}` or `{:error, faults}`, the validation's, the source's, or the first step's that refuses its input (§3.1) |
| `Operations.apply!/4` | as `apply/4`, raising `Macaw.Data.Error` naming every fault |
| `Operations.aggregate(registry, name, values, options)` | the aggregate's value of `values`, `nil`s dropped: `{:ok, value}` or `{:error, faults}` |
| `Operations.outputs(registry, nodes, columns, context)` | the columns after every node, by `outputs/2`, the context `%{}` by default: `{:ok, columns}` or `{:error, faults}` |
| `Operations.format_error/1` | one fault as a sentence: `step 2, order: is one of ascending or descending`. Like every fault, it carries no value from the data |
| `Operations.columns/1`, `table/2` | for members: a table's `[{name, type}]`, and the table of rows with given columns, each read by either spelling |

`table` is a `Macaw.Data.Table` or any source `Table.from/2` reads (a list of rows, a map of columns); a node is a map with string or atom keys.

```test:operations-run-apply
apply runs the checked nodes in order, each step's table the next one's input, and refuses before any runs; apply! raises the worded faults; aggregate reduces with nils dropped after checking its options; outputs names the columns; format_error words a fault
```

### 3.1 Validation {#operations-validate}

Every node is checked before any runs, and **every** fault is answered at once, each `{[index, key], reason}`: `index` the node's place in the list, `key` the option's string (`"op"` for the op itself). `aggregate/4`'s faults are at `[key]`, and at `[]` for an unknown name.

| Reason | Meaning |
|---|---|
| `{:unknown, :transform, name}` | the op names no transform in the registry |
| `{:unknown, :aggregate, name}` | an `:aggregate` option names no aggregate in the registry |
| `:required` | a required option, or `op` itself, is missing |
| `{:invalid_for, op}` | the node has a key the op does not read |
| `{:type, type}` | a value the option's type does not hold |
| `{:needs, need}` | the op needs context the caller did not give (`:frame`, `:projection`, `:text`), at `"op"`; or a frame-bound option is `"plot"` and the context has no frame, at that option |
| `:not_a_node` | a node that is not a map, at `[index]` |
| `{:length, n}` | a list option that pairs with another holds other than `n` (`aggregate`'s `fields` beside a list of `fn`, `as` beside its aggregates, `unpack`'s `as` and `types` beside `keys`) |
| `{:conflicts, key}` | an option given with `key`, which it replaces (`aggregate`'s `fields` with `field`) |
| `{:duplicate, name}` | two columns a step adds are both named `name` (`aggregate`'s `as`, `cumulative`'s `before` and `as`) |

A transform whose node names an aggregate (`fn: "quantile"`), or several (`fn: ["first", "max"]`), is checked with each aggregate's options too: `p` is the node's key, held to `quantile`'s declaration, and a key none declares is `{:invalid_for, op}`. **Faults between options** come from the transform's `check/1` (§1.1), once every option it declares holds its type: they are answered with the node's other faults, before any step runs.

```test:operations-validate-agreed
a transform's check/1 faults between its options are answered by validate at the node's index with every other fault, and only once each option holds its type: aggregate's field and fields together or neither, fields and as of another length than fn, an as of the wrong shape for box and a column named twice; bin's as for box; unpack's as and types beside keys; cumulative's before naming as; bucket's every under a microsecond or past 10^12 seconds; format_error words each
```

**At run time, a step refuses what it cannot read with a fault, never a raise** (macaw_data#114, 00 §5). Validation never sees the table, so a reading that is wrong only for this input (a `window` over a column that holds no time, a `stack` over a value that is not a number) is found by the step's `bind/3` over the whole input, before any chunk is read, and `apply/4` answers it at the step's index and stops: the steps after it do not run. A typed column is read by its type alone (a `:number` column holds numbers, a `:time` column times), at no cost to a run; a column of any other type is read value by value, `nil` passing as a gap. A step never catches, and neither does `apply/4`.

| Fault | Meaning |
|---|---|
| `{[i, key], {:reads, kind}}` | the column the option `key` names holds a reading that is not `kind`: `:number`; `:time`, a time or a number read as seconds; `:positive`, a number above zero (a log scale's x); `:comparable`, numbers, or times of any kinds, but not both; `:point`, a number or a point `[x, y]` (§5's `reads/0`); `:instant`, a time of any kind and never a number (§4.14); `:map`, a map that is no struct (§4.16); `:list`, a list (§4.17) |
| `{[i, "value"], {:reading, type}}` | `filter`'s value is no value of the field's type (§4.1) |
| `{[i, "latest"], {:needs, :schema \| :identity}}` | `window`'s `latest` without a schema in the context, or over one that declares no identity (§4.3) |
| `{[i, "op"], {:context, :now, :time}}` | the context's `now` is not a time or a number |
| `{[i, "op"], {:unknown, :scale, scale}}` | the context's `scale` is not one of `linear`, `time` and `log` (§4.5.1) |
| `{[i, "op"], :not_a_table}` | the transform answered something that is not a table |
| `{["source"], :not_a_table}`, `{["source" \| path], reason}` | the source is of no shape `Table.from/2` reads, or `Table.from/2`'s fault in it (01 §1.1) |

`Step.run/4` and `Step.parts/4` answer a step's fault as `{:error, {key, reason}}`, its index the caller's to add, and a node holding a term that is not data, which has no step key, as `{:error, {key, :not_data}}`, the node's key holding it; `run!/4` and `parts!/4` raise it. `Step.merged/1` is the answer of a step's merge as `run/4` and `Cache.run/5` give it, total over every term: a table, the step's keyed fault as it is, and anything else, which no step of the package answers, `{"op", :not_a_table}`, never a raise (macaw_data#351). `apply!/4` raises every fault in `format_error/1`'s words: `step 2, field: reads a value that is not a number`. `Operations.aggregate/4` holds its values to the aggregate's `reads/0` the same way: `{["values"], {:reads, kind}}`.

```test:operations-run-faults
a step's fault over its input stops apply at the step's index, answered by apply, Step.run, Step.parts and Cache.run alike, and worded by apply!; a typed column is read by its type, any other value by value; a source that is no table and a transform answering none are faults; over generated nodes, sources and contexts apply answers a table or faults and never raises, and so does every aggregate, grouped or not, over a time column of mixed kinds across chunks, min, max and extent answering what aggregate/4 answers
```

```test:operations-validate-faults
every fault of every node is answered at once at its index and key: an unknown op or aggregate, a missing required key or op, a key the op does not read, a value of the wrong type, an unmet need, and a node that is not a map; format_error words each
```

### 3.2 The context {#operations-context}

The context is plain data, a map:

| Key | Holds | Read by |
|---|---|---|
| `now` | the instant a relative window is measured back from: a `DateTime`, a `NaiveDateTime`, a `Date`, an ISO 8601 string or a number of seconds; absent, a step measures from its own column's newest reading | `window` (§4.3) |
| `schema` | the `Macaw.Data.Schema` of the table the pipeline reads, whose **declared** identity `window`'s `latest` groups by | `window` |
| `sources` | named tables, for a step that reads a second one (a graph's nodes) | the drawer's |
| `frame` | `%{width: w, height: h, center: [x, y]}`, the plot area | frame-bound options; the drawer's layouts |
| `scale` | the `x` scale's kind, `:linear`, `:time` or `:log`: the space the bucket ladder is laid in | `m4`, `lttb` (§4.5.1) |
| `level` | the ladder's level the previous run used, for its hysteresis | `m4`, `lttb` (§4.5.1) |
| `parallel` | `true` to work a step's chunks across the schedulers, above a size threshold; inline when absent | `Step.run/4`, `Cache.run/5` (§1.6), never a step |
| `projection`, `text`, `prepared` | what `needs/0` names, and `prepare/3`'s result | the drawer's |

- **A need is met by its key.** A transform declaring `needs: [:frame]` runs only with `frame` in the context; otherwise its node is `{:needs, :frame}` at validation. A derived source has no frame, projection or text, so a member that needs one is never callable from a stored function (§6).
- **A frame-bound option** (`lttb`'s `n`, `m4`'s `width`) may be written `"plot"` (or `:plot`): the plot's width in whole pixels, `ceil` of the frame's `width`, resolved **before** `run/3` is called, so the step itself is a pure data operation. Without a frame it is `{:needs, :frame}` at that option, never a crash. So `lttb(fields: ["t", "bpm"], n: "plot")` says "one point per pixel" and follows the plot when it is resized.

```test:operations-context-needs
a transform needing a frame runs with one and is refused without one; plot resolves to the ceiling of the frame's width before the step runs and is refused without a frame; now and schema reach the step
```

## 4. Table operations {#operations-table}

Each is a module of `macaw_data`'s package implementing §1.1, ported from visualize's `Chart.Transform.Data` (spec/14 §5.4.1) with its behavior and faults; every visualize test of the step is ported with it. **A column is found by either spelling of its name** (as `Macaw.Data.Table.get/2` reads a row), and a column the rows lack reads `nil`, which the step treats as its section says. A step works its input a chunk at a time, its class named in its section (§1.4). **A step that derives a row from a datum keeps the datum's columns** and adds its own. Each step's **outputs** are named in its section. **Rows pass through a table:** `Table.from/2` reads them at the edge, so a row lacking a column another row has reads `nil` there, and a `Date`, a `NaiveDateTime` or an ISO 8601 string in a time column is a `DateTime` from then on, as everywhere a delivery carries one, and a category's atom is the string that spells it (01 §1.1). `Macaw.Data.Operations.Transforms.all/0` lists the operations, and the package also registers them.

| Op | Options (`*` required) | Section |
|---|---|---|
| `filter` | `field*`, `test`, `value` | §4.1 |
| `take` | `n*`, `side` | §4.2 |
| `window` | `field*`, `from`, `to`, `latest` | §4.3 |
| `lttb` | `fields*`, `n*` | §4.4 |
| `m4` | `fields*`, `width*` | §4.5 |
| `sort` | `field*`, `order` | §4.6 |
| `fold` | `fields*`, `as` | §4.7 |
| `stack` | `fields*`, `order`, `offset` | §4.8 |
| `bin` | `field*`, `thresholds`, `as`, `fn` | §4.9 |
| `aggregate` | `field` or `fields`, `fn*` (one or a list), `by`, `as` | §4.10 |
| `sum` | `field*`, `by`, `as` | §4.10 |
| `spectrum` | `field*`, `time`, `every`, `samples`, `window`, `detrend`, `as` | §4.11 |
| `density` | `field*`, `by`, `extent`, `n`, `kernel`, `bandwidth`, `as` | §4.12 |
| `cumulative` | `field*`, `fn`, `order`, `by`, `as`, `before` | §4.13 |
| `time_parts` | `field*`, `parts*`, `time_zone`, `week_start` | §4.14 |
| `outliers` | `field*`, `by`, `whisker` | §4.15 |
| `unpack` | `field*`, `keys*`, `as`, `types` | §4.16 |
| `explode` | `field*`, `as`, `type` | §4.17 |
| `bucket` | `field*`, `every*`, `as` | §4.18 |

```test:operations-table-package
the table operations are macaw_data's transforms, in the table's order, each needing nothing and registered under its name; each one's outputs name the columns its run answers
```

### 4.1 filter {#operations-filter}

`field` (`:field`, required); `test` (`{:enum, [:eq, :ne, :lt, :lte, :gt, :gte, :present, :absent]}`, `:present`); `value` (`:term`, `nil`). The rows, in order, whose reading of `field` passes the test against `value`:
- `present` keeps a reading that is not `nil`, and `absent` one that is;
- `eq` keeps a reading equal to `value` and `ne` one that is not. **Equal means equal on the column's type's scale, the scale the orderings compare on**, so `lte` and `gte` both hold exactly when `eq` does (macaw_data#102). A `:time` is equal by its instant (`Order.instant/1`, below): a `DateTime` in any zone or at any precision, a `NaiveDateTime`, a `Date` and an ISO 8601 string naming one instant are one value. A `:number` is equal by its value: `1` equals `1.0`, and `0.0` equals `-0.0`. A category is one value whichever spelling a row or the node gives it, so `:ok` equals `"ok"` (an atom and a string are equal when the atom's string is the string; `Macaw.Data.Operations.same?/2`). `ne` is `eq`'s negation, so a `nil` reading passes `ne` and never `eq`. On a time column, `value` is read at the edge as the orderings read it, and a value with no instant is refused as theirs is (below), `nil` included: `absent` is that test. On any other column a value of another kind is answered, not refused: no reading equals it.
- **Comparison is not identity.** These tests ask where a reading stands on its type's order, so two spellings of one point are one point. Whether a value *changed* is another question, asked of a table's identity ([01 §1.1.2](01-sources.md#sources-table-identity)): a table reads back `1.0` where it held `1`, and a time in its own zone, so a reader would see a different value. That is why `1` → `1.0`, or one instant re-delivered in another zone, is a change to a derived source's answer and to a pushed delivery ([02 §8.2](02-derived.md#derived-engine-pulse)) and yet `eq` the old value here;
- `lt`, `lte`, `gt` and `gte` keep a reading that stands so to `value` **by the column's type, as `sort` orders (§4.6)**, never by term order (which compares a `%DateTime{}` as a map, by its day before its year). Both are keyed by `Macaw.Data.Source.Order.key/2`, the one comparator of `sort`, of a request's order (01 §2.3) and of these, so the three cannot drift apart (macaw_data#96). A `:time` compares by its instant, one scale for every kind of time (`Order.instant/1`: a `DateTime`'s UTC instant, a `NaiveDateTime`'s wall clock, a `Date` at midnight). A `:number` compares by its value, an integer and a float alike, a `:text` by its string, and a `:category` by its spelling, its atom and its string alike (a table carries no declared order). A type with no order of its own (`:point`, `:term`) compares by term order, as `sort` orders it. `value` is read as the column reads a value at the edge (`Macaw.Data.Table.at_edge/2`), so against a time column a `DateTime`, a `NaiveDateTime`, a `Date` and an ISO 8601 string are each an instant. **A `nil` reading, and a reading that is no value of its column's type, never passes an ordering** (`sort` puts them last).
- **An ordering, or `eq` and `ne` on a time column, against a value that is no value of the column's type is a fault**, not a guess. That covers a number against a time column, a string against a number column, an unparsable string against a time column, and `nil` against any column. Guessing would answer silently wrong rows: a number read as microseconds, or term order across kinds, which puts every number below every string. Validation never sees the table (§3.1), so the step answers it once over the input, before any row is read: `{[i, "value"], {:reading, type}}`, the field's type, as §3.1's run-time faults are answered (macaw_data#114). A column the rows lack has no type: its every reading is `nil`, so no row passes and nothing is refused.

The test is `test`, not `op`, because `op` names the step. A column the rows lack reads `nil`, so `filter(field: "height", test: :eq, value: 0)` after a hierarchy keeps its leaves. **Outputs:** the input's columns. **Class:** per row (§1.4), each chunk decided from `field`'s column alone: a chunk every row of which passes is passed through, one none of which passes is dropped, one whose passing rows are one run is cut to that run without copying, and any other gathers the rows that pass. **A packed number column with no value missing** is tested by an ordering against a number by scanning its values buffer as it lies, nothing decoded (macaw_data#41). So is **a packed time column** (`:utc`, `:zoned`, `:naive`, `:date`), gaps or none, under an ordering, `eq` or `ne`, against the value's instant: its buffer holds each reading's `Order.instant/1` (a date's as its day, at midnight), so no `DateTime` is built (macaw_data#96). Any other column or test reads the values one by one, in one pass.

```test:operations-filter-scan
for generated number columns with and without gaps, integer and float, every test and value keeps exactly the rows reading value by value keeps; rows that pass as one run are cut from the chunk, rows apart gathered; an ordering over an all-valid float column costs at most 3 reductions a row, and over a packed time column with gaps at most 4
```

```test:operations-filter-tests
each test keeps exactly its rows in order: present and absent by nil, eq and ne by value with an atom equal to its string, the orderings by the column's type with nil never passing; a missing column reads nil
```

```test:operations-filter-equal
eq and ne compare a time by its instant, whatever its zone, precision or kind (UTC, zoned, naive and date columns, a DateTime, a NaiveDateTime, a Date and an ISO string), a nil reading passing ne alone; lte and gte both hold exactly when eq does, agreeing with DateTime.compare/2 over UTC, zoned, naive and date columns with gaps, across chunkings, with and without the kernels (property); on a number column likewise, 1 and 1.0 and 0.0 and -0.0 equal (property); a value with no instant (a number, an unparsable string, nil) is refused under eq and ne on a time column, and on a number column another kind equals none
```

```test:operations-filter-typed
the orderings compare by the column's type, as sort orders: a time column against a DateTime, a Date and an ISO 8601 string keeps exactly the rows whose instant stands so, across chunkings, agreeing with DateTime.compare/2 over generated instants; naive, date and mixed time columns by instant; numbers by value, text and a category by spelling; a reading of no value for its type never passes; a value of another kind (a number against a time, a string against a number, nil) is the fault {[i, "value"], {:reading, type}}, answered before any row is read; a column the rows lack keeps none
```

#### 4.1.1 The mask and the gather in native kernels {#operations-filter-native}

**`filter`'s selection, and the gather of the rows it keeps, run in native kernels where the kernels are loaded** (§1.7, macaw_data#38). `Filter.chunk/3` hands the view's column to `filter_mask`, which reads it in place and answers the selection itself (`:all`, `:none`, `{:run, a, n}`, or `{:rows, indexes}`), so a chunk is passed through, dropped, cut or gathered exactly as on the Elixir path. **The rows kept are packed** (macaw_data#484): `indexes` is one binary of little-endian u32, 4 bytes a row counted from the view's first, one fresh binary the kernel writes, and the Elixir path builds the same binary as its scan finds the rows (`Column.where/5`'s `:packed`), so no list is built between the mask and the gather and the two paths answer the same term:
- **`present` and `absent`** read only the validity bitmap, of any column whose bitmap alone says which rows are `nil` (every packed form but the int/float union and `:list`).
- **An int64 or float64 column against a number** (an integer within int64, or a float) compares each reading as Erlang compares numbers: exactly, an integer against a float too, past 2^53 included. **Against any other value** (only under `eq` and `ne`, since an ordering's value is a number here, any other refused by §4.1), no number equals it, so the Elixir path's test of one number is every reading's answer.
- **A time column's instants** (the `:utc`, `:zoned` and `:naive` forms: Unix microseconds in an int64 buffer, a naive column's by its wall clock) are compared under an ordering, `eq` or `ne` with the value's instant (`Order.instant/1`) as int64s, in the number mode (macaw_data#102). That is the very key the Elixir path compares (macaw_data#96), so nothing is decoded.
- **A dictionary of strings** (no booleans beside it) is tested once per dictionary string, by the Elixir path's own test (`eq` and `ne` with `same?/2`'s spellings, the orderings by the column's type), and each row reads its code's answer.
- A missing row passes as the Elixir path's test of `nil` answers. Any other column or test (the union, an integral column's orderings, a date column's comparisons, a time column of mixed kinds, a dictionary with booleans) is the Elixir path's, and so is a float buffer holding a value that isn't finite (`:fallback`).

**The gather** of a chunk's columns at the rows kept (`Column.gather/3`, so every gather and reshape) copies each fixed-width buffer's slots (`take`) and each bitmap's bits (`take_bits`) at the indexes, in their order, repeats allowed, the bits packed least-significant first with zero padding: the Elixir path's bytes. **The indexes come in either of two forms** (`Macaw.Data.Table.Indexes`, macaw_data#484): packed, as the filter answers them, read in place with a `base` added to each (the view's first row, so a view's indexes are gathered from its chunk with no pass to rebase them and no term read an index); or a list, as a step whose indexes come from an Elixir computation holds them (a sort's order, a reducer's picks, a splice's slots), already counted from the chunk's first slot, which the kernel collects once: packing such a list first would add an Elixir pass costing more reductions than the kernel's walk of it (a 50,000-row reorder's gather, within 700,000 reductions as a list, reached 1,080,170 packed first). `take(data, width, indexes, base)` and `take_bits(bitmap, indexes, base)` take either; a packed binary whose size is not a whole number of indexes, or an index plus `base` past its buffer, is a fault, raised, and so is a list that is not proper. The interface version is 9. A text column's offsets and data, and the macaw forms' children, are gathered on the Elixir path from those.
- **Its cost:** no column is decoded and no bitmap expanded; a few nanoseconds a row and a term an index kept. A call over at most `Native.sync_rows/0` rows or indexes runs on a normal scheduler, within 1 ms; a larger one on a dirty CPU scheduler.

```test:operations-filter-native-identical
for generated int, wide int, float, union, category, category with booleans, text and time columns with nils, every test and values of every kind (small and past int64 numbers, strings, atoms, nil, a time; an ordering's, and a time column's eq and ne, of the column's kind, any other refused alike on both paths), chunked several ways and viewed from an offset, the kernel's selection equals the Elixir path's and it answers every form it reads; an integer against a float compares exactly past 2^53; the steps' tables are equal with and without the kernels; a gather at any indexes equals Column.gather/2's slot for slot and bit for bit
```

```test:operations-filter-native-bound
a mask over sync_rows/0 rows, 8,192, and a gather of half as many indexes take under 1 ms on a normal scheduler, a larger view runs dirty with the Elixir path's selection, and an index past its buffer raises
```

### 4.2 take {#operations-take}

`n` (`{:integer, 0}`, required); `side` (`{:enum, [:end, :start]}`, `:end`). The last, or the first, `n` rows in order. An `n` at or above the row count is every row, and `n` of zero is none; a negative `n` is `{:type, {:integer, 0}}`. A design that shows the newest reading beside its history reads `take(n: 1)`. **Outputs:** the input's columns. **Class:** per row (§1.4), reading no column: each chunk's run is resolved from where it sits and the input's count, so a chunk it does not return is never read, and its work grows by a step a chunk, never with the rows.

```test:operations-take-ends
take keeps the last n rows by default and the first with side start; n at or above the count is every row, zero is none, and a negative n is refused
```

### 4.3 window {#operations-window}

`field` (`:field`, required: a time column); `from` and `to` (`:duration`, `nil`), each a duration **ago** as `[n, unit]`, a unit the seconds it names: a `second` is 1, a `minute` 60, an `hour` 3,600, a `day` 86,400, a `week` 604,800 and a `year` 365 days, 31,536,000. A window is an extent of time, not a calendar walk. `latest` (`:boolean`, `false`).

The rows whose reading of `field` lies in **`[now − from, now − to)`**, in order:
- **A given `to` is exclusive**, which stops two adjacent windows sharing a row: `window(from: [1, :year], to: [24, :hour])` and `window(from: [24, :hour], to: [1, :hour])` are disjoint and contiguous.
- **An absent `to` closes the window at `now`, inclusively**, so `window(from: [15, :minute])` is the last fifteen minutes up to now and holds the newest reading.
- **An absent `from` is open** at the old end.

So four windows of decreasing span partition a column exactly.
- **`now`** is the context's `now` (§3.2) when given, else the newest reading of `field` over the rows entering the step. A live dashboard means the wall clock and a test means the data's own end, and only the caller knows which. A derived source's context has no clock (02 §2.3), so in a stored function a window is measured from its data's newest reading.
- **Readings** are seconds: a `DateTime`, a `NaiveDateTime` (as UTC) and a `Date` (at midnight UTC) by their instant, an ISO 8601 string as `Table.temporal?/1` reads one, a number as it is. A `nil` reading is skipped. Any other reading is the fault `{[i, "field"], {:reads, :time}}` (§3.1), answered before any row is read.

**`latest: true`** asks for each entity's current state: of the rows the window selects, for each identity value, the one row whose reading of `field` is greatest, the later row in order where two tie, kept in their order. It is what a request's `latest` gives (01 §2.4), by the same function, `Macaw.Data.Window.latest_rows/3`. The identity is the one the context's `schema` **declares** (`Macaw.Data.Schema.identity/2`), never inferred, and a row whose identity is `nil` names nothing and is dropped. A `latest` step without a schema in its context is the fault `{[i, "latest"], {:needs, :schema}}`, and over a schema declaring no identity `{[i, "latest"], {:needs, :identity}}` (§3.1). Dropping the entities that are gone is a `filter` after it. **Class:** a combine (§1.4). Each chunk's partial is, of the rows the window selects in it, each identity's newest; two runs' partials merge by keeping the greater reading, the second run's on a tie, so ties are broken by chunk order and then by row order, as the rows' order breaks them. The rows kept are gathered from their chunks, in their order.

**Outputs:** the input's columns.

**Class:** without `latest`, per row (§1.4). `now` and the window's bounds are bound over the whole input once; then, for each chunk:
- **a chunk wholly inside the window** passes through unchanged, and its step key holds no `now`, so it holds across frames;
- **a chunk wholly outside it** is dropped;
- **only an edge chunk is cut,** keyed by its slice bounds. Over the column the input is known to be sorted by (`Table.sorted/1`: a source's window field, kept by every per-row step), the bounds are found by binary search, a few readings a chunk, and the chunk is cut to a run without copying; the newest reading is found from the end the same way. Any other column is scanned, every reading read.

```test:operations-window-sorted
over a table sorted by its window field, window binary-searches each chunk, reading a few values a chunk rather than every one, and cuts an edge chunk to a run of it; over an unsorted column it scans and gathers, and the two agree
```

```test:operations-window-spans
a window selects [now - from, now - to): a given to is exclusive, an absent to closes at now inclusively, an absent from is open, so adjacent windows partition the rows; now is the context's or the newest reading; every reading form is read in seconds and any other is a fault; a bad unit is refused
```

```test:operations-window-latest
latest keeps each declared identity's newest row in the window, the later on a tie, in order, dropping a nil identity; without a schema, or with one declaring no identity, it is the step's fault naming what it needs
```

### 4.4 lttb {#operations-lttb}

`fields` (`{:pair, :field}`, required: `[x, y]`, the two columns a line reads); `n` (`{:integer, 3}`, frame-bound, required). **Shape-preserving downsampling** by **MinMaxLTTB** (Van Der Donckt et al., 2023): the least and greatest row of each bucket of the ladder (§4.5.1) are preselected, and Largest-Triangle-Three-Buckets (Steinarsson 2013, `Macaw.Data.Reduce.lttb/3`) selects `n` rows from them. **This is a breaking change** from the exact algorithm over every row (macaw_data#9), recorded with its tolerance; the exact algorithm stays as the function `Macaw.Data.Reduce.lttb/3`, which visualize's sandbox (`lttb/2,3`) calls, and is the oracle the step is held to.
- **The level** is the ladder's coarsest whose bucket is at most `span / (2n)`, `span` the extent of `x` in the scale's space: at least `2n` buckets, so at least `4n` candidates (a preselection ratio of 4). Each run's first and last rows are candidates too.
- **The contract:** at most `n` rows when the rows have no gaps (with gaps, `n` is shared among the runs between them as `Reduce.lttb/3` shares it, and each run of gap rows keeps its first row in place, so a line still breaks where the input broke); the first and the last row kept; deterministic, the same rows under every chunking, inline or cached; input of `n` or fewer rows returned unchanged. An `n` below 3 is refused, since a line needs its two ends and a point between to have a shape.
- **Faithful within a tolerance:** the mean absolute error of the reduced line, read by linear interpolation at every input row's `x` and divided by the extent of `y`, is at most twice `Reduce.lttb/3`'s with the same `n`, plus 0.005, **plus `1/n` for each peak of a sparse-spike series the step keeps beyond `Reduce.lttb/3`'s**. That term is what the metric charges, not a line lost: a kept peak draws a triangle over about two buckets, which reads as error, and a straight line keeping no peak scores better than either (macaw_data#193). Measured over 2,000 generated series of each kind at `n` of 20, the worst ratio of the two errors was 1.43 for sines with noise, 1.39 for random walks and 1.14 for plain noise, each with nothing to charge. Sparse spikes reached 2.13, about 1 series in 2,000 past twice plus 0.005 and each of those keeping more peaks; those keeping no more peaks than `Reduce.lttb/3` reached 1.35.
- an `x` reads in the scale's space (§4.5.1), a number or a time (a number above zero under `log`); a `y` as a number. Any other reading is the step's fault, `{[i, "fields"], {:reads, kind}}` (§3.1);
- **whole rows are kept,** every column of each, so a tooltip over a kept point reads the datum itself. O(n) in the rows.
- **Arithmetic stays in a float's range** (macaw_data#181). Above half the largest float, an `x`'s bound or a bucket's start could pass the range, so an `x` there is `{[i, "fields"], :overflow}`, from `lttb` and `m4` alike (§4.5.1). So is a number past what the scale can read: at 1.0e301 under `time`, read in microseconds, and past a float's range under `log`. `lttb`'s triangles and bucket means are held over a merged partial's y range and the x extent, read once off the pieces: four points a bucket times the largest `x` or `y`, and four times the x extent times the y range, each below half the largest float. Neither the kernel nor the Elixir path checks a point, and past it they would disagree, the kernel's infinities choosing where the Elixir path raises. Inside it they answer as they did. **`Macaw.Data.Reduce`, called directly, holds the same bounds and answers values** (00 §5, macaw_data#192): `lttb/3` and `m4/3` answer `{:ok, elements}`, or `{:data, :list}`, `{:data, :pair}`, `{:n, n}` or `{:width, width}`, `{:accessor, accessor}` and `{:values, :overflow}`; `lttb!/3` and `m4!/3` raise in `format_error/1`'s words.

**Outputs:** the input's columns. **Reducer:** `{"n", 1}`. **Class:** a combine (§1.4): each chunk's partial is its buckets' extremes, partials merge by concatenation (§4.5.1), and the selection runs in `finish/3`, over the candidates in one pass.

```test:operations-lttb-shape
lttb keeps the ends and at most n rows, whole; n or fewer rows come back unchanged; gaps pass through with each run of gaps kept as its first row; a time column under a linear scale reads in seconds and a non-number y is a fault; n below 3 is refused
```

```test:operations-lttb-minmax
lttb is MinMaxLTTB: for generated series and several n, its mean interpolation error is within twice Reduce.lttb's plus 0.005 plus 1/n for each peak kept beyond Reduce.lttb's, the two series seen past twice plus 0.005 are pinned as that case, it keeps at most n rows, the first and the last, and it answers the same rows under every chunking
```

### 4.5 m4 {#operations-m4}

`fields` (`{:pair, :field}`, required); `width` (`{:integer, 1}`, frame-bound, required). Per pixel column the **first, last, minimum and maximum** rows, as `lttb` reads them, deduplicated and in input order. The columns split the extent of the `x` readings in the scale's space. When that is the drawn `x` domain, the reduced line **draws the pixels of the unreduced one** to within a bucket at each column boundary: every column it crosses, with its top, bottom, entry and exit, so a peak is never lost. It is the right choice where one must not be lost: an alert threshold, a heart-rate maximum. `width: "plot"` is what a design means nearly always; an integer is for one reduced for a size it knows. Gaps, readings, faults, whole rows and the cost are `lttb`'s.

- **On the ladder** (§4.5.1): the level is the coarsest whose bucket is at most a quarter of a pixel (`span / width / 4`). Each chunk's partial is its buckets' first, last, least and greatest rows; the merge folds each bucket into the pixel column its start lies in.
- **An extent so small its bucket width underflows** to none leaves level 0's bucket far wider than the extent, and a bucket's column is the clamp its distance would reach, the first or the last (macaw_data#181).
- **Accuracy:** the answer is exactly M4 over pixel columns whose boundaries are moved to a bucket edge, each at most one bucket away: at most a quarter of a pixel, half a pixel under hysteresis. Where the buckets' edges are the pixels' edges it is `Macaw.Data.Reduce.m4/3`'s answer exactly. This is a change from M4 over the rows themselves, within that tolerance.

**Outputs:** the input's columns. **Reducer:** `{"width", 4}`. **Class:** a combine (§1.4).

```test:operations-m4-columns
m4 keeps each column's first, last, minimum and maximum rows, deduplicated in order, so every extreme survives within a bucket of its column; gaps, readings and faults are lttb's; width below 1 is refused
```

```test:operations-m4-ladder
on linear, time and log scales, m4 is exact M4 over pixel columns whose boundaries move to the bucket edge at most one bucket away, and Reduce.m4 itself where the bucket edges are the pixel edges; a bucket straddling a chunk edge merges to the one-chunk answer
```

#### 4.5.1 The bucket ladder {#operations-ladder}

`m4` and `lttb` reduce on **one absolute ladder of buckets** (macaw_data#9 §5, `Macaw.Data.Operations.Transforms.Ladder`), so a chunk's partial depends on its rows, the scale's kind and the level alone, never on the data first read, the extent or a restart:
- **The scale's space** is the context's `scale` (§3.2), which each step declares it reads: `:linear`, `x` as a number or a time in seconds; `:time`, a time in microseconds since the Unix epoch (a number read as seconds); `:log`, `log2` of an `x` above 0, any other raising `ArgumentError` naming the step. Without one, `:time` over a `:time` column and `:linear` otherwise. On a log scale, buckets in log space have even pixel widths.
- **A bucket** at level `k` (any integer, negative too) is `2^k` wide from origin 0: `s` lies in bucket `floor(s / 2^k)`, computed exactly.
- **The level** is the coarsest whose bucket is at most the step's ideal width, from the span (the extent of `x` in the space, read at the ends of a sorted column, else scanned) and its count. **Hysteresis:** the previous level, the context's `level` (§3.2), is kept while its bucket is within a factor of 2 of the ideal width, so a span drifting near a power of two keeps one level and its partials. The level a run used is in each part's resolved context (`Step.parts/4`), for the caller to pass back.
- **A zoom within a level** changes no partial and no step key: the extent and the pixel width enter only the merge. **A zoom out** folds finer partials into the coarser level (`Ladder.coarsen/2`) exactly as computing them there would; partials at two levels merge at the coarser. Only a zoom in computes again.
- **A chunk's partial is one pass over its rows** (macaw_data#41): the bucket's width is read once a partial, an integer `s` at a level `k` of 0 or above lies in bucket `s >>> k` (an arithmetic shift, which is the floor) and below 0 in `s <<< -k`, and a row landing in the open bucket allocates nothing unless it is the bucket's new least or greatest. The partial is the definition's: each run's buckets, `floor(s / 2^k)`, with their first, last, least and greatest points.
- **Chunk edges** needn't align with buckets: a bucket straddling one gets a partial from each chunk, and the merge combines them. **Gaps** split the rows into runs; a run of gap rows is one gap kept as its first row, and a gap on a chunk boundary is kept, the merge joining runs and gaps across the edge.
- **A partial is ordered, and a merge costs the chunks, not the buckets** (macaw_data#39). A partial holds a piece per view, in chunk order: the view's runs and gaps in row order, each run's buckets **ascending by bucket**, each once, every point's ref its row within the view. `combine/2` concatenates the two partials' views and pieces, the second's view indexes moved past the first's, and reads no bucket, so it costs a constant per chunk whatever the buckets each holds; any grouping of the same partials gives the same partial. Since a source's table is sorted by its window field, adjacent chunks share at most the boundary bucket, so the chunk edges are joined **once, when the merged partial is read** (`Ladder.runs/1`): a run continuing across an edge is one run, the bucket it straddles has its two summaries merged, and two gaps meeting at an edge are one gap. Rows whose `x` is not in order still answer exactly: a chunk's run is made ascending when it is computed, and runs whose buckets overlap across chunks are merged bucket by bucket when read. `coarsen/2` is one pass over each run. `finish/3` reads the merged buckets once: `m4` folds them into pixel columns in order (a bucket's column never falls as the bucket rises), and `lttb` takes its candidates in input order, sorting only rows out of order.

```test:operations-ladder-levels
the level is the coarsest whose bucket is at most the ideal width; with the previous level given, a span oscillating around a power of two keeps one level and every unchanged chunk keeps its step key; a zoom within a level keeps every key, and a zoom out folds finer partials into the coarser level's exactly
```

```test:operations-ladder-merge
combining two chunks' partials costs the same reductions whether each holds ten buckets or thousands, and every grouping of a table's partials gives the same merged partial; rows whose x is out of order, chunked any way, give m4 and lttb the one-chunk answer
```

```test:operations-ladder-walk
for generated rows on linear, time and log scales, with gaps, repeated and out-of-order x, integer and float readings, and levels below and above 0, a chunk's partial equals one built from the definition; a sorted chunk of integer x and float y costs at most 12 reductions a row, its two columns' decoding included, and 1.5 a bucket packing its piece (§4.5.3)
```

```test:operations-ladder-gaps
a gap on a chunk boundary survives m4 and lttb, which answer under every chunking as over one chunk
```

#### 4.5.2 The ladder partial's native kernel {#operations-ladder-native}

**A chunk's partial is computed by a native kernel where the kernels are loaded** (§1.7, macaw_data#38). `Ladder.partial/4` hands the view to it when both columns are in a form it reads, on a linear or time scale:
- **x:** int64, float64, timestamp[us] (a UTC, zoned or naive instant's microseconds) or date32. **y:** int64 or float64. Validity is read from each column's bitmap in place, a view's rows counted from its first slot. The `:log` scale, whose `log2` per row must equal `:math.log2/1`, and every other form stay on the Elixir walk.
- **Its answer is the Elixir walk's piece, byte for byte as packed (§4.5.3):** the same segments, runs and gaps, each run's buckets ascending and each once (a run out of x order sorted by bucket and each bucket's summaries merged, as `summary/2` merges them), and every point's `s` and `y` an integer where the walk's is one and the same float where it is a float. `s` follows `space/3` operation for operation: microseconds over 1,000,000 as a float on a linear scale, days times 86,400.0, a float x times 1,000,000.0 on a time scale.
- **It hands the view back** (`:fallback`) where the walk would answer with an integer past 64 bits or raise: an x times 1,000,000 past int64, an integer shifted left past it, a float quotient whose floor is past it, a level whose `2^k` is no float's exact power of two. The Elixir walk then answers, so those edges are its own.
- **Without the kernels, the Elixir walk reads a time x as its instants too** (macaw_data#133): a packed UTC, zoned, naive or date column's microseconds read from its buffer (`Order.instant/1`'s scale, the same integers the kernel reads), on a time scale as the space itself and on a linear one over 1,000,000. No `DateTime` is made for a row and none converted; a `DateTime` is built only for the rows a finish gathers. A sorted 8,192-row UTC chunk costs what an integer x does, about 100,000 reductions at level 0, where it cost 411,913. Any other x form is read as its values.
- **Its cost:** the view's columns are never decoded and no bitmap is expanded; the kernel's time is not counted in reductions. A call over at most `Native.sync_rows/0` rows runs on a normal scheduler: a few nanoseconds a row, and at worst, every row its own bucket, about half a millisecond building the answer. A larger view runs on a dirty CPU scheduler.

```test:operations-ladder-native-identical
for generated rows of every x form the kernel reads, on linear and time scales, with gaps, unsorted x, integer and float y, views at an offset and levels from far below 0 to past a float's exponent, the partial equals the Elixir walk's term for term, and the kernel answered every view it can
```

```test:operations-ladder-native-bound
a call over sync_rows/0 rows, 8,192, each its own bucket, the largest answer a call builds, takes under 1 ms on a normal scheduler, and a view past sync_rows runs on a dirty scheduler with the same answer
```

#### 4.5.3 Packed pieces {#operations-ladder-packed}

**A partial's piece is one binary** (macaw_data#38, #46; `Ladder.Packed`), so a partial a caller's cache holds is a few words on its heap and a binary off it, whatever its buckets, and its merge reads buffers. The Elixir walk packs its segments; the native kernel (§4.5.2) writes the same bytes. Little-endian throughout:
- **A header,** 8 bytes: `1`, then the points' `s` type and `y` type (`0` every one an int64, `1` every one a float64; both `0` with no bucket), a zero byte, and the count of segments (u32).
- **A head a segment,** in row order, 8 bytes: a gap is `0`, three zero bytes and its first row (u32); a run is `1`, three zero bytes and its count of buckets (u32).
- **The runs' buckets,** in order, 88 bytes each: the bucket (i64), then its first, last, least and greatest points, each its row (u32), `s` and `y` (8 bytes each, of the header's types).
- **A piece whose points aren't of one type,** or whose bucket or integer `s` is past int64 (a macaw form's mixed readings, a log scale's far bucket), is `2` followed by the segments in the external term format, every value kept exactly as the walk answered it.

`combine/2` concatenates pieces and reads none; `runs/1` reads each piece once into its buckets as its view's, and `coarsen/2` reads, folds and packs again. A piece read back is the walk's segments, term for term.

```test:operations-ladder-packed-read
for generated segments of either number type, mixed types, values past int64, gaps and runs, a piece packed and read back is the segments, term for term, and read as a view's it is each gap and bucket with that view
```

#### 4.5.4 The finishes' native kernels {#operations-ladder-finish}

**`m4`'s and `lttb`'s finishes run in native kernels where the kernels are loaded** (§1.7, macaw_data#38). `finish/3` hands the merged partial's packed pieces (§4.5.3), coarsened to the step's level, to `m4_finish` or `lttb_finish`, which read them in place and answer the refs the step gathers:
- **The merge read** is `Ladder.runs/1`'s: a run ending one piece and one starting the next are one run, the bucket they share merged by `summary/2`; a gap ending one and one starting the next are one gap, the first; a run whose buckets fall out of order across pieces is sorted by bucket and each bucket's summaries merged.
- **`m4`:** each run's buckets folded into the pixel column their start lies in, `floor((b·2^k − lo) / (hi − lo) · width)` clamped to `[0, width − 1]` (every bucket column 0 when the extent is a point or none), and each column's first, least, greatest and last refs, with each gap's. The refs are the Elixir path's (`M4.refs/3`) as a set, which is all the gather reads.
- **`lttb`:** the candidates of `Lttb`'s Elixir path, each run's first and last points and each bucket's least and greatest, each once in input order, with each gap; then `Reduce.lttb/3` to `n` over them: the run's share `max(min(len, 2), floor(n·len / defined))`, the canonical algorithm's buckets of `every` points, each bucket's mean point summed from the integer 0 and the largest triangle, earliest on a tie. The refs are the Elixir path's (`Lttb.refs/2`), in order.
- **Its arithmetic is Erlang's, operation for operation:** two integers stay an exact integer; an integer meeting a float is first converted to the nearest float; `/` is a float division; floats in Zig's strict mode, no expression reordered or contracted. The expression order is `column_of/3`'s and `Reduce`'s.
- **It hands the partial back** (`:fallback`) where it can't answer exactly that way: a piece kept as a term (§4.5.3), pieces whose points are of different types, an extent or an intermediate integer past int64, a level above 62 or below −1074 (a bucket no int64 or float multiplies exactly), and anything Erlang would raise on (a float that is not finite, a division by zero). The Elixir path then answers.
- **Its cost:** 50 to 60 ns of the scheduler thread's CPU a bucket idle, on the CI runners' CPU (a Ryzen 7 1700), no term built but the refs it answers. A run whose buckets are already in ref order, as a sorted x's are, gives `lttb` its candidates with no sort, and `lttb`'s selection does its arithmetic on the points' own types, known when the kernel compiles. With the suite running beside it the same call's thread CPU time is up to 4.5 times that, since other threads share its core and caches: at most about 300 ns a bucket for either kernel on the runners (macaw_data#432; before those two changes `lttb`'s reached 500, and 1 ms at 2,048 buckets). A call over at most `Native.finish_buckets/0` buckets (1,024) runs on a normal scheduler, within a third of 1 ms at that cost even when every bucket gives `lttb` two candidates; a larger one on a dirty CPU scheduler (`Native.finish_scheduler/1`).

```test:operations-ladder-finish-identical
for generated rows of int, float and time x on linear, time and log scales, integer and float y, gaps, unsorted and repeated x, chunked several ways, at several widths, n and levels, m4_finish's refs equal M4.refs/3's as a set and lttb_finish's equal Lttb.refs/2's in order, the kernels answering every such partial, and the steps' tables equal with and without the kernels; a piece kept as a term, or an extent past int64, is handed back
```

```test:operations-ladder-finish-bound
a finish over finish_buckets/0 buckets, 1,024, each giving lttb two candidates, takes under 1 ms on a normal scheduler, and a larger one runs on a dirty scheduler with the Elixir path's refs
```

### 4.6 sort {#operations-sort}

`field` (`:field`, required); `order` (`{:enum, [:ascending, :descending]}`, `:ascending`). The rows **stably** sorted by the reading of `field`, in that direction. **Readings compare by the column's type, never by term order** (term order compares a `%DateTime{}` as a map, field by field, so by its day before its year; macaw_data#93):
- a `:time` by its instant (`Macaw.Data.Window.position/1`), as `DateTime.compare/2` orders it;
- a `:number` by its value;
- a `:text` by its string, and a `:category` by its spelling (a table holds no declared `order`);
- a type with no order of its own (`:point`, `:term`) by term order.

**A `nil`, and a reading of no value for its type, sorts last in either direction.** The comparison is `Macaw.Data.Source.Order`'s (`key/2`, `sort_by/2`), so a step's `sort` and a request's row order (spec/01 §2.3) order a field alike. A column the rows lack reads `nil` throughout, so the rows keep their order. **Outputs:** the input's columns. **Class:** global (§1.4): each chunk's readings of `field`, then every row sorted and gathered across the chunks.

```test:operations-sort-stable
sort orders rows by the field ascending or descending, keeping equal readings in their input order and a nil reading last either way
```

```test:operations-sort-type
for generated time, number and category columns with gaps, across chunkings, sort in either direction agrees with sorting by the type's comparison (DateTime.compare/2 for a time, the value for a number, the spelling for a category), stably, nil last
```

### 4.7 fold {#operations-fold}

`fields` (`{:list, :field}`, required); `as` (`{:pair, :name}`, `["key", "value"]`). Wide columns to long rows: **one output row per input row per listed column the row has**:
- a listed column the rows lack is skipped, never a fault. That is how a design says "these, if they exist";
- a row's `nil` in a folded column yields no row for it;
- the row's other columns are carried unchanged, the folded columns dropped by spelling;
- the folded column's name goes under the first name of `as`, as the node spells it, and its value under the second;
- rows come in input order, and within a row the columns in the order `fields` lists them, so the series order is the author's.

**Outputs:** the input's columns without the folded ones, then `as`'s two: the key a `:category`, the value the folded columns' type when they share one, else `:term`. **Class:** a per-row reshape (§1.4): each chunk's rows gathered with repeated indexes, the key and value columns added.

```test:operations-fold-long
fold makes one row per input row per listed column it has, in row then field order, carrying the other columns, skipping a missing column and a nil reading, under the as names
```

### 4.8 stack {#operations-stack}

`fields` (`{:list, :field}`, required: the series keys); `order` (`{:one_of, [{:enum, [:none, :ascending, :descending, :inside_out, :reverse, :appearance]}, {:keys, {:list, :field}}]}`, `:none`); `offset` (`{:enum, [:none, :expand, :silhouette, :wiggle, :diverging]}`, `:none`). d3-shape's stack (`Macaw.Data.Stack`, ported from `Visualize.Shape.Stack`), each series' value its reading, `nil` read as `0`; a reading that is neither is the fault `{[i, "fields"], {:reads, :number}}` (§3.1).

**The order** is a permutation of the series, bottom first:
- `none`: `fields` order;
- `reverse`: its reverse;
- `ascending` and `descending`: by each series' sum, stably;
- `appearance`: d3's `stackOrderAppearance`, ascending by the index of each series' first greatest value, stably;
- `inside_out`: d3's `stackOrderInsideOut`. In order of appearance, each series joins the top when the top's sum is less than the bottom's, else the bottom; the order is the bottom reversed, then the top;
- `{:keys, [k, …]}` (a node may write `%{keys: [...]}`): a fixed order, the listed keys bottom first, then the keys it does not list in `fields` order. A listed key not in `fields` is ignored.

Every order but `keys` is computed from the rows the step is given, so over a streaming source it is computed afresh each time, and a layer can change places. A design whose layers must hold their places fixes them with `keys`.

**The offset** sets the baselines:
- `none`: each series sits on the previous one's top from zero;
- `expand`: each column normalized to sum to 1 (a column summing to 0 stays 0);
- `silhouette`: centered on zero;
- `wiggle`: Byron and Wattenberg's streamgraph baseline, which minimizes the weighted change in slope;
- `diverging`: positives stack up from zero and negatives down, each apart, and a zero sits at zero.

**The cost is linear in the rows** for every order and offset (#126): the offsets that read a column across the series (`expand`, `silhouette`, `diverging`) take the points column by column once, never by index, and `expand` normalizes as it stacks, so the points are copied once.

```test:operations-stack-linear
every offset's work is linear in the rows, four times the rows under five times the work; every offset over twenty thousand rows answers in a stored function within the runner's default bounds
```

**Rows:** one per series in `fields` order, per datum in data order: the datum's columns plus `key` (the series' key), `series` (its stacking position, 0 the bottom), `value`, `y0` and `y1`, the names visualize's marks read. **Outputs:** the input's columns, then `key` (`:category`), `series`, `value`, `y0` and `y1` (`:number`). **Class:** global and a reshape (§1.4): each chunk's readings of the series, the offsets stacked across every row, the datum's columns gathered with repeated indexes and the stack's columns added.

```test:operations-stack-orders
every order and offset matches d3-shape's on the reference fixtures, keys fixed and the others computed from the rows; nil reads as zero and a non-number is the step's fault; each row carries the datum's columns and its key, series, value, y0 and y1
```

**`Macaw.Data.Stack.generate/2`** stacks any source, read by `Macaw.Data.Table.rows/1`: `{:ok, series}`, or `Macaw.Data.Table.source/1`'s `{:error, faults}` for a source of no shape it reads, never a raise (macaw_data#161, 00 §5). Rows with no names, a tensor's or tuple rows, are `{[:names], :required}` under the default value function, which reads a datum's key by name (`Macaw.Data.Table.named/2` names them, or a value function of the caller's reads them). `generate!/2` answers the series alone or raises `Macaw.Data.Error` with the faults. `stacked/2` stacks a list as it is, each element given to the value function, with no source to refuse: `{:ok, series}` or the faults below, and `stacked!/2` raises them. The step stacks row places so, with a value function of its own. `series/2` is `stacked!/2` under the name it has always had: a bare list, so it raises what `stacked/2` answers.

**What a stack reads as a number** (macaw_data#178). Each value function's answer is a number, or the fault `{[key, j], {:reads, :number}}`, row `j` under `key`, every one at once. The default function reads `nil`, and a key a row lacks, as `0`; a function of the caller's answering `nil` answers no number. One case does no arithmetic and so reads nothing as a number: a stack of one key under the `none` offset and an order that reads no value (`none`, `reverse`, `keys`) answers each value as it is, in `value` and `y1`.

**A sum past a float's range is `:overflow`, never a raise** (§5). The BEAM has no infinity, so a float result past the largest float, or an integer past it beside a float or under a division, has no value. A point's is `{[key, j], :overflow}`, the first of its series; a series' sum that an order reads, or the sum of a side `inside_out` builds, is `{[:order], :overflow}`; the step's is `{[i, "fields"], :overflow}`. Whatever a float holds is the BEAM's own answer, to the bit, and integers alone never overflow.

```test:operations-stack-source
Stack.generate/2 answers {:ok, series} for any source rows/1 reads, a table and a column map among them, and source/1's faults for a column map of unequal columns, a tensor of rank 3 and any other term, and {[:names], :required} for unnamed rows under the default value function; generate!/2 raises exactly those faults as Macaw.Data.Error
```

```test:operations-stack-values
a value that is no number is {[key, j], {:reads, :number}} under every order and offset, every one at once, from the default function and a caller's, nil from a caller's among them, and generate!/2, stacked!/2 and series/2 raise those faults; the default function reads nil and a missing key as zero; one key under the none offset and an order reading no value answers each value as it is; no keys or no rows read nothing; a sum past a float's range is :overflow at the point, an order's sum at [:order], the step's at [i, "fields"]; a sum a float holds and integers of any size are unchanged; the arithmetic agrees with the BEAM's over the whole range, :overflow exactly where it raises; for generated values under the stack's own keys, every order and offset, generate/2 answers and never raises
```

### 4.9 bin {#operations-bin}

`field` (`:field`, required); `thresholds` (`{:one_of, [{:integer, 1}, {:list, :number}]}`, `10`); `as` (`{:one_of, [:name, {:list, :name}]}`, `"count"`); `fn` (`:aggregate`, `nil`) and the named aggregate's options. The readings of `field` with `nil`s dropped, binned:
- **The domain** is the readings' extent `[d0, d1]`.
- **An integer `n` thresholds** is `n` equal-width bins: `n − 1` inner thresholds at `d0 + i · (d1 − d0) / n`. A list is the inner thresholds as given.
- **A reading belongs to** the first bin `[x0, x1)` holding it, or to the last bin when it equals the domain's maximum.
- One row per bin, in order: `x0`, `x1`, `y0` (`0`, so a histogram's channels read the rows alone), `as` and `values` (the bin's readings, in input order).

`as` holds the bin's count, or, with `fn`, the named aggregate of the bin's readings (`bin(field: "latency", fn: "median")`), an empty bin's being that aggregate's empty value (§5). **A statistic of several numbers** (`box`, §1.2) writes one float column a number in place of `as`: its own names (`q1`, `median`, `q3`, `low`, `high`) while `as` is the default, or the names `as` lists, as many; any other `as` is `{[i, "as"], {:type, {:list, :name, 5, 5}}}`, and a list beside an aggregate of one value `{[i, "as"], {:type, :name}}` (§3.1). No readings yield no rows; a reading that is not a number is the fault `{[i, "field"], {:reads, :number}}` (§3.1).

**Outputs:** `x0`, `x1`, `y0` (`:number`), `as` (`:number`, or the aggregate's output type; a statistic of several numbers' columns, `:number`) and `values` (`:term`). **Class:** counting, or with an `fn` that has the combining form (§1.2), a combine (§1.4): the bins are bound over the whole input's extent once, each chunk's readings are binned into each bin's count or state and its readings in order, and the bins merge, states by the combining form and readings in chunk order. With any other `fn` (`median`, `quantile`, `distinct`, …) it is global (§1.4): each chunk's readings binned, and every bin's readings reduced at once in the merge.

```test:operations-bin-counts
bin splits the extent into n equal bins or at the given thresholds, each reading in its half-open bin and the maximum in the last, counting by default or reducing each bin's readings by fn; no readings yield no rows
```

### 4.10 aggregate and sum {#operations-group}

`aggregate`: `field` (`{:one_of, [:field, {:pair, :field}]}`, `nil`); `fields` (`{:list, {:one_of, [:field, {:pair, :field}]}}`, `nil`); `fn` (`:aggregates`, required) and each named aggregate's options; `by` (`{:one_of, [:field, {:list, :field}]}`, `nil`); `as` (`{:one_of, [:name, {:list, {:one_of, [:name, {:list, :name}]}}]}`, each aggregate's names).
- **Groups:** one row per distinct value of `by` (a list of fields groups by every one), in order of first appearance, a `nil` value a group of its own. A `by` column the input lacks (one an earlier step removed, as `fold` removes its fields) reads `nil` throughout, so every row is the one `nil` group, its state the field's packed run's as without `by`, never a fault and never a raise (macaw_data#348). The row holds `by`'s columns and, under `as`, the aggregate of the group's readings of `field`, `nil`s dropped. Without `by`, one row holds `as` alone.
- **A pair field** `[x, y]` reads each row as the point `[x, y]` for an aggregate that reads points (`slope`, §5), `x` in seconds when it is a time. A row whose `x` or `y` is `nil` is dropped.
- **Several aggregates in one step** (macaw_data#336): `fn` a list, each aggregate of `field`, or of its own field in `fields` (as many as `fn`, in its order); or one `fn` over each of `fields`. The group's one row holds, after `by`'s columns, each aggregate's column in order, under its name in `as` (a list, as many as the aggregates) or its own name: `aggregate(field: "price", fn: ["first", "max", "min", "last"], as: ["open", "high", "low", "close"], by: "bucket")` is a candle a bucket. Each aggregate reads its own field as a lone one would (its readings, `nil`s dropped, checked against its `reads/0`); its fault is at `field`, or at `fields` for one of them. Exactly one of `field` and `fields` is given: neither is `{[i, "field"], :required}`, both `{[i, "fields"], {:conflicts, "field"}}`; `fields` of another length than a list `fn` is `{[i, "fields"], {:length, n}}`, `as` of another length than the aggregates `{[i, "as"], {:length, n}}`, and two columns of one name `{[i, "as"], {:duplicate, name}}` (§3.1).
- **A statistic of several numbers** (`box`, §1.2) is written as **one float column a number**, packed as float64 directly from its summary (`summary/2`), never a column of terms a later step must decode: `q1`, `median`, `q3`, `low` and `high`, or the five names its `as` lists (a list of five; a single name is `{[i, "as"], {:type, {:list, :name, 5, 5}}}`). A number no float holds (an integer past a float's range) is `:overflow` at its field, `field` or `fields` as it is named, in a list of `fn` too (macaw_data#351). The readings beyond the whiskers are `outliers`' rows (§4.15).

`sum` is **`aggregate` with `fn: "sum"`**: `field`, `by` and `as` (`"sum"`), no `fn`. It is vocabulary a design writes, not an alias kept for compatibility, so it is never deprecated.

**Outputs:** `by`'s columns with their input types, then each aggregate's: `as` of its output type, or a statistic of several numbers' five, `:number`. **Class:** `sum`, and `aggregate` whose every `fn` has the combining form (§1.2: `count`, `sum`, `mean`, `min`, `max`, `extent`, `first`, `last`), is a combine (§1.4): each chunk's groups in order of first appearance, each with its state (one an aggregate), and two runs' groups merged, the first run's order first and each group's states by the combining form. With any other `fn` it is global (§1.4): each chunk's groups in order of first appearance, each with its readings, found as a combine's groups are, and every group's readings, merged in chunk order, reduced at once in the merge; an aggregate among several that has the combining form keeps its states there too. **A chunk's groups are found in one pass** (macaw_data#41): a row's group is looked up and its state, first row and count updated together, once a row; grouped by one category column, the rows are grouped by the column's dictionary codes and each group named by its string once; grouped by one number or time column (a `bucket`'s), by the bits of its slots, a run of rows of one key stepped together and its group's map updated once a run, each group named once by its first row's value.

```test:operations-group-chunk
for generated rows, aggregate with count, sum and mean by a category column, by a number column, by two columns and by none gives each chunk's groups in order, their states, first rows and counts as grouping row by row does; summing a chunk of 8192 rows by a category column costs at most 16 reductions a row
```

```test:operations-group-rows
aggregate makes one row per distinct by value in order of first appearance, or one row without by, holding the named aggregate of the group's non-nil readings; a pair field reads points; sum equals aggregate with fn sum
```

```test:operations-group-many
aggregate with a list of fn, of one field or of fields, makes one row per group holding each aggregate under its as name, equal to each aggregate run alone, first, max, min and last a candle; it is a combine when every aggregate has the combining form, global otherwise, and for generated rows every chunking and every grouping of its partials gives equal? results; its outputs name its run's columns; a stored function calls it through Ops; an aggregate's fault is at its field
```

```test:operations-group-box-columns
aggregate and bin by box write q1, median, q3, low and high as packed float64 columns, never a term column, each equal to box's value of the group's readings under every chunking, nil where it is nil, under as's five names when given; outliers' rows are exactly box's outliers; an integer past a float's range is :overflow at the field
```

### 4.11 spectrum {#operations-spectrum}

`field` (`:field`, required: the sample column); `time` (`:field`, `nil`); `every` (`:positive`, `nil`: the seconds between samples); `samples` (`:power_of_two`, `nil`); `window` (`{:enum, [:hann, :hamming, :none]}`, `:hann`); `detrend` (`:boolean`, `false`); `as` (`{:one_of, [{:list, :name, 2, 3}, :name]}`, `["frequency", "magnitude"]`).

A time series to its **one-sided amplitude spectrum** by a radix-2 Cooley–Tukey FFT, `Macaw.Data.FFT` (ported from `Visualize.Data.FFT`; pure Elixir, `O(N log N)`):
- **The sample interval** is `every` when given; else the median positive gap between consecutive non-`nil` readings of `time` (`DateTime`s in seconds, numbers as they are); else `1`.
- **The samples:** the newest `samples` rows with a numeric reading of `field`. When `samples` isn't given, that is the largest power of two not above their count. Fewer than two, or fewer than `samples`, yield no rows.
- **Detrending:** with `detrend: true`, the samples' mean is subtracted first, so an offset doesn't leak from the DC line into the bins beside it.
- **The taper:** `hann` is `0.5 − 0.5 cos(2πi/(N−1))` and `hamming` is `0.54 − 0.46 cos(2πi/(N−1))`. A sequence shorter than four is not tapered.
- **The lines:** the samples are transformed and read as `samples / 2` lines, `k` from 0. A line's frequency is `k / (samples · every)` hertz. Its magnitude is `|X_k| · 2 / (samples · gain)`, where `gain` is the window's mean, and the DC line is not doubled. Its phase is the argument of `X_k`.
- **`Macaw.Data.FFT` answers values** (00 §5): `fft/1` answers `{:ok, terms}`, or `{:error, {:samples, n}}` for a length that is not a power of two `{:error, {:values, :number}}` for a term that is no number or `{re, im}` pair, and `{:error, {:values, :overflow}}` for readings whose absolute parts sum to half the largest float or past it (macaw_data#192); `spectrum/3` answers `{:ok, lines}`, or `{:samples, s}`, `{:window, kind}`, `{:every, every}`, `{:values, :number}`, `{:values, :overflow}` and `{:opts, :keyword}`; `magnitudes/1` and `window/2` answer `{:ok, list}`, or `{:values, :number}`, `{:values, :overflow}` and, for `window/2`, `{:window, kind}`. `fft!/1`, `spectrum!/3`, `magnitudes!/1` and `window!/2` raise in `format_error/1`'s words.

Each row holds `as`'s names for the frequency and the magnitude, and a third name, when `as` gives one, for the phase. A single name is the frequency's, with the magnitude `"magnitude"`; a list of any other length is refused by validation, `{[i, "as"], {:type, {:one_of, [{:list, :name, 2, 3}, :name]}}}` (§3.1).

**Outputs:** the `as` names, `:number`. **Class:** global (§1.4): each chunk's readings of `field` and `time`, the transform over the newest samples of all of them.

**A spectrum's arithmetic stays in a float's range** (macaw_data#181). `FFT.spectrum/3` answers `{:error, {:values, :overflow}}` for readings whose absolute sum reaches 1.0e152, past which a term's square could pass the range, and `{:error, {:every, :overflow}}` for an interval whose frequencies are past it. The step answers them at `field` and `every`, and a gap between two readings of `time` past the range at `time`.

```test:operations-spectrum-lines
a sine's spectrum peaks at its frequency with its amplitude under every window; the interval is every, else the time column's median gap, else 1; samples default to the largest power of two and are refused when not one; detrend removes the DC leak; as names two or three columns
```

### 4.12 density {#operations-density}

`field` (`:field`, required); `by` (`{:one_of, [:field, {:list, :field}]}`, `nil`); `extent` (`{:pair, :number}`, `nil`); `n` (`{:integer, 2}`, `64`); `kernel` (`{:enum, [:gaussian, :epanechnikov]}`, `:gaussian`); `bandwidth` (`:positive`, `nil`); `as` (`{:pair, :name}`, `["value", "density"]`). A **kernel density estimate** of the readings of `field`, `nil`s dropped, for a violin, a density or a ridgeline chart (macaw_data#309):
- **The points** are `n` evenly spaced over the extent, both ends included: the `i`-th is `lo · (1 − t) + hi · t`, `t = i / (n − 1)`. The extent `[lo, hi]` is `extent`, its two numbers in either order, else the readings' least and greatest.
- **The density** at a point `x` is `Σ K((x − v) / h) / (count · h)` over the readings `v`, `h` the bandwidth. `gaussian` is `K(u) = e^(−u²/2) / √(2π)`, and `epanechnikov` is `K(u) = 0.75 · (1 − u²)` for `|u| ≤ 1`, else `0`. A reading more than 40 bandwidths from a point adds nothing to it, which a Gaussian's kernel there is below a float's least.
- **The bandwidth** is `bandwidth`, else **Scott's normal reference rule** over the readings, as vega-statistics states it: `1.06 · s · count^(−1/5)`, `s` the first that is not zero of `min(σ, IQR / 1.34)`, `σ` (the sample deviation, `deviation`'s, `0` of one reading), `|q1|` and `1`. The quartiles are `quantile`'s (§5).
- **Groups:** with `by`, one estimate a distinct value of `by` (a list of fields groups by every one), in order of first appearance, a `nil` value a group of its own. Each group is estimated over its own readings, extent and bandwidth, and its rows hold `by`'s columns. A group with no reading has no rows, and no readings yield no rows.

The rows are a group's `n` points in order, then the next group's: `by`'s columns, the point under `as`'s first name and its density under the second. A reading that is not a number is `{[i, "field"], {:reads, :number}}` (§3.1). **Arithmetic past a float's range is a fault, never a raise** (§5): a bandwidth that Scott's rule finds past the range, or so small that it is zero, at `field`; points past it at `extent`, or at `field` for the readings' own extent; and a density past it, which only a bandwidth small enough makes, at `bandwidth`, or at `field` for Scott's.

**Outputs:** `by`'s columns with their input types, then `as`'s two, `:number`. **Class:** a combine (§1.4). Each group's extent, bandwidth and count are bound over the whole input once, in `bind/3`, **never a chunk's**: a chunk's readings alone would give another bandwidth. Each chunk's part is its groups in order of first appearance, each holding, at every point, the sum of its readings' kernels, **summed exactly** (§5's exact sum), and two parts merge by adding the sums, the first's groups first. So the estimate is the same bits under any chunking, and the kernels' work, a reading's at every point, is done a chunk at a time.

```test:operations-density-estimate
density answers n points over the readings' extent or the extent given, evenly spaced with both ends, each the kernels' mean over the bandwidth by the gaussian or the epanechnikov kernel, the bandwidth given or by Scott's rule; by groups estimate apart in order of first appearance; no readings yield no rows; its outputs name its run's columns; a stored function calls it through Ops; a malformed option, a reading that is not a number and arithmetic past a float's range are faults at their keys, never a raise
```

```test:operations-density-integral
for generated readings, kernels and bandwidths, the density integrates to 1 within 0.001 over a wide extent by the trapezoid rule
```

```test:operations-density-chunks
density is a combine whose bandwidths are bound over the whole input, never a chunk's; for generated rows with and without by, every chunking gives the same bits
```

### 4.13 cumulative {#operations-cumulative}

`field` (`:field`, required); `fn` (`{:enum, [:sum, :count, :min, :max, :mean]}`, `:sum`); `order` (`:field`, `nil`); `by` (`{:one_of, [:field, {:list, :field}]}`, `nil`); `as` (`:name`, `"cumulative"`); `before` (`:name`, `nil`). A **running statistic**, for a waterfall or a cumulative distribution (macaw_data#309):
- **Along an order:** the rows' own order, or with `order` the rows stably sorted by its readings ascending, as `sort` orders them (§4.6), `nil` last.
- **Each row** holds, under `as`, the statistic `fn` (§5) of every reading of `field` along that order up to and including its own, `nil`s dropped: a row whose reading is `nil` holds the value of the readings before it, and a row before any reading the statistic's empty value (`0` for `sum` and `count`, `nil` for the rest).
- **`by` starts it again**: at each change of `by`'s value along the order (a list of fields changes when any one does), the statistic starts from no readings. A change, not a group: a value met again after another starts again.
- **The statistics are §5's**, read through their streaming forms, so the readings each reads are its own (`sum` and `mean` numbers, `min` and `max` numbers or times of any kinds, `count` anything), and a reading of the wrong kind is `{[i, "field"], {:reads, kind}}` (§3.1). **A sum is exact** (§5): the running sum is the exact sum of the readings so far, rounded once at each row, so the last row's value is, to the bit, the statistic of every reading, whatever the chunking. A running `sum` or `mean` past a float's range is the fault `{[i, "field"], :overflow}`, as theirs is.

- **`before`** (macaw_data#336) adds a second column of that name: the statistic of the readings **strictly before** the row along the order, since the last change of `by`, so at a run's start the statistic's empty value. It is exact as `as` is: a row's `before` is, to the bit, the `as` of the row before it in its run. A waterfall's bar runs from `before` to `as`. `before` naming `as`'s column is `{[i, "before"], {:duplicate, name}}` (§3.1).

The output is every row of the input, in the order the statistic ran along, each with its columns and `as` added (a column `as` spells already is replaced), then `before`.

**Outputs:** the input's columns, then `as` of the statistic's output type (`:number`; the input's type for `min` and `max`), then `before` of the same type when given. **Class:** global (§1.4): a row's value reads every row before it, in every chunk before its own, and only the whole input shows whether a running sum stays in a float's range. Each chunk's part is its readings, `by`'s values and `order`'s readings; the merge runs the statistic along the order and gathers the rows across the chunks (`Step.gather/5`) with `as` added. The running sum counts each float's exact units as it is added, so a row's value costs one rounding, not a recount of every reading before it.

```test:operations-cumulative-running
cumulative holds at each row the running sum, count, min, max or mean of the readings so far along the rows' order or along order, nils dropped, starting again at each change of by; every row is kept with its columns; its outputs name its run's columns; a stored function calls it through Ops; a malformed option, a reading of the wrong kind and a sum past a float's range are faults, never a raise
```

```test:operations-cumulative-before
cumulative's before holds at each row the statistic of the readings strictly before it along the order, the empty value at each run's start, to the bit the previous row's as within a run, along the rows' order and along order and by alike, for generated readings under every chunking; before naming as is a fault
```

```test:operations-cumulative-exact
for generated readings and every statistic, with and without order, the last row's value is the aggregate's of every reading to the bit, and every chunking gives the same bits; a running sum is exact where a float fold is not
```

### 4.14 time_parts {#operations-time-parts}

`field` (`:field`, required); `parts` (`{:list, {:enum, [:year, :quarter, :month, :iso_week, :week, :weekday, :day, :day_of_year, :hour]}, 1, 9}`, required); `time_zone` (`:name`, `"Etc/UTC"`); `week_start` (`{:enum, [:monday, :tuesday, :wednesday, :thursday, :friday, :saturday, :sunday]}`, `:monday`). The **calendar parts** of each reading of `field`, for a calendar heatmap (macaw_data#309), each part a new column of its name, `:number`:

| Part | Is |
|---|---|
| `year` | the year |
| `quarter` | the quarter, `1` to `4` |
| `month` | the month, `1` to `12` |
| `iso_week` | the ISO 8601 week, `1` to `53`: the week holding the date's Thursday, numbered in that Thursday's year, so 2021-01-03 is week 53 |
| `week` | the week of the year, `1` to `54`, weeks starting on `week_start`: the week holding January 1 is `1`, however few of its days are the year's, and each `week_start` day begins the next, so `1 + ⌊(day_of_year − 1 + d) / 7⌋`, `d` the days from `week_start` to January 1's weekday (macaw_data#336) |
| `weekday` | the weekday numbered from `week_start`, `1` to `7`: Monday `1` to Sunday `7` by default, the ISO weekday; Sunday `1` to Saturday `7` from `sunday` |
| `day` | the day of the month |
| `day_of_year` | the day of the year, `1` to `366` |
| `hour` | the hour, `0` to `23` |

- **Times of every kind are read as instants**, as `Macaw.Data.Source.Order.instant/1` places them (§4.1): a `DateTime` in any zone at its UTC instant, a `NaiveDateTime` its wall clock read as UTC, a `Date` at its midnight. So the parts of one instant are the same whatever kind of time holds it, and a time column, which holds every kind as a `DateTime` from the edge on (01 §1.1), reads as the times it was given.
- **The parts are the instant's wall clock in `time_zone`:** `"Etc/UTC"` (and `"UTC"`, `"Z"`) by default; a fixed offset `"+HH:MM"` or `"-HH:MM"`, hours `00` to `23` and minutes `00` to `59`; or a zone the host's time-zone database names (`Calendar.get_time_zone_database/0`), each instant shifted into it. A zone none of these reads is the fault `{[i, "time_zone"], {:unknown, :time_zone, zone}}` (§3.1), found before any row is read: Elixir's default database holds UTC alone, so a named zone needs a host that configures one. **No clock is read**: a part is a function of the reading and the zone.
- A `nil` reading's parts are `nil`, as are an instant's that the host's database cannot shift. A reading that is not a time (a number, a string that is no ISO 8601 time at the edge, a category) is `{[i, "field"], {:reads, :instant}}` (§3.1). A part listed twice is one column.

**Outputs:** the input's columns, then each part's, in `parts`' order (a column a part spells already is replaced). **Class:** per row (§1.4), a reshape: each chunk's rows kept in place, every column carried by copying its slots, and the parts added from the chunk's own readings, so a chunk's part depends on that chunk alone.

```test:operations-time-parts-calendar
for generated times of every kind (a DateTime in UTC and in another zone, a NaiveDateTime and a Date) and every fixed zone, each part agrees with Calendar's, the ISO week and weekday with :calendar's; the ISO week at the year's edges belongs to the year of its Thursday
```

```test:operations-time-parts-week
for generated dates and every week_start, week is 1 on January 1, steps by one exactly on each week_start day and never past 54, and weekday is 1 on the week_start day, counting to 7; monday keeps the ISO weekday; iso_week ignores week_start
```

```test:operations-time-parts-zone
time_parts reads the parts in time_zone, UTC by default, a fixed offset, or a zone the host's database names; an unknown zone, a malformed offset and a reading that is no time are faults, never a raise; nil reads nil; it is a per-row reshape keeping every row, column and chunk, a part named twice added once; its outputs name its run's columns; a stored function calls it through Ops
```

### 4.15 outliers {#operations-outliers}

`field` (`:field`, required); `by` (`{:one_of, [:field, {:list, :field}]}`, `nil`); `whisker` (`:positive`, `1.5`). **The rows whose reading lies beyond its group's fences** (macaw_data#336), a box plot's points beside the box `aggregate(fn: "box")` writes (§4.10): a group is a distinct value of `by` (a list of fields groups by every one, a `nil` value a group of its own), or every row without it; its fences lie `whisker` IQRs beyond its quartiles, `box`'s (`Aggregates.Box.fences/2`), so a row is an outlier here exactly when its reading is among `box`'s `outliers` (§5). A `nil` reading is no outlier.

The rows are kept as they are, every column, in the input's order: nothing is added, so a layer reads the reading, its group and the datum's identity from the row itself. A reading that is not a number is `{[i, "field"], {:reads, :number}}`, and a quartile past a float's range `{[i, "field"], :overflow}` (§3.1).

**Outputs:** the input's columns. **Class:** global (§1.4): a group's fences read all its readings, in every chunk. Each chunk's part is its keys and readings; the merge finds each group's fences and gathers the rows beyond them across the chunks (`Step.gather/5`) from their buffers.

```test:operations-outliers-rows
outliers keeps exactly the rows whose reading box answers among its outliers, by group and whisker, every column and in input order, nil readings never; under every chunking the rows are equal?; its outputs name its run's columns; a stored function calls it through Ops; a reading that is no number is a fault, never a raise
```

### 4.16 unpack {#operations-unpack}

`field` (`:field`, required); `keys` (`{:list, :name, 1, 64}`, required); `as` (`{:list, :name}`, `nil`: the keys); `types` (`{:list, {:enum, [:number, :time, :category, :text, :term]}}`, `nil`: `term` each). **A map column split into columns** (macaw_data#336), a general reshape: each key a column named by `as` (as many as `keys`), of the type `types` declares (as many as `keys`), holding each row's value under that key, an atom or a string matched by spelling. A `nil` reading, and a key the map lacks, read `nil`. Every row and column is kept, the map's included.

A reading that is not a map (a struct is none) is `{[i, "field"], {:reads, :map}}`; a value that is no number in a `number` column `{[i, "types"], {:reads, :number}}`, and no time in a `time` column `{[i, "types"], {:reads, :instant}}`, found over the whole input before any chunk is read (§3.1). A statistic never routes through `unpack`: `box` writes its own columns (§4.10).

**Outputs:** the input's columns, then each key's (a column a key's name spells already is replaced). **Class:** per row (§1.4), a reshape: each chunk's rows kept in place and every column carried, the keys' columns added from the chunk's own readings.

```test:operations-unpack-columns
unpack adds one column per key of each row's map, by either spelling of the key, nil for a nil map or a missing key, of its declared type, every row and column kept; as and types name and type them; a reading that is no map and a value not of its type are faults at field and types, never a raise; it is a per-row reshape equal under every chunking; its outputs name its run's columns; a stored function calls it through Ops
```

### 4.17 explode {#operations-explode}

`field` (`:field`, required); `as` (`:name`, `nil`: the field's own name); `type` (`{:enum, [:number, :time, :category, :text, :term]}`, `:term`). **A list column turned into rows** (macaw_data#336), a general reshape: one output row per element of each row's list, in row then list order, carrying the row's other columns, the element under `as` of `type`. Without `as` the element replaces the list under its name; with it, the list is carried too. A `nil` reading and an empty list yield no row; a `nil` element is a row holding `nil`.

A reading that is not a list is `{[i, "field"], {:reads, :list}}`, and an element not of `type` `{[i, "type"], {:reads, kind}}` (§3.1, §4.16).

**Outputs:** the input's columns, then `as` of `type` (a column it spells already is replaced). **Class:** per row (§1.4), a reshape: each chunk's rows repeated once an element, the carried columns gathered at the repeated indexes and the element's column added.

```test:operations-explode-rows
explode makes one row per element of each row's list in row then list order, carrying the other columns, none for nil or an empty list, the element under as or in place of the list, of its type; a reading that is no list and an element not of its type are faults, never a raise; it is a per-row reshape equal under every chunking; its outputs name its run's columns; a stored function calls it through Ops
```

### 4.18 bucket {#operations-bucket}

`field` (`:field`, required); `every` (`:interval`, required); `as` (`:name`, `"bucket"`). **A time bucket** (macaw_data#336): each reading's bucket start, added as the time column `as`, so `aggregate(by: "bucket")` groups by it (a candle an interval). The buckets lie end to end from the Unix epoch, `every` long: a reading's is the greatest multiple of `every` not after its instant, in microseconds, so `"1d"` is a UTC day and `"1h"` an hour. Every kind of time is read as the instant `Order.instant/1` places it (§4.14); the start is a UTC `DateTime`, at second precision when `every` is whole seconds, else at microseconds. A `nil` reading's bucket is `nil`.

A reading that is no time (a number among them) is `{[i, "field"], {:reads, :instant}}`, and an `every` under a microsecond or past `10^12` seconds, so that every bucket's start is an instant the packed column holds, `{[i, "every"], {:type, :interval}}` (§3.1).

**Outputs:** the input's columns, then `as` (`:time`; a column it spells already is replaced). **Class:** per row (§1.4), a reshape: each chunk's rows kept in place and every column carried. **A UTC column is bucketed where it lies:** its microseconds matched from its buffer and the starts written as a packed UTC column with the input's validity (`Column.written/4`), no time decoded; another column's readings are placed as instants.

```test:operations-bucket-starts
bucket adds each reading's bucket start, the greatest multiple of every from the epoch not after its instant, for generated instants of every kind and every interval form, nil of nil; a reading that is no time and an interval under a microsecond are faults, never a raise; it is a per-row reshape equal under every chunking, a UTC column's starts written packed; aggregate by the bucket gives a candle; its outputs name its run's columns; a stored function calls it through Ops
```

## 5. Statistics {#operations-statistics}

Each is an aggregate of `macaw_data`'s package implementing §1.2 (`Macaw.Data.Operations.Aggregates.*`), ported from `Visualize.Data` and matching visualize's function on its fixtures. The readings come with `nil`s dropped (§1.2). A **number** is an integer or a float; a **time** a `DateTime`, `NaiveDateTime` or `Date`, compared as instants (`Macaw.Data.Window.compare/2`). A numeric column of a table is read from its packed binary without building a row list.

| Name | Options | Value | Of no readings | Output type | Unit |
|---|---|---|---|---|---|
| `count` | | the number of readings | `0` | `:number` | dropped |
| `distinct` | | the number of distinct readings (`===`, a category by spelling) | `0` | `:number` | dropped |
| `min` | | the least reading, numbers or times | `nil` | the input's | kept |
| `max` | | the greatest | `nil` | the input's | kept |
| `extent` | | `[min, max]` | `nil` | `:term` | kept |
| `sum` | | the sum of numbers, exact: integers as an integer; with a float among them, the exact sum rounded once to the nearest float, ties to even | `0` | `:number` | kept |
| `mean` | | the arithmetic mean, a float: the exact sum over the count | `nil` | `:number` | kept |
| `median` | | the middle of the sorted readings; of an even count, the mean of the two middles | `nil` | `:number` | kept |
| `quantile` | `p` (`{:number, 0, 1}`, required) | linear interpolation between the sorted readings: at `i = (n − 1) · p`, `v[⌊i⌋] + (v[⌊i⌋+1] − v[⌊i⌋]) · (i − ⌊i⌋)`, the last index clamped | `nil` | `:number` | kept |
| `variance` | | the sample variance, `Σ(v − mean)² / (n − 1)` | `nil`, and `nil` of one | `:number` | dropped |
| `deviation` | | the square root of `variance` | `nil`, and `nil` of one | `:number` | kept |
| `slope` | | the least-squares slope of the points: a number `v` at place `i` is the point `[i, v]`, a reading `[x, y]` (or `{x, y}`) the point itself | `nil`, and `nil` of one point or when every `x` is equal | `:number` | dropped |
| `delta` | | the last reading minus the first | `nil` (`0` of one) | `:number` | kept |
| `first` | | the reading at the first place, of any kind, as it is | `nil` | the input's | kept |
| `last` | | the reading at the last place, of any kind, as it is | `nil` | the input's | kept |
| `box` | `whisker` (`:positive`, `1.5`) | `%{q1, median, q3, low, high, outliers}`: the box plot's summary (below); a step writes `q1` to `high` as five float columns and leaves the outliers to `outliers` (§4.10, §4.15) | `nil` | `:term` | kept |

- **A unit carries** where the value is of the reading's own kind: a min, a mean or a deviation of milliseconds is milliseconds. Where it is not, it is dropped: a count, the square of a unit, a rate per sample. A host drawing a sum still holds it to the quantity's additivity ([03 §10](03-units.md#quantities-additivity)): a sum of a quantity that does not add across or over time is the host's to refuse, not the statistic's.
- **Times of any kinds compare on one scale** (macaw_data#141): `min`, `max` and `extent` order times as instants, `Macaw.Data.Source.Order.instant/1`'s Unix microseconds (`Macaw.Data.Window.compare/2`, as a window's bounds are compared, 01 §2.4), so a `DateTime` of any zone, a `NaiveDateTime` and a `Date` (its midnight) order together. The answer is the reading itself, of its own kind, never its instant; of two readings at one instant the first is kept, as on any tie.
- **`first` and `last` are the readings at the ends** (macaw_data#309): the first and the last of the readings in their order, `nil`s dropped, of whatever kind each is (a number, a time, a category's string, a term), answered as it is, never converted. In `aggregate` or `bin` beside `min` and `max`, they give a bin's open and close, an OHLC candle's four values.
- **`box` is a box plot's summary** (macaw_data#309), a map with atom keys, of numbers:
  - `q1`, `median` and `q3` are `quantile`'s values at `p` `0.25`, `0.5` and `0.75`, by its interpolation, so the three agree with `quantile` to the bit;
  - the **fences** lie `whisker · IQR` beyond the box, the IQR `q3 − q1`: `q1 − whisker · IQR` and `q3 + whisker · IQR`, `whisker` `1.5` by default (Tukey's). A fence past a float's range bounds no reading, and an IQR past the range is read by halves, so a whisker below one reaches only as far as it says;
  - `low` and `high` are the least and the greatest readings within the fences, both inclusive, the whiskers' ends, `nil` when no reading is within them (a whisker small enough can leave none);
  - `outliers` are the readings beyond the fences, in the readings' order, `[]` when there are none.

  A `whisker` that is not a number above zero is the fault `{["whisker"], {:type, :positive}}` from `aggregate/4`, at the step's node from a step (§3.1), never a raise. A quartile past a float's range is the fault `:overflow`, as `quantile`'s.
- **A reading of the wrong kind is a fault,** never a raise (00 §5): each statistic declares what it reads (`reads/0`, §1.2): `count`, `distinct`, `first` and `last` anything; `min`, `max` and `extent` numbers, or times of any kinds (a number among times, or a time among numbers, is the fault); `slope` numbers or points; the rest numbers. `sum` of a string or `mean` of a time is `{["values"], {:reads, :number}}` from `aggregate/4`, and the step naming the aggregate refuses the column the same way (§3.1).
- **The streaming form** (§1.2) is given by `count`, `distinct`, `min`, `max`, `extent`, `sum`, `mean`, `variance`, `deviation`, `slope`, `delta`, `first` and `last`, `first`'s and `last`'s exact: the state is the reading at the end. `median`, `quantile` and `box` need every reading, so they give none. A streaming statistic's `reduce/2` **is** its streaming form folded over the readings, so the two agree exactly: the mean is a running sum over a count, and the variance, the deviation and the slope are Welford's one-pass updates, numerically stable and equal to visualize's two-pass values to within floating-point rounding.
- **A value beyond a float's range is a fault,** `:overflow`, never a raise (macaw_data#181): no float holds it, and the BEAM has no infinity. `sum`, `mean`, `median`, `quantile`, `box`, `variance`, `deviation`, `slope` and `delta` answer `{:error, :overflow}` (§1.2), `aggregate/4` `{["values"], :overflow}`, and a step naming them its fault at `field` (`fn` for `bin`) (§3.1). A step's own arithmetic answers alike: `bin`'s edges past the range at `field`, `window`'s bounds at `from` and `to`, and `spectrum` as §4.11 says. What a float holds is the BEAM's own answer.
- **The combining form** (§1.2) is given by `count`, `min`, `max`, `extent`, `sum`, `mean`, `first` and `last`: their states merge exactly. A floating-point sum is not associative, so a sum over chunks would change with the chunking; `sum` and `mean` therefore sum exactly (each float as the integer multiple of 2^-1074 it is), and every order and grouping of the same readings gives the same bits. The state sums each float's signed mantissa with its binary exponent's, exactly, and counts the sums in units of 2^-1074 once, when the value is read (macaw_data#41), so adding a float shifts no integer. `min` and `max` keep the first run's on a tie. `first` keeps the first run's reading, `last` the second's, unless that run has none, so the runs merge in chunk order (§1.4). `distinct`, `variance`, `deviation`, `slope` and `delta` give none: their merges would be inexact in floating point or would grow with the readings. `median`, `quantile` and `box` need every reading: a quantile is exact here, never a sketch's approximation, so a step reducing by one reads every reading at once.
- **spec/02 §4 still holds.** A statistic of a delivery's rows is the statistic of those rows: a quantile of a reduced or rolled-up delivery is not the quantile of the raw readings ("a p95 of p95s is not a p95"), so a percentile from raw rows stays in the source.

```test:operations-statistics-values
each statistic answers visualize's value on its fixtures, its empty value for no readings, and its output type; min, max and extent over times of mixed kinds compare by instant and answer the readings themselves, the first of two at one instant, the step agreeing with aggregate/4, grouped and chunked; the unit carries exactly for the keeping statistics; a reading of the wrong kind is a fault naming what the aggregate reads; a sum beyond a float's range is the fault :overflow from aggregate/4, the grouping steps, bin and Columns' sum and mean
```

```test:operations-statistics-combine
the combining form of count, min, max, extent, sum, mean, first and last merges two runs' states into the state of both, for every split; sum is exact, the same bits in any order, an integer of integers and the exact sum rounded once with a float; exactly those statistics give it
```

```test:operations-statistics-exact
for generated floats, normal, subnormal and near the largest, and integers, sum's value is the exact sum of their multiples of 2^-1074 rounded once, ties to even, the same bits an oracle summing those multiples gives; adding a float costs at most 5 reductions
```

```test:operations-statistics-first-last
first and last answer the readings at the first and the last place, nils dropped, of any kind as they are, nil of none, the input's output type and unit; their combining form over generated readings equals the whole input under every chunking, merged in chunk order, and aggregate and bin by first, last, min and max give a bin's open, close, low and high under every chunking of the table
```

```test:operations-statistics-box
box answers q1, median and q3 equal to quantile's at 0.25, 0.5 and 0.75, low and high the extreme readings within whisker IQRs of the box, and outliers exactly the readings beyond, in order, for generated readings and whiskers; nil of none, a :term keeping the unit; a malformed whisker is a fault at its key, never a raise, and a reach past a float's range bounds no reading
```

```test:operations-statistics-stream
the streaming form of every statistic that has one equals its reduce over every fixture, however the readings are chunked
```

### 5.1 The exact sum by group's native kernel {#operations-group-native}

**A grouping's exact sum runs in a native kernel where the kernels are loaded** (§1.7, macaw_data#38). `aggregate` with `sum`, `mean` or `count`, and `sum`, hand a chunk's view to `group_sum` when `field` is one int64 or float64 column and `by` is one dictionary column (its codes and their validity, read in place) or absent. The kernel reads every row once and answers each group in order of first appearance: its code (or `nil`, a missing key), its first row and count of rows in the view, its count of readings (values present), and its exact sum, the state `Macaw.Data.Exact` builds:
- **integers** summed as an integer, exactly (in 128 bits, past int64 as the bignum it is);
- **floats** as their signed mantissas summed by biased exponent, a subnormal's exponent `0`, `-0.0` the mantissa `0` at exponent `0`; `nil` while no float was added.

The step then builds each group's state (`sum`'s exact sum, `mean`'s with the count of readings, `count`'s count) and names it by its dictionary string, a group at a time, so the chunk's part equals the Elixir fold's term for term, and so does every merge and finish after it.
- **It hands the view back** (`:fallback`) where the Elixir path would raise: a code past the dictionary, or a value that is not a finite float. Any other aggregate, field form (`macaw.integral`, the union, a pair) or `by` (several columns, a column not a dictionary, a dictionary with booleans) is the Elixir path's.
- **Its cost:** the column is never decoded and the bitmaps are not expanded; a few nanoseconds a row (a run of one exponent adds to the sum it last found; another is found through a small hash table of the groups' exponents), then a few terms an entry of the answer, a group or one of its exponents' sums, at tens of nanoseconds each. A call over at most `Native.sync_rows/0` rows runs on a normal scheduler and answers there up to `Native.sync_entries/0` entries (2,048), within 1 ms; past that it answers `:dirty` before building a term, and the step makes the same call on a dirty CPU scheduler, as it does for a view past `sync_rows/0`.

```test:operations-group-native-identical
for generated int and float readings (subnormal, signed zeros, near the largest, past int64 summed) with nils, grouped by a dictionary column with missing keys, or not grouped, chunked several ways and viewed from an offset, the native groups equal the Elixir fold's term for term for sum, mean and count, the kernel answering every such view, and the steps' tables equal with and without the kernels; a code past the dictionary is handed back
```

```test:operations-group-native-bound
a call over sync_rows/0 rows, 8,192, answering sync_entries/0 entries, 2,048 (256 groups of 7 exponents each), takes under 1 ms on a normal scheduler; one entry fewer allowed answers :dirty; every row its own group, and a view past sync_rows, run on a dirty scheduler with the Elixir path's groups
```

## 6. In a stored function {#operations-sandbox}

A derived source's stored function (02 §6) reaches the registered operations through **one module, `Macaw.Data.Ops`**, and through nothing else:

| Function | Contract |
|---|---|
| `Ops.aggregate(values, name)`, `aggregate(values, name, options)` | the aggregate's value of `values`, `nil`s dropped: `{:ok, value}` or `{:error, faults}`, `Operations.aggregate/4`'s |
| `Ops.transform(rows, name)`, `transform(rows, name, options)` | the transform run over the rows: `{:ok, rows}`, its answer as rows, or `{:error, faults}`, `Operations.apply/4`'s |
| `Ops.aggregate!/2,3`, `Ops.transform!/2,3` | the value or the rows alone, raising `Macaw.Data.Error` in `format_error/1`'s words |
| `Ops.format_error(fault)` | a fault in words, `Operations.format_error/1`'s, read back from a stored function's spellings |

```elixir
fn %{hosts: rows} ->
  p95 = rows |> Enum.map(& &1.cpu) |> Macaw.Data.Ops.aggregate!("quantile", %{p: 0.95})

  rows
  |> Macaw.Data.Ops.transform!("filter", %{field: "cpu", test: :gte, value: p95})
  |> Macaw.Data.Ops.transform!("sort", %{field: "cpu", order: :descending})
end
```

**Both take their subject first**, so a pipe reads in order, and the name second. Called from a host's own code rather than a stored function, they use `macaw_data`'s own package (`Macaw.Data.Operations.registry/0`). **Options are the nodes a design writes**, the same keys and values, so a step moves between a design and a stored function unchanged; a transform's options name no `op`, since the name is the op, and one that does is `{[0, "op"], {:invalid_for, name}}`. They are read by spelling: an option key or enum value the checker doesn't know as an atom comes back as its string (02 §6.1), and the operation reads it as the same option. The checker's word table therefore doesn't grow with the registry, and a stored function makes no atom through one.

```test:operations-extreme-values
every registered step over number columns of extreme values answers a table or faults and never raises, its twin raising those faults; bin over an extent past a float's range is its fault and every bin a float holds is the BEAM's to the bit; each statistic and window's bounds past the range are faults at their keys; a spectrum past its bound is its fault at field, every or time
```

**A column's statistics need no rows** (macaw_data#107). A stored function may also call `Macaw.Data.Derived.Columns` (02 §2.2, §6.2), on the allowlist beside `Ops`. Its `count`, `sum`, `mean`, `min` and `max` mean what the aggregates of the same names mean (§5) over one column's readings, and they read the column's buffers, through the kernels where loaded (§1.7). An input is handed as a table only to a function whose source reads its inputs as columns (02 §8). `Ops` itself still takes values and rows: `Ops.aggregate(Columns.numbers(t, "cpu"), "quantile", %{p: 0.95})` reads one column and makes no row.

**Where a fault is placed** (macaw_data#139). A transform call runs a one-step pipeline, so its faults are that step's, as `apply/4` places them (§3.1). An aggregate call is no step, so its faults name no step index:

| Call | Fault | Path |
|---|---|---|
| `aggregate` | a name no registered aggregate has | `[]`: `{[], {:unknown, :aggregate, name}}`, `Operations.aggregate/4`'s, the name being the call's and no option's |
| `aggregate` | an option wrong, missing or not the aggregate's | `[key]`: `{["p"], :required}`, `{["q"], {:invalid_for, "quantile"}}` |
| `aggregate` | a reading the aggregate does not read, or values that are no list | `["values"]`: `{:reads, kind}`, `{:type, {:list, :term}}` |
| `transform` | a name no registered transform has, or options that name an `op` | `[0, "op"]`: `{:unknown, :transform, name}`, `{:invalid_for, name}` |
| `transform` | an option wrong, missing or not the transform's, or a reading its step cannot read | `[0, key]`: `{[0, "n"], :required}` |
| either | options that are no map | `["options"]`: `{:type, :map}` |

So `format_error/1` words an aggregate's fault by its key alone (`p: is required`), and a transform's as step 1's (`step 1, n: is required`). 0.10.0's rule that a fault naming an op is at `[0, "op"]` is about steps, so it is the transform's case. From a stored function the paths are the same and the reasons spelled (§6.1). A name is a literal the checker holds to the registry, so a name the registry lacks never runs there: the call is refused at its line, `{:unknown_operation, :aggregate | :transform, name}` (§6.1).

```test:operations-sandbox-paths
from host code an aggregate's faults are at [] for an unknown name, with options or without, at [key] for an option wrong, missing or unread, at ["values"] for a reading and for values that are no list, at ["options"] for options no map, worded by key alone; a transform's are at [0, "op"] for an unknown name and an op option by either spelling, at [0, key] for an option, worded as step 1; a stored function gets the same paths with the reasons spelled and matches one by its own words, and an unknown aggregate or transform name is refused at its line
```

```test:operations-sandbox-ops
Ops takes its subject first and the name second, so a pipe reads in order; called from host code it runs macaw_data's own package, rows in and rows out, {:ok, _} or {:error, faults}, its ! twins raising; a transform's options that name an op are a fault
```

### 6.1 The allowlist is generated {#operations-allowlist}

**`Macaw.Data.Ops` is on the allowlist (02 §6.2); the operations it reaches are the registry's**, never written by hand. Enabling a package is the only way to widen it: the engine's `packages:` (02 §8.4), `[]` by default, so a stored function reaches `macaw_data`'s own package alone unless its host enables another. The checker is given the registry (`Sandbox.check/2`'s `operations:`, `macaw_data`'s own package by default), and holds every call of `Ops`:

- **The name is a literal string.** An operation named by a variable, an expression, an interpolation or a capture (`&Macaw.Data.Ops.aggregate/2`) is `{:operation_name, :literal}` at its line. A name decides what code runs, so it is known when the function is checked. An atom literal that is not one of the checker's words reads as its string (02 §6.1), so `:mean` names `"mean"`.
- **The name is registered.** One the registry doesn't hold is `{:unknown_operation, :transform | :aggregate, name}`.
- **It needs nothing a derived source lacks.** A transform whose `needs/0` isn't empty is `{:needs, name, need}`, since a derived source has no frame, projection or text.
- **The call is compiled against the registry it was checked against.** It becomes `Ops.__run__(kind, registry, name, subject, options)`, and a `!` call its twin `Ops.__run__!(kind, …)` (macaw_data#160), with the registry escaped into the compiled code, so it runs exactly what was checked, with nothing read from the node's environment, and no module atom passes through the stored source. `__run__/5` and `__run__!/5` are on `Macaw.Data.Ops`'s excluded list (`:internal`), so a stored source that writes either is refused like any other unlisted call.
- **Before it is placed,** a source is checked with `operations: nil` (`Derived.new/1`, which knows no engine): its names need only be literals. `Derived.validate/2` takes `operations:` as it takes `functions:`, and the engine passes its registry, so a name its packages do not hold is a fault at define time. `Sandbox.compile/2` needs a registry and answers `{:error, [{nil, {:operations, :registry}}]}` without one.
- **The options and the readings are checked when the call runs, and a fault is a value** (00 §5). They may be built by the function, so a fault in them, or a reading the operation cannot read (§3.1), is `{:error, faults}`, which the function reads as it reads any answer. Its atoms are spelled as the function's literals are (02 §6.3), as `Macaw.Data.Derived.Columns`' reasons are, so `{:error, [{["p"], :required}]}` in the function matches what `aggregate(values, "quantile")` answers, and `Ops.format_error/1` words it. A `!` call raises `Macaw.Data.Error` with those words, which the runner reports as `:raised` (02 §6.4), as does a `{:ok, v} =` match on a fault.
- **Rows in, rows out** is the default for a derived function (02 §2.2): under `input: :columns` it reads tables through `Macaw.Data.Derived.Columns` instead, and hands `Ops` what it reads of them. `transform/2,3` reads its rows with `Table.from/2` and answers `Table.rows/1` of the result. The context a stored call runs with has no `now`, `frame` or `schema` (02 §2.3), so a `window` measures from its data's newest reading, and `latest` is the fault `{:needs, :schema}`: a function asks its input for `latest` instead (02 §2.2).

**The compile cache is keyed by the source and the registry's digest** (§2), so the same text compiled against another registry is compiled again. `Macaw.Data.Reduce` leaves the allowlist: `lttb` and `m4` are reached as transforms, so a stored function has one way to reduce. `Allowlist.modules/0` is then `Enum`, `Map`, `Keyword`, `String`, `Integer`, `Float`, `:math` and `Macaw.Data.Ops`.

```test:operations-sandbox-calls
a stored function calls a registered aggregate and transform by literal name and gets the same answer apply gives; a name that is not literal, not registered, or of a transform with needs is refused at its line; a bad option raises when a ! call runs; a test package's members are callable only when enabled
```

```test:operations-sandbox-faults
in a stored function, Ops.aggregate and Ops.transform answer {:ok, value} or {:error, faults} spelled as the function's literals are, which the function matches with its own words and Ops.format_error words; from host code the same answers, unspelled; non-map options and non-enumerable values are faults
```

```test:operations-sandbox-cache
the same source compiled against registries with different digests compiles twice, and against the same registry once; Reduce is no longer allowed and Ops is
```

### 6.2 The gates {#operations-gates}

The sandbox's gates (02 §6.5) grow with its reach:
- **The attack suite** adds attacks through an operation's name: a variable, an interpolated string, a name built at run time, a `nil` and a map read as the name, a pipe that puts the rows where the name goes, a captured operation, a module alias as the name, `__run__/5` written directly, an unregistered aggregate or transform, `Macaw.Data.Operations` called directly, and `Macaw.Data.Reduce`, no longer reachable. Each is refused by name at its line, and none makes an atom. A drawing transform's `{:needs, name, need}` is tested beside them, with a host package enabled.
- **The load suite** calls every operation of `macaw_data`'s package from a stored function, every `stack` offset and every statistic among them, over five thousand rows: each verdict is the same idle and with every scheduler saturated, and each is an answer within the runner's default bounds.

```test:operations-sandbox-attacks
every attack through an operation's name is refused at its line, and parsing them makes no atom
```

```test:operations-sandbox-load
every operation of macaw_data's package, called from a stored function over five thousand rows, answers within the default bounds, the same idle and saturated
```

### 6.3 From `Visualize.Data` {#operations-migration}

visualize's sandbox allows `Visualize.Data`. A stored function written against it moves to Macaw by this table, and the move is the adopter's (visualize#939):

| visualize | Macaw |
|---|---|
| `min/1,2`, `max/1,2`, `extent/1,2`, `sum/1,2`, `mean/1,2`, `median/1,2`, `variance/1,2`, `deviation/1,2`, `slope/1,2`, `delta/1,2` | `Ops.aggregate!(values, name)`, the accessor applied first (`Enum.map(rows, & &1.cpu)`) |
| `quantile(data, p)`, `quantile(data, p, accessor)` | `Ops.aggregate!(values, "quantile", %{p: p})` |
| `extent` as `{min, max}` | `[min, max]` |
| `lttb/2,3`, `m4/2,3` | `Ops.transform!(rows, "lttb", %{fields: [x, y], n: n})`, `"m4"` with `width` |
| `bin/1,2` | `Ops.transform!(rows, "bin", %{field: f, thresholds: t})` |
| `group/2` | `Enum.group_by/2` |
| `rollup/3` | `Enum.group_by/2` and `Map.new/2`, or `Ops.transform!(rows, "aggregate", %{field: f, fn: name, by: k})` |
| `sort/2,3` | `Enum.sort_by/2,3`, or `Ops.transform!(rows, "sort", …)` |
| `unique/1,2` | `Enum.uniq/1`, `Enum.uniq_by/2` |
| `cross/2,3` | `for x <- a, y <- b, do: …` |
| `range/2,3` | a range, `Enum.to_list(a..b//s)` |
| `ticks/3` | none: a scale's ticks are the drawer's (visualize) |

## 7. Budget reducers {#operations-reducers}

A budget's reducer (01 §2.4, `:budget`) is **any registered transform declaring `reduces/0`** (§1.1), by name: `lttb` (the default) and `m4` in `macaw_data`'s package, and any an enabled package adds. A request names one with its count (`reduce: {name, count}`, 01 §2.3, macaw_data#246); else `Macaw.Data.Source.Finish.finish/4` and `reduce/5` take `reduce:` (a name, by spelling); and `operations:` is the registry, `macaw_data`'s own package by default:

- each series and number field is reduced as 01 §2.4 says, by the reducer's node `%{fields: [x, y], <count>: c}`. Here `x` is the window field or the row's place, `<count>` is the option `reduces/0` names, and `c` is the request's count when it names one, else `max(min, div(budget, per · share))`, where `per` is the rows a unit keeps, `share` the series times the number fields, and `min` the least its option's type allows (`lttb`: 3; `m4`: 1); a request's count below `min` is `{[:reduce], {:least, min}}`;
- the union of the kept rows is returned whole, in their order, never more than the budget;
- **a `reduce:` naming no registered reducer** (unknown, or a transform without `reduces/0`) is the fault `{[:reduce], {:unknown, :reducer, name}}` of `finish/4` and `reduce/5`, which answer `{:ok, delivery}` or `{:error, faults}` (00 §5): the request is the caller's, as a request the schema cannot answer is. A number field's reading the reducer cannot place is `{[:rows, field], reason}`, the reducer's own fault (§3.1). `finish!/4` and `reduce!/5` raise.

```test:operations-reducers-named
a budget reduces by lttb by default, by m4 when named, and by a test reducer of an enabled package, by reduce: or by the request's reducer; an unknown name and a transform that does not reduce are each a fault naming it, and a number field holding a string is the reducer's fault at the field
```
