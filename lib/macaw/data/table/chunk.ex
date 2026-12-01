defmodule Macaw.Data.Table.Chunk do
  @moduledoc """
  One chunk of a `Macaw.Data.Table` (spec/01 §1.1.1): a run of rows of every column, each
  column packed by itself in the table's forms, Arrow's record batch. A chunk is immutable.

  - **Its logical id** (`id/1`, spec/01 §1.1.3) is where it sits, which never changes: a
    source's chunk `{source, resolution, slot}`, a chunk of a table built from rows its
    content digest, a step's output its input's id and the step key.
  - **Its content digest** (`digest/1`, spec/01 §1.1.2) is its contents' digest as a
    one-chunk table of its table's names and types, computed once, when the chunk is built
    from data that enters; reading it never hashes. A step's output has none until it is
    persisted or compared (`Macaw.Data.Table.compact/1`).
  - **Its version** (`version/1`) is its content digest, or a step's output's derivation
    digest: the kernel's digest of its inputs' versions and the step key, never of its
    contents. A cache keys a chunk's results by `{id, version, step key}`.

  A table holds its chunks with the run of each one's rows it reads
  (`Macaw.Data.Table.chunks/1`); a chunk itself is always whole.
  """

  alias Macaw.Data.Table.Bitmap
  alias Macaw.Data.Table.Column
  alias Macaw.Data.Table.Column.Append
  alias Macaw.Data.Table.Column.Splice
  alias Macaw.Data.Table.Delta
  alias Macaw.Data.Table.Digest
  alias Macaw.Data.Table.Indexes
  alias Macaw.Data.Source.Order
  alias Macaw.Data.Schema
  alias Macaw.Data.Table
  alias Macaw.Data.Table.Origin

  # Past this many kept runs, averaging fewer rows than it, a fixed-width column's runs
  # are gathered slot by slot rather than sliced and joined (`joined_runs/2`).
  @gathered_runs 16

  @enforce_keys [:size, :columns, :id, :digest, :derivation]
  defstruct [
    :size,
    :columns,
    :id,
    :digest,
    :derivation,
    :base_rows,
    base_digest: nil,
    header: [],
    delta: nil,
    read: nil,
    fetch: nil
  ]

  @typedoc """
  A chunk: its row count, each column's storage by name, its logical id, and its content
  digest or its derivation digest.
  """
  @opaque t :: %__MODULE__{
            size: non_neg_integer() | nil,
            columns: %{term() => Column.t()} | nil,
            id: term(),
            digest: String.t() | nil | :pending,
            derivation: String.t() | nil,
            base_rows: non_neg_integer(),
            base_digest: String.t() | nil,
            header: [{term(), atom()}],
            delta: Delta.t() | nil,
            read: %{columns: %{term() => Column.t()}, refs: tuple()} | nil,
            fetch: (-> %{term() => Column.t()}) | nil
          }

  @typedoc """
  A step output's columns: `{name, type, values}`, as `Macaw.Data.Table.new/2` takes, or
  `{name, type, column}` for a column the step wrote packed: an int64 or float64 number
  column, a UTC time column (spec/04 §1.4).
  """
  @type columns :: [{term(), atom(), [term()] | tuple()}]

  @doc """
  The number of rows the chunk holds, as read through its delta (spec/01 §1.1.4); `nil`
  while a cold chunk's predicate deletes are pending.
  """
  @spec size(t()) :: non_neg_integer() | nil
  def size(%__MODULE__{size: size}), do: size

  @doc "The chunk's columns, `{name, type}` in order."
  @spec header(t()) :: [{term(), atom()}]
  def header(%__MODULE__{header: header}), do: header

  @doc "Whether the chunk has a delta over its base (spec/01 §1.1.4)."
  @spec delta?(t()) :: boolean()
  def delta?(%__MODULE__{delta: delta}), do: delta != nil

  @doc """
  A cold chunk (spec/01 §1.1.4): its base held elsewhere, fetched by `fetch`, a function
  answering the base's columns by name, as `Macaw.Data.Table.chunks/1`'s chunks hold them.
  The chunk keeps its `header`, `id`, content `digest` and `size`; it is fetched only when
  it is read. `id` is the id `id/1` gave the chunk it stands for, so it is data.
  """
  @spec cold([{term(), atom()}], term(), String.t(), non_neg_integer(), (-> map())) :: t()
  def cold(header, id, digest, size, fetch) when is_function(fetch, 0) do
    %__MODULE__{
      size: size,
      columns: nil,
      id: id,
      digest: digest,
      derivation: nil,
      base_rows: size,
      base_digest: digest,
      header: header,
      fetch: fetch
    }
  end

  @doc """
  The chunk's logical id (spec/01 §1.1.3): where it sits, which never changes.
  """
  @spec id(t()) :: term()
  def id(%__MODULE__{id: id}), do: id

  @doc """
  The chunk's content digest: 64 lowercase hex characters, its contents' digest as a
  one-chunk table (spec/01 §1.1.2); `nil` for a step's output, until it is persisted or
  compared. Read, never computed here.
  """
  @spec digest(t()) :: String.t() | nil
  def digest(%__MODULE__{digest: digest}), do: digest

  @doc """
  The chunk's version: its content digest, else its derivation digest (spec/01 §1.1.3).
  A cache's key for the chunk's results is `{id(chunk), version(chunk), step key}`. `nil`
  while the digest is pending (spec/01 §1.1.4): it matches no key.
  """
  @spec version(t()) :: String.t() | nil
  def version(%__MODULE__{digest: :pending}), do: nil
  def version(%__MODULE__{digest: nil, derivation: derivation}), do: derivation
  def version(%__MODULE__{digest: digest}), do: digest

  @doc """
  The version of the chunk's base (spec/04 §1.5): its content digest before its delta,
  the version a cache held the base's parts under, and an inverse update starts from.
  The chunk's `version/1` when it has no delta; `nil` for a step's output, which has no
  delta.
  """
  @spec base_version(t()) :: String.t() | nil
  def base_version(%__MODULE__{delta: nil} = chunk), do: version(chunk)
  def base_version(%__MODULE__{base_digest: digest}), do: digest

  @doc """
  A per-row step's output chunk of `input` (spec/01 §1.1.3): `columns` packed, nothing
  hashed. Its id is `{id(input), step_key}`, and its version the kernel's digest of
  `{[version(input)], step_key}`. `{:error, faults}` as `Macaw.Data.Table.new/2` reports
  them for columns that are not a table's.
  """
  @spec derive(t(), term(), columns()) :: {:ok, t()} | {:error, [{list(), term()}, ...]}
  def derive(%__MODULE__{} = input, step_key, columns),
    do: output({input.id, step_key}, [input], step_key, columns)

  @doc """
  A global step's output chunk of `inputs`, in order (spec/01 §1.1.3): a sort, a merge of
  several chunks. Its id is `{:combined, digest}`, the kernel's digest of
  `{step_key, [{id, version}, …]}` over the inputs, and its version the kernel's digest of
  `{[version, …], step_key}`. Nothing of the contents is hashed.
  """
  @spec combine([t()], term(), columns()) :: {:ok, t()} | {:error, [{list(), term()}, ...]}
  def combine(inputs, step_key, columns) when is_list(inputs) do
    output(combined_id(inputs, step_key), inputs, step_key, columns)
  end

  defp combined_id(inputs, step_key),
    do: {:combined, Digest.term({step_key, Enum.map(inputs, &{&1.id, version(&1)})})}

  @doc """
  A global step's output chunk of rows gathered across `views` (spec/04 §1.4,
  macaw_data#326), named as `combine/3` names one over the views' chunks: `picks` are
  `{view, row}` in output order, the view its place in `views` and the row counted from
  its first, repeats allowed. Its columns are `header` (`{name, type}`), each packed from
  its values in `added` (a map from name to them, in output order) or else gathered from
  the views' storage of that name by copying its slots, nothing decoded: a run of picks
  lying end to end in one view copied as one slice, a text's bytes and offsets, a
  dictionary's codes moved into one dictionary of every view's strings. A column the views
  hold in different forms, or as a list of values, is read value by value and packed.
  `{:error, faults}` as `combine/3` reports an added column's.
  """
  @spec gather_views(
          [{t(), non_neg_integer(), non_neg_integer()}],
          [{non_neg_integer(), non_neg_integer()}],
          [{term(), atom()}],
          map(),
          term()
        ) :: {:ok, t()} | {:error, [{list(), term()}, ...]}
  def gather_views(views, picks, header, added, step_key) when is_list(views) do
    inputs = for {chunk, _first, _count} <- views, do: chunk
    size = length(picks)
    sources = List.to_tuple(views)

    {packed, faults} =
      Enum.reduce(header, {%{}, []}, fn {name, type}, {packed, faults} ->
        case added do
          %{^name => values} ->
            case Column.written(type, values, name, size) do
              {:ok, col} -> {Map.put(packed, name, col), faults}
              {:error, column_faults} -> {packed, column_faults ++ faults}
            end

          _gathered ->
            {Map.put(packed, name, gathered(sources, picks, name, type)), faults}
        end
      end)

    case faults do
      [] -> {:ok, built(combined_id(inputs, step_key), inputs, step_key, header, packed, size)}
      _ -> {:error, Enum.sort(faults)}
    end
  end

  # Column `name` at the picks: its storage's slots copied where every view holds it in
  # one packed form under `type`, else its values read and packed.
  defp gathered(sources, picks, name, type) do
    typed? =
      sources
      |> Tuple.to_list()
      |> Enum.all?(fn {chunk, _first, _count} ->
        List.keyfind(chunk.header, name, 0) == {name, type}
      end)

    storage =
      if typed? and picks != [] do
        sources
        |> Tuple.to_list()
        |> Enum.map(fn {chunk, first, count} -> {packed(chunk, name), first, count} end)
        |> List.to_tuple()
        |> Column.gather_across(picks)
      else
        :general
      end

    case storage do
      {:ok, col} ->
        col

      :general ->
        read =
          sources
          |> Tuple.to_list()
          |> Enum.map(fn {chunk, first, count} ->
            chunk |> values(name, first, count) |> List.to_tuple()
          end)
          |> List.to_tuple()

        values = Enum.map(picks, fn {v, i} -> elem(elem(read, v), i) end)
        {:ok, col} = Column.piece(type, values, name, 0)
        col
    end
  end

  defp built(id, inputs, step_key, header, packed, size) do
    %__MODULE__{
      size: size,
      columns: packed,
      id: id,
      digest: nil,
      derivation: Digest.term({Enum.map(inputs, &version/1), step_key}),
      base_rows: size,
      header: header
    }
  end

  defp output(id, inputs, step_key, columns) do
    size =
      case columns do
        [{_, _, values} | _] when is_list(values) -> length(values)
        [{_, type, column} | _] -> Column.written_rows(type, column) || 0
        _ -> 0
      end

    {packed, faults} =
      Enum.reduce(columns, {%{}, []}, fn {name, type, values}, {packed, faults} ->
        case Column.written(type, values, name, size) do
          {:ok, col} -> {Map.put(packed, name, col), faults}
          {:error, column_faults} -> {packed, column_faults ++ faults}
        end
      end)

    case faults do
      [] ->
        header = for {name, type, _values} <- columns, do: {name, type}
        {:ok, built(id, inputs, step_key, header, packed, size)}

      _ ->
        {:error, Enum.sort(faults)}
    end
  end

  # A chunk of `size` rows of the packed `columns`, under the table's `header` of
  # `{name, type}`s in order: hashed here, once. Its id is `id`, or its digest for `nil`.
  @doc false
  @spec build([{term(), atom()}], %{term() => Column.t()}, pos_integer(), term()) :: t()
  def build(header, columns, size, id \\ nil) do
    segments = for {name, _type} <- header, do: [fn -> {columns[name], size} end]
    built(header, columns, size, id, Digest.digest(header, size, segments))
  end

  defp built(header, columns, size, id, digest) do
    %__MODULE__{
      size: size,
      columns: columns,
      id: id || digest,
      digest: digest,
      derivation: nil,
      base_rows: size,
      base_digest: digest,
      header: header
    }
  end

  # A chunk of `rows` (maps keyed by column name), packed under `header` and hashed:
  # data entering, or an open chunk written again (spec/01 §1.1.4). `{:ok, chunk}` or the
  # packing's faults.
  @doc false
  @spec of_rows([{term(), atom()}], [map()], term()) :: {:ok, t()} | {:error, list()}
  def of_rows(header, rows, id) do
    case pack(header, rows) do
      {:ok, columns} -> {:ok, build(header, columns, length(rows), id)}
      {:error, faults} -> {:error, faults}
    end
  end

  # The chunk written again from row `at` (macaw_data#204): its first `at` rows kept as
  # they lie, `rows` after them, the same id, hashed once more. `rows` are packed by
  # themselves and each column joined after the kept rows' (`Column.Append`), so the kept
  # rows are neither read nor packed again; at `at` = its size the rows are appended. `{:ok,
  # chunk}` only where every join is exactly what packing all the rows gives, so the chunk
  # is the one `of_rows/3` builds of its kept rows and then `rows`; `:repack` for any
  # other, and for a chunk not packed from its own rows here (a delta, a cold base, a
  # step's output). `packed`, where given, is `rows` already packed as `of_rows/3` packs
  # them.
  @doc false
  @spec written_from(t(), non_neg_integer(), [map()], %{term() => Column.t()} | nil) ::
          {:ok, t()} | :repack
  def written_from(chunk, at, rows, packed \\ nil)

  def written_from(
        %__MODULE__{delta: nil, fetch: nil, derivation: nil, digest: d, size: size} = chunk,
        at,
        rows,
        packed
      )
      when is_binary(d) and is_integer(at) and at >= 0 and at <= size do
    m = length(rows)

    with {:ok, added} <- if(packed, do: {:ok, packed}, else: pack(chunk.header, rows)),
         {:ok, columns} <- joined(chunk, at, added, m) do
      {:ok, build(chunk.header, columns, at + m, chunk.id)}
    else
      _repack -> :repack
    end
  end

  def written_from(%__MODULE__{}, _at, _rows, _packed), do: :repack

  @doc false
  # `rows` appended after the chunk's held rows, as `written_from/4` at its size writes
  # them (macaw_data#377), and the digest's stream contexts carried on over them: with
  # `contexts`, those the chunk's own digest was finished from (`Digest.hashing/3`), only
  # the appended rows are hashed; with `nil`, every row is, once. `{:ok, chunk, contexts}`,
  # the chunk the one `written_from/4` builds; `:repack` where it repacks.
  @spec appended(t(), [map()], %{term() => Column.t()} | nil, Digest.contexts() | nil) ::
          {:ok, t(), Digest.contexts()} | :repack
  def appended(
        %__MODULE__{delta: nil, fetch: nil, derivation: nil, digest: d, size: size} = chunk,
        rows,
        packed,
        contexts
      )
      when is_binary(d) do
    m = length(rows)

    with {:ok, added} <- if(packed, do: {:ok, packed}, else: pack(chunk.header, rows)),
         {:ok, columns} <- joined(chunk, size, added, m) do
      {digest, contexts} =
        case contexts do
          nil ->
            Digest.hashing(chunk.header, size + m, segments(chunk.header, columns, size + m))

          contexts ->
            Digest.extended(chunk.header, size + m, contexts, segments(chunk.header, added, m))
        end

      {:ok, built(chunk.header, columns, size + m, chunk.id, digest), contexts}
    else
      _repack -> :repack
    end
  end

  def appended(%__MODULE__{}, _rows, _packed, _contexts), do: :repack

  @doc false
  # The chunk without its rows at `gone` (macaw_data#342), every withdrawal of a drain
  # cut at once: each column's kept slots gathered as they lie, nothing decoded, the same
  # id, hashed once. Each gather is taken to exactly what packing the rows left gives, so
  # the chunk is the one `of_rows/3` builds of them (macaw_data#362): int64 always;
  # float64, date and a bool category while a value is left present; text always (what
  # is left of valid UTF-8 is valid), and binary, which is text once every string left
  # is valid UTF-8; UTC, naive and zoned times, their precision the one every value left
  # shares, else a byte a slot, a zoned column's zones renumbered in the order the kept
  # values first appear and UTC once only UTC is left, and a column of no time left the
  # UTC one packing gives; a dictionary, its codes renumbered so and its strings those
  # they name, its booleans kept while one is left; a `:term` column's terms renumbered so; a
  # point's coordinates as a number column's while each is int64, or float64 with a value
  # left; and a list, whose values are as given, packed again as they lie. `:repack` for
  # a column that is none of those, for no row left, and for a chunk not packed from its
  # own rows here (`written_from/4`).
  @spec without_rows(t(), [non_neg_integer()]) :: {:ok, t()} | :repack
  def without_rows(
        %__MODULE__{delta: nil, fetch: nil, derivation: nil, digest: d, size: size} = chunk,
        gone
      )
      when is_binary(d) do
    case kept_runs(gone |> Enum.uniq() |> Enum.sort(), size) do
      {[], 0} -> :repack
      {runs, n} -> kept_chunk(chunk, runs, n, chunk.id)
    end
  end

  def without_rows(%__MODULE__{}, _gone), do: :repack

  @doc false
  # The `count` rows from `first` of packed `columns`, each column cut where it lies as
  # `without_rows/2` cuts a run, so exactly what packing those rows alone gives
  # (macaw_data#380): `{:ok, columns}`, or `:repack` where a form's cut repacks.
  @spec run_columns([{term(), atom()}], %{term() => Column.t()}, non_neg_integer(), pos_integer()) ::
          {:ok, %{term() => Column.t()}} | :repack
  def run_columns(header, columns, first, count) when count > 0,
    do: kept_columns(header, columns, [{first, count}])

  @doc false
  # The chunk's `count` rows from `first` as a chunk of their own (macaw_data#381): a
  # view a trim left of it made whole, each column's run cut where it lies as
  # `without_rows/2` cuts it, nothing decoded, hashed once, its id `id` (its digest for
  # `nil`). `:repack` where `without_rows/2` repacks, and for no row.
  @spec cut(t(), non_neg_integer(), pos_integer(), term()) :: {:ok, t()} | :repack
  def cut(
        %__MODULE__{delta: nil, fetch: nil, derivation: nil, digest: d, size: size} = chunk,
        first,
        count,
        id
      )
      when is_binary(d) and is_integer(first) and first >= 0 and is_integer(count) and
             count > 0 and first + count <= size,
      do: kept_chunk(chunk, [{first, count}], count, id)

  def cut(%__MODULE__{}, _first, _count, _id), do: :repack

  defp kept_chunk(chunk, runs, n, id) do
    case kept_columns(chunk.header, chunk.columns, runs) do
      {:ok, columns} -> {:ok, build(chunk.header, columns, n, id)}
      :repack -> :repack
    end
  end

  @doc false
  # The chunk with late `rows` placed as side rows of its delta (macaw_data#356): its base
  # neither read, sorted nor packed again. `placements` are `{at, row}`, `at` the row's
  # place in the chunk as read now (every row before it in the window field's order, the
  # row there after it), ascending, the rows in the order they read once placed; a delta
  # it holds already is side rows alone. The rows are packed by themselves and spliced
  # into each column as read where they go (`Column.Splice`), so the chunk as read is the
  # one packing every row in order gives, hashed once, and its delta reads as it does
  # (`Delta.read/2`, the window field `window`). `{:ok, chunk}` only where every splice is
  # exactly that packing: int64, float64, date, text and binary of one form; UTC and naive
  # where every present value shares a precision; a dictionary with no booleans beside it,
  # and a `:term` column's terms, their codes renumbered in first-appearance order. `:repack` for
  # any other column, and for a chunk not packed from its own rows here (`written_from/4`).
  @spec placed(t(), term(), [{non_neg_integer(), map()}, ...]) :: {:ok, t()} | :repack
  def placed(
        %__MODULE__{fetch: nil, derivation: nil, digest: d, size: size} = chunk,
        window,
        [_ | _] = placements
      )
      when is_binary(d) do
    with {:ok, sides, side} <- sides(chunk),
         rows = Enum.map(placements, &elem(&1, 1)),
         {:ok, packed} <- pack(chunk.header, rows),
         {:ok, columns} <- spliced(chunk.header, as_read(chunk), packed, placements, size) do
      m = length(rows)
      delta = %Delta{window: window, side: side ++ rows}
      refs = moved_sides(sides, placements, length(side))
      state = %{chunk | delta: delta, base_digest: base_version(chunk)}
      digest = Digest.digest(chunk.header, size + m, segments(chunk.header, columns, size + m))

      {:ok,
       %{state | size: size + m, digest: digest, read: %{columns: columns, refs: {:sides, refs}}}}
    else
      _repack -> :repack
    end
  end

  def placed(%__MODULE__{}, _window, _placements), do: :repack

  defp segments(header, columns, size),
    do: for({name, _type} <- header, do: [fn -> {columns[name], size} end])

  # The side rows a chunk's delta holds, each `{at, j}` where it reads, ascending, and the
  # rows: none with no delta; `:repack` for a delta that deletes or replaces base rows.
  defp sides(%__MODULE__{delta: nil}), do: {:ok, [], []}

  defp sides(%__MODULE__{delta: %Delta{deleted: deleted, predicates: [], side: side}} = chunk) do
    case {MapSet.size(deleted), chunk.read} do
      {0, %{refs: {:sides, at}}} -> {:ok, at, side}
      {0, %{refs: _tuple}} -> {:ok, read_sides(refs(chunk)), side}
      _other -> :repack
    end
  end

  defp sides(%__MODULE__{}), do: :repack

  defp read_sides(refs), do: for({{:side, j}, at} <- Enum.with_index(refs), do: {at, j})

  # Where each row of the chunk as read is held, in order (`ref/2`): a read view's refs,
  # or its side rows' places among the base's rows.
  defp refs(%__MODULE__{read: %{refs: {:sides, sides}}, size: size}),
    do: expanded(sides, 0, 0, size)

  defp refs(%__MODULE__{read: %{refs: refs}}), do: Tuple.to_list(refs)

  defp expanded(_sides, at, _base, size) when at == size, do: []

  defp expanded([{at, j} | sides], at, base, size),
    do: [{:side, j} | expanded(sides, at + 1, base, size)]

  defp expanded(sides, at, base, size),
    do: [{:base, base} | expanded(sides, at + 1, base + 1, size)]

  # Row `i` of the chunk as read among its side rows' places: a side row, or the base row
  # with as many before it as side rows read before `i`.
  defp side_ref([{i, j} | _sides], i, _before), do: {:side, j}
  defp side_ref([{at, _j} | sides], i, before) when at < i, do: side_ref(sides, i, before + 1)
  defp side_ref(_sides, i, before), do: {:base, i - before}

  # The side rows' places once `placements` are made, ascending: a held side row moved past
  # every row placed at or before it, the `i`th placed row at its place and the `i` before
  # it, numbered from `k`, the side rows held.
  defp moved_sides(held, placements, k) do
    placed =
      placements
      |> Enum.with_index()
      |> Enum.map(fn {{at, _row}, i} -> {at + i, k + i} end)

    moved = moved(held, Enum.map(placements, &elem(&1, 0)), 0)
    :lists.merge(moved, placed)
  end

  defp moved([], _ats, _n), do: []

  defp moved([{p, _j} | _held] = all, [at | ats], n) when at <= p,
    do: moved(all, ats, n + 1)

  defp moved([{p, j} | held], ats, n), do: [{p + n, j} | moved(held, ats, n)]

  # Every column with the placed rows' packed pieces spliced in where they go.
  defp spliced(header, view, packed, placements, size) do
    runs = runs(placements, 0, [])

    Enum.reduce_while(header, {:ok, %{}}, fn {name, _type}, {:ok, columns} ->
      column = Map.fetch!(view, name)
      piece = Map.fetch!(packed, name)

      pieces =
        Enum.flat_map(runs, fn {from, to, first, n} ->
          held = if to > from, do: [{Column.slice(column, from, to - from), to - from}], else: []
          held ++ [{Column.slice(piece, first, n), n}]
        end)

      last = runs |> List.last() |> elem(1)

      pieces =
        if size > last,
          do: pieces ++ [{Column.slice(column, last, size - last), size - last}],
          else: pieces

      case Splice.splice(pieces) do
        {:ok, joined} -> {:cont, {:ok, Map.put(columns, name, joined)}}
        :repack -> {:halt, :repack}
      end
    end)
  end

  # The placements as runs: `{from, to, first, n}`, the held rows from `from` to `to` and
  # then the `n` placed rows from the `first`.
  defp runs([], _first, acc), do: Enum.reverse(acc)

  defp runs([{at, _row} | rest], first, acc) do
    {same, rest} = Enum.split_while(rest, &(elem(&1, 0) == at))

    from =
      case acc do
        [{_from, to, _first, _n} | _] -> to
        [] -> 0
      end

    n = length(same) + 1
    runs(rest, first + n, [{from, at, first, n} | acc])
  end

  # The runs of slots `0..size - 1` left without the ascending `gone`, each `{first, n}`
  # with `n > 0`, and how many slots they hold: found from `gone` alone.
  defp kept_runs(gone, size) do
    {runs, from} =
      Enum.reduce(gone, {[], 0}, fn i, {runs, from} ->
        if i > from, do: {[{from, i - from} | runs], i + 1}, else: {runs, i + 1}
      end)

    runs = if size > from, do: [{from, size - from} | runs], else: runs
    runs = Enum.reverse(runs)
    {runs, Enum.reduce(runs, 0, fn {_first, n}, sum -> sum + n end)}
  end

  # Every column of `header` kept at `runs`, or `:repack` at the first that can't be.
  defp kept_columns(header, columns, runs) do
    Enum.reduce_while(header, {:ok, %{}}, fn {name, type}, {:ok, kept} ->
      case kept(Map.fetch!(columns, name), runs, type) do
        {:ok, column} -> {:cont, {:ok, Map.put(kept, name, Column.owned(column))}}
        :repack -> {:halt, :repack}
      end
    end)
  end

  # A fixed-width column's runs sliced and joined as they lie, as a single cut was
  # (macaw_data#324); any other gathered from the kept slots.
  defp kept({form, _, _, precision} = column, runs, _type)
       when form in [:utc, :naive] and is_binary(precision),
       do: {:ok, column |> Column.gather(slots(runs)) |> Splice.packed_time()}

  defp kept({:zoned, _, _, _, _, _} = column, runs, _type),
    do: {:ok, column |> Column.gather(slots(runs)) |> Splice.packed_time()}

  defp kept({form, _, _, precision} = column, runs, _type)
       when form in [:utc, :naive] and is_integer(precision),
       do: column |> joined_runs(runs) |> present(kept_count(runs))

  defp kept({:binary, _, _, _} = column, runs, _type),
    do: {:ok, column |> Column.gather_runs(runs) |> Splice.packed_strings()}

  defp kept({:dictionary, _, _, _, {_, _}} = column, runs, _type),
    do: column |> Column.gather(slots(runs)) |> Splice.renumbered()

  defp kept({:terms, _, _, _} = column, runs, _type),
    do: column |> Column.gather(slots(runs)) |> Splice.renumbered()

  defp kept({:point, xs, ys, validity}, runs, _type) do
    with {:ok, x} <- kept_coordinate(xs, runs),
         {:ok, y} <- kept_coordinate(ys, runs) do
      {:ok, {:point, x, y, Bitmap.take(validity, slots(runs), nil)}}
    end
  end

  defp kept({:list, _} = column, runs, type) do
    {:list, values} = Column.gather(column, slots(runs))

    case Column.pack(type, values, nil) do
      {:ok, packed} -> {:ok, packed}
      {:error, _faults} -> :repack
    end
  end

  defp kept(column, runs, _type), do: kept(column, runs)

  # A point's coordinate as its own number column packs: int64 always, float64 while a
  # value is left.
  defp kept_coordinate({form, _, _} = column, runs) when form in [:int64, :float64],
    do: kept(column, runs)

  defp kept_coordinate(_column, _runs), do: :repack

  defp kept({:int64, _, _} = column, runs) do
    case joined_runs(column, runs) do
      {:ok, _column} = kept -> kept
      :general -> :repack
    end
  end

  defp kept({form, _, _} = column, runs) when form in [:float64, :date],
    do: column |> joined_runs(runs) |> present(kept_count(runs))

  defp kept({:bool, _, _} = column, runs),
    do: {:ok, Column.gather(column, slots(runs))} |> present(kept_count(runs))

  # Integers and floats: integral while both are left, else the one form left, an
  # integer's slot written as its int64 (macaw_data#362).
  defp kept({:integral, _, _, _} = column, runs) do
    {:integral, data, validity, integral} = Column.gather(column, slots(runs))
    n = div(byte_size(data), 8)

    case {present?(validity), ints?(validity, integral, n), floats?(validity, integral, n)} do
      {false, _ints, _floats} -> {:ok, {:int64, <<0::size(n * 64)>>, validity}}
      {true, true, true} -> {:ok, {:integral, data, validity, integral}}
      {true, false, true} -> {:ok, {:float64, data, validity}}
      {true, true, false} -> {:ok, {:int64, as_int64(data, validity, 0), validity}}
    end
  end

  defp kept({:text, _, _, _} = column, [{first, n}]), do: {:ok, Column.cut(column, first, n)}
  defp kept({:text, _, _, _} = column, runs), do: {:ok, Column.gather_runs(column, runs)}

  defp kept({:dictionary, _, _, _, nil} = column, runs),
    do: column |> Column.gather(slots(runs)) |> Splice.renumbered()

  defp kept(_column, _runs), do: :repack

  defp joined_runs(column, [{first, n}]), do: {:ok, Column.slice(column, first, n)}

  # Many short runs are gathered slot by slot, each buffer copied a run at a time and each
  # bitmap's bits read once (`Column.gather/2`), rather than sliced and joined a run at a
  # time, which builds a piece and a bitmap a run (macaw_data#376); either is the same
  # column.
  defp joined_runs(column, runs) do
    count = length(runs)

    if count > @gathered_runs and kept_count(runs) < @gathered_runs * count,
      do: {:ok, Column.gather(column, slots(runs))},
      else: Column.concat(for {first, n} <- runs, do: {Column.slice(column, first, n), n})
  end

  defp slots(runs), do: Enum.flat_map(runs, fn {first, n} -> first..(first + n - 1)//1 end)

  # A column with a value left as it is; with none, what packing no value of its type
  # gives (macaw_data#362): no number is int64, no time UTC of precision 6 and no category
  # an empty dictionary, each slot zeros.
  defp present({:ok, {form, _data, validity}} = kept, n) do
    cond do
      present?(validity) -> kept
      form == :float64 -> {:ok, {:int64, <<0::size(n * 64)>>, validity}}
      form == :date -> {:ok, {:utc, <<0::size(n * 64)>>, validity, 6}}
      form == :bool -> {:ok, {:dictionary, <<0::size(n * 32)>>, validity, {<<0::32>>, <<>>}, nil}}
    end
  end

  defp present({:ok, {_form, _us, validity, _precision} = kept}, _n),
    do: {:ok, if(present?(validity), do: kept, else: Splice.packed_time(kept))}

  defp present(_general, _n), do: :repack

  defp kept_count(runs), do: Enum.reduce(runs, 0, fn {_first, n}, sum -> sum + n end)

  defp ints?(validity, integral, n),
    do: Enum.any?(0..(n - 1)//1, &(Bitmap.at(validity, &1) == 1 and Bitmap.at(integral, &1) == 1))

  defp floats?(validity, integral, n),
    do: Enum.any?(0..(n - 1)//1, &(Bitmap.at(validity, &1) == 1 and Bitmap.at(integral, &1) == 0))

  # An integral column's floats, every present one whole, as int64 slots; a missing one 0.
  defp as_int64(<<>>, _validity, _i), do: <<>>

  defp as_int64(<<f::float-little-64, rest::binary>>, validity, i) do
    v = if Bitmap.at(validity, i) == 1, do: trunc(f), else: 0
    <<v::signed-little-64, as_int64(rest, validity, i + 1)::binary>>
  end

  # Whether a bitmap has a bit set: its padding bits are 0.
  defp present?(validity), do: validity != <<0::size(bit_size(validity))>>

  @doc false
  # Where row `i` of the chunk as read is held: `{:base, i}` with no delta, else as its
  # read view says. A cold chunk is fetched for it.
  @spec ref(t(), non_neg_integer()) :: {:base | :side, non_neg_integer()}
  def ref(%__MODULE__{delta: nil, fetch: nil}, i), do: {:base, i}
  def ref(%__MODULE__{read: %{refs: {:sides, sides}}}, i), do: side_ref(sides, i, 0)
  def ref(%__MODULE__{read: %{refs: refs}}, i), do: elem(refs, i)
  def ref(%__MODULE__{} = chunk, i), do: chunk |> read() |> Enum.at(i) |> elem(1)

  # Nothing kept: the rows are the whole chunk, as packed.
  defp joined(_chunk, 0, added, _m), do: {:ok, added}

  defp joined(chunk, at, added, m) do
    Enum.reduce_while(chunk.header, {:ok, %{}}, fn {name, _type}, {:ok, columns} ->
      kept =
        if at == chunk.size, do: chunk.columns[name], else: Append.head(chunk.columns[name], at)

      case Append.append({kept, at}, {added[name], m}) do
        {:ok, column} -> {:cont, {:ok, Map.put(columns, name, column)}}
        :repack -> {:halt, :repack}
      end
    end)
  end

  # The run of `count` rows from `first`, as row maps keyed by column name, as read: each
  # column of the run decoded once (macaw_data#204, the rows a late insertion moves).
  @doc false
  @spec rows(t(), non_neg_integer(), non_neg_integer()) :: [map()]
  def rows(%__MODULE__{}, _first, 0), do: []

  def rows(%__MODULE__{header: header} = chunk, first, count) do
    names = for {name, _type} <- header, do: name

    case names do
      [] ->
        List.duplicate(%{}, count)

      _ ->
        names
        |> Enum.map(&values(chunk, &1, first, count))
        |> Enum.zip_with(&Map.new(Enum.zip(names, &1)))
    end
  end

  defp pack(header, rows) do
    Enum.reduce(header, {:ok, %{}}, fn {name, type}, acc ->
      case {acc, Column.piece(type, Enum.map(rows, &Map.get(&1, name)), name, 0)} do
        {{:ok, packed}, {:ok, col}} -> {:ok, Map.put(packed, name, col)}
        {{:ok, _packed}, {:error, faults}} -> {:error, faults}
        {{:error, faults}, {:error, more}} -> {:error, faults ++ more}
        {{:error, faults}, {:ok, _col}} -> {:error, faults}
      end
    end)
  end

  # -- the delta (spec/01 §1.1.4) --------------------------------------------------------

  @doc false
  # The chunk as read, a row map each with where it is held: `{:base, i}` or `{:side, j}`.
  # A cold chunk is fetched for it.
  @spec read(t()) :: [{map(), {:base | :side, non_neg_integer()}}]
  def read(%__MODULE__{read: %{columns: columns}} = chunk) do
    names = for {name, _type} <- chunk.header, do: name
    refs = refs(chunk)
    n = length(refs)

    rows =
      case names do
        [] ->
          List.duplicate(%{}, n)

        _ ->
          names
          |> Enum.map(&Column.values(Map.fetch!(columns, &1), n))
          |> Enum.zip_with(&Map.new(Enum.zip(names, &1)))
      end

    Enum.zip(rows, refs)
  end

  def read(%__MODULE__{} = chunk), do: read_base(chunk)

  # The chunk as read, from its base and its delta: done once per state, when the state
  # is made, and for a cold chunk's change that reads it.
  defp read_base(%__MODULE__{} = chunk) do
    base = base(chunk)
    names = for {name, _type} <- chunk.header, do: name
    n = chunk.base_rows

    rows =
      case names do
        [] ->
          List.duplicate(%{}, n)

        _ ->
          names
          |> Enum.map(&Column.values(Map.fetch!(base, &1), n))
          |> Enum.zip_with(&Map.new(Enum.zip(names, &1)))
      end

    Delta.read(chunk.delta, rows)
  end

  @doc false
  # The chunk with `delta` over its base, its size and digest as read: computed now for a
  # chunk in memory, pending for a cold one whose predicates need a read. `nil` for no
  # delta writes the chunk as read into a base of its own.
  @spec with_delta(t(), Delta.t()) :: t()
  def with_delta(%__MODULE__{fetch: fetch} = chunk, delta) when fetch != nil do
    size =
      if delta.predicates == [],
        do: chunk.base_rows - MapSet.size(delta.deleted) + length(delta.side),
        else: nil

    %{chunk | delta: delta, digest: :pending, size: size}
  end

  def with_delta(%__MODULE__{} = chunk, delta) do
    state = %{chunk | delta: delta, read: nil, base_digest: base_version(chunk)}

    with :read <- deleted_only(state, delta),
         :read <- gathered(state, delta) do
      {rows, refs} = state |> read_base() |> Enum.unzip()
      {:ok, read} = pack(chunk.header, rows)
      read_as(state, read, refs)
    else
      {:ok, read, refs} -> read_as(state, read, refs)
    end
  end

  # A delta read without decoding the base (macaw_data#376): each predicate's rows found by
  # bisection over the base's window column, in its order (its identities, where it
  # names some, read from those rows' identity columns alone); the deleted and matched
  # rows taken out by gathering the kept runs where they lie (`kept_columns/3`); the side
  # rows, packed and sorted stably by the window field, spliced in after every kept row
  # not later than each (`spliced/5`), as `Delta.read/2` merges them, base rows first among
  # equal values. `{:ok, columns, refs}` exactly where that is what packing the rows as
  # read gives; `:read` for a base whose window column has no position to search or a row
  # with none, a side row with none, a column the gather or the splice can't keep exact,
  # and no base row left.
  defp gathered(state, %Delta{window: window} = delta) when window != nil do
    base = base(state)
    n = state.base_rows

    with true <- List.keymember?(state.header, window, 0),
         column = Map.fetch!(base, window),
         probe when probe != nil <- position_probe(column),
         true <- Bitmap.all?(Column.validity(column), n),
         {:ok, matched} <- matched(state, base, probe, n, delta),
         gone = (MapSet.to_list(delta.deleted) ++ matched) |> Enum.sort() |> Enum.dedup(),
         {[_ | _] = runs, kept} <- kept_runs(gone, n),
         {:ok, columns} <- kept_columns(state.header, base, runs) do
      bases = for i <- slots(runs), do: {:base, i}
      sided(state, delta, columns, bases, kept)
    else
      _read -> :read
    end
  end

  defp gathered(_state, _delta), do: :read

  @doc false
  # The rows of a chunk packed from its own rows that a range predicate takes out
  # (spec/01 §4.2's scope, macaw_data#379), their indexes ascending: found by bisection
  # over its window column, `window`, in its order, as a settled chunk's delta finds
  # them (`gathered/2`). `:read` for a chunk with a delta or a cold base, a window column
  # with no position to search or a row with none.
  @spec range_rows(t(), map(), term()) :: {:ok, [non_neg_integer()]} | :read
  def range_rows(%__MODULE__{delta: nil, fetch: nil, size: n} = chunk, predicate, window)
      when window != nil do
    with true <- List.keymember?(chunk.header, window, 0),
         column = Map.fetch!(chunk.columns, window),
         probe when probe != nil <- position_probe(column),
         true <- Bitmap.all?(Column.validity(column), n),
         {:ok, matched} <-
           matched(chunk, chunk.columns, probe, n, %Delta{predicates: [predicate]}) do
      {:ok, Enum.sort(matched)}
    else
      _read -> :read
    end
  end

  def range_rows(%__MODULE__{}, _predicate, _window), do: :read

  defp sided(_state, %Delta{side: []}, columns, bases, _kept), do: {:ok, columns, bases}

  defp sided(state, %Delta{side: side, window: window}, columns, bases, kept) do
    keyed =
      for {row, j} <- Enum.with_index(side), do: {Origin.position(Table.get(row, window)), j, row}

    with true <- Enum.all?(keyed, fn {p, _j, _row} -> is_number(p) end),
         sorted = Enum.sort_by(keyed, &elem(&1, 0)),
         {:ok, packed} <- pack(state.header, Enum.map(sorted, &elem(&1, 2))),
         probe when probe != nil <- position_probe(Map.fetch!(columns, window)),
         placements = for({p, _j, row} <- sorted, do: {first_after(probe, p, 0, kept), row}),
         {:ok, spliced} <- spliced(state.header, columns, packed, placements, kept) do
      places = Enum.zip_with(placements, sorted, fn {at, _row}, {_p, j, _r} -> {at, j} end)
      {:ok, spliced, merged_refs(bases, places, 0)}
    else
      _read -> :read
    end
  end

  # The base refs with each side row's `{:side, j}` placed before the kept row at its
  # place `at` (a place counted among the kept rows), in order.
  defp merged_refs(bases, [], _i), do: bases
  defp merged_refs([], places, _i), do: for({_at, j} <- places, do: {:side, j})

  defp merged_refs([b | bases] = all, [{at, j} | places] = ps, i) do
    if at <= i,
      do: [{:side, j} | merged_refs(all, places, i)],
      else: [b | merged_refs(bases, ps, i + 1)]
  end

  # The base rows the delta's predicates match (spec/01 §4.2's scope), their indexes in
  # any order: a predicate's range is a run of the base, in the window field's order,
  # found by bisection; one naming identities keeps those of the run whose identity it
  # names.
  defp matched(state, base, probe, n, %Delta{predicates: predicates}) do
    Enum.reduce_while(predicates, {:ok, []}, fn predicate, {:ok, acc} ->
      case range(predicate, probe, n) do
        {lo, hi} -> {:cont, {:ok, named(state, base, predicate, lo, hi) ++ acc}}
        :read -> {:halt, :read}
      end
    end)
  end

  defp range(%{from: nil, to: nil}, _probe, n), do: {0, n}

  defp range(%{from: from, to: to}, probe, n) do
    with {:ok, lo} <- bound(from, probe, n, 0),
         {:ok, hi} <- bound(to, probe, n, n) do
      {lo, max(lo, hi)}
    else
      _read -> :read
    end
  end

  defp bound(nil, _probe, _n, open), do: {:ok, open}

  defp bound(value, probe, n, _open) do
    case Origin.position(value) do
      p when is_number(p) -> {:ok, first_at_least(probe, p, 0, n)}
      _none -> :read
    end
  end

  defp named(_state, _base, %{identities: nil}, lo, hi), do: Enum.to_list(lo..(hi - 1)//1)

  defp named(state, base, %{identities: ids, schema: schema}, lo, hi) do
    names = for {name, _type} <- state.header, do: name
    identity = Schema.identity(schema)
    count = hi - lo

    # A row's identity under the schema (`Schema.identity/2`): one field's bare value, read
    # from its column alone, or the map of several, read from theirs.
    identities =
      case {identity, Enum.filter(identity, &(&1 in names))} do
        {[field], [field]} ->
          Column.values(Column.slice(Map.fetch!(base, field), lo, count), count)

        {_identity, []} ->
          List.duplicate(Schema.identity(schema, %{}), count)

        {_identity, fields} ->
          fields
          |> Enum.map(&Column.values(Column.slice(Map.fetch!(base, &1), lo, count), count))
          |> Enum.zip_with(&Schema.identity(schema, Map.new(Enum.zip(fields, &1))))
      end

    for {id, i} <- Enum.with_index(identities, lo), MapSet.member?(ids, id), do: i
  end

  # The position of row `i` of a window column, read from its buffer as it lies: a
  # time's instant (`Origin.position/1`'s microseconds), a number itself; `nil` for a form
  # with no position to read so.
  defp position_probe({form, us, _validity, _precision}) when form in [:utc, :naive],
    do: int64_probe(us)

  defp position_probe({:zoned, us, _validity, _precision, _zones, _codes}), do: int64_probe(us)
  defp position_probe({:int64, data, _validity}), do: int64_probe(data)

  defp position_probe({:float64, data, _validity}) do
    fn i ->
      <<v::float-little-64>> = binary_part(data, i * 8, 8)
      v
    end
  end

  defp position_probe({:date, days, _validity}) do
    fn i ->
      <<d::signed-little-32>> = binary_part(days, i * 4, 4)
      d * 86_400_000_000
    end
  end

  defp position_probe(_column), do: nil

  defp int64_probe(data) do
    fn i ->
      <<v::signed-little-64>> = binary_part(data, i * 8, 8)
      v
    end
  end

  # The first index in [lo, hi) whose position is at least `p`, `hi` when none is.
  defp first_at_least(_probe, _p, lo, lo), do: lo

  defp first_at_least(probe, p, lo, hi) do
    mid = div(lo + hi, 2)

    if probe.(mid) >= p,
      do: first_at_least(probe, p, lo, mid),
      else: first_at_least(probe, p, mid + 1, hi)
  end

  # The first index in [lo, hi) whose position is after `p`, `hi` when none is.
  defp first_after(_probe, _p, lo, lo), do: lo

  defp first_after(probe, p, lo, hi) do
    mid = div(lo + hi, 2)

    if probe.(mid) > p,
      do: first_after(probe, p, lo, mid),
      else: first_after(probe, p, mid + 1, hi)
  end

  defp read_as(state, read, refs) do
    size = length(refs)

    digest =
      Digest.digest(
        state.header,
        size,
        for({name, _} <- state.header, do: [fn -> {read[name], size} end])
      )

    %{state | size: size, digest: digest, read: %{columns: read, refs: List.to_tuple(refs)}}
  end

  # A delta that only deletes base rows reads as the base's other rows in their order
  # (macaw_data#342): each column's kept slots gathered where they lie, where that is
  # exactly what packing the rows gives (`without_rows/2`), so nothing is decoded; `:read`
  # for any other delta, or a column the gather can't keep exact.
  defp deleted_only(state, %Delta{predicates: [], side: [], deleted: deleted}) do
    case kept_runs(deleted |> MapSet.to_list() |> Enum.sort(), state.base_rows) do
      {[], 0} ->
        :read

      {runs, _n} ->
        case kept_columns(state.header, base(state), runs) do
          {:ok, columns} -> {:ok, columns, Enum.map(slots(runs), &{:base, &1})}
          :repack -> :read
        end
    end
  end

  defp deleted_only(_state, _delta), do: :read

  @doc false
  # The chunk in memory: a cold chunk's base fetched once, and its size and digest
  # computed as read. A chunk in memory as it is.
  @spec warm(t()) :: t()
  def warm(%__MODULE__{fetch: nil} = chunk), do: chunk

  def warm(%__MODULE__{fetch: fetch, delta: delta} = chunk) do
    loaded = %{chunk | columns: fetch.(), fetch: nil}

    if delta == nil,
      do: loaded,
      else: with_delta(%{loaded | delta: nil, digest: chunk.base_digest}, delta)
  end

  @doc false
  # The chunk as read written into a new base with no delta: its id, its content digest
  # and so its version kept, since the contents are equal (spec/01 §1.1.4).
  @spec compact(t()) :: t()
  def compact(%__MODULE__{delta: nil} = chunk), do: chunk
  def compact(%__MODULE__{fetch: fetch} = chunk) when fetch != nil, do: chunk

  def compact(%__MODULE__{read: %{columns: columns}} = chunk) do
    %{
      chunk
      | columns: columns,
        delta: nil,
        read: nil,
        base_rows: chunk.size,
        base_digest: chunk.digest
    }
  end

  @doc false
  # Whether a changed chunk is compacted now (macaw_data#376): a warm chunk whose delta
  # holds a predicate always, its read view already made, so predicates never pile up
  # across increments; any other once its delta's effect, the base rows it takes out and
  # the side rows it adds, reaches a quarter of the base's rows. A cold chunk never is.
  @spec due?(t()) :: boolean()
  def due?(%__MODULE__{delta: nil}), do: false
  def due?(%__MODULE__{fetch: fetch}) when fetch != nil, do: false
  def due?(%__MODULE__{delta: %Delta{predicates: [_ | _]}}), do: true

  def due?(%__MODULE__{delta: delta, size: size, base_rows: base_rows}) do
    sides = length(delta.side)
    4 * (base_rows - (size - sides) + sides) >= base_rows
  end

  defp base(%__MODULE__{fetch: nil, columns: columns}), do: columns
  defp base(%__MODULE__{fetch: fetch}), do: fetch.()

  @doc """
  The values of column `name` in the run of `count` rows from `first`, as read through
  the chunk's delta: what a step decides from (spec/04 §1.4). One column is read, never a
  row.
  """
  @spec values(t(), term(), non_neg_integer(), non_neg_integer()) :: [term()]
  def values(%__MODULE__{size: size, columns: columns, delta: nil, fetch: nil}, name, 0, size),
    do: Column.values(Map.fetch!(columns, name), size)

  def values(%__MODULE__{} = chunk, name, first, count),
    do: chunk |> storage(name, first, count) |> Column.values(count)

  @doc """
  The instants of `:time` column `name` in the run of `count` rows from `first`, in order
  (spec/01 §1.1.5): `Macaw.Data.Source.Order.instant/1` of each value, integer Unix
  microseconds on one scale whatever the kind of time (a `NaiveDateTime` by its wall
  clock, a `Date` at its midnight), `nil` where one is missing. A packed form's buffer is
  read as it lies, no time made; the general form, a run of mixed kinds, value by value.
  """
  @spec instants(t(), term(), non_neg_integer(), non_neg_integer()) :: [integer() | nil]
  def instants(%__MODULE__{} = chunk, name, first, count) do
    case chunk |> storage(name, first, count) |> Column.instants(count) do
      :general -> chunk |> values(name, first, count) |> Enum.map(&Order.instant/1)
      instants -> instants
    end
  end

  @doc """
  The kind of time `:time` column `name` holds in the run of `count` rows from `first`
  (spec/01 §1.1.5, macaw_data#149), read from its storage form alone, nothing decoded: a
  chunk's column is one form, so a run's kind is its chunk's. `DateTime` for UTC and zoned
  storage, whose instants order alike; `NaiveDateTime`; `Date`; `:mixed` for the general
  form, which holds times of more than one kind. A column with no value present packs as
  `DateTime`, and is that. `nil` for a column the chunk does not hold, or one that is not
  `:time`, which holds no kind of time.
  """
  @spec time_kind(t(), term(), non_neg_integer(), non_neg_integer()) ::
          DateTime | NaiveDateTime | Date | :mixed | nil
  def time_kind(%__MODULE__{header: header} = chunk, name, first, count)
      when is_integer(first) and first >= 0 and is_integer(count) and count >= 0 do
    case List.keyfind(header, name, 0) do
      {^name, :time} -> chunk |> packed(name) |> elem(0) |> time_form_kind()
      _none -> nil
    end
  end

  defp time_form_kind(form) when form in [:utc, :zoned], do: DateTime
  defp time_form_kind(:naive), do: NaiveDateTime
  defp time_form_kind(:date), do: Date
  defp time_form_kind(:list), do: :mixed

  @doc """
  The value of column `name` at row `i` of the chunk, as read: one slot of its storage,
  for a step that searches a sorted column (spec/04 §1.4).
  """
  @spec at(t(), term(), non_neg_integer()) :: term()
  def at(%__MODULE__{} = chunk, name, i) do
    [value] = chunk |> storage(name, i, 1) |> Column.values(1)
    value
  end

  @doc """
  A per-row step's output chunk (spec/01 §1.1.3, spec/04 §1.4): the rows at `indexes`
  of the run of `count` rows from `first` of `input`, every column gathered from its
  storage by copying its slots, nothing decoded and nothing hashed. As `derive/3`, its id
  is `{id(input), key}` and its version the derivation digest of `{[version(input)], key}`,
  `key` the step key named at the run's first slot (`at_slot/2`): the step key itself for a
  run from slot 0, else `{step_key, {:from, first}}`. So `indexes`, counted from the run's
  first row, name the input's slots they read, and two gathers share an id and a version
  only where they read the same slots under one step key (macaw_data#132, #145).
  `indexes` are packed (one binary of little-endian u32, as the filter answers them), read in
  place by every column with `first` added to each, so no pass rebases them and no list
  is built (macaw_data#484); or a list, as a step computed in Elixir holds them, counted
  from the run's first row like any.
  """
  @spec gather(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          binary() | [non_neg_integer()],
          term()
        ) :: t()
  def gather(%__MODULE__{} = input, first, _count, indexes, step_key) do
    {at, base} = located(indexes, first)
    columns = Map.new(as_read(input), fn {name, col} -> {name, Column.gather(col, at, base)} end)
    size = Indexes.count(at)
    key = at_slot(step_key, first)

    %__MODULE__{
      size: size,
      columns: columns,
      id: {input.id, key},
      digest: nil,
      derivation: Digest.term({[version(input)], key}),
      base_rows: size,
      header: input.header
    }
  end

  @doc """
  A reduced chunk of `input` (spec/01 §1.1.3, macaw_data#247): the rows at `indexes` of
  the run of `count` rows from `first` that a budget's reducer kept, ascending, every
  column gathered by its slots as `gather/5` gathers them. Its id is `{id(input), key}`
  whatever rows it keeps, so a reader reducing the chunk by one reducer at one count
  meets the same id on every call; its version is the derivation digest of
  `{[version(input)], {key, slots}}`, `slots` the input's slots it holds, so it moves only
  when the input or the rows kept do. Nothing is hashed but that term.
  """
  @spec pick(t(), non_neg_integer(), non_neg_integer(), [non_neg_integer()], term()) :: t()
  def pick(%__MODULE__{} = input, first, _count, indexes, key) when is_list(indexes) do
    at = read_at(first, indexes)
    columns = Map.new(as_read(input), fn {name, col} -> {name, Column.gather(col, at)} end)
    size = length(indexes)

    %__MODULE__{
      size: size,
      columns: columns,
      id: {input.id, key},
      digest: nil,
      derivation: Digest.term({[version(input)], {key, at}}),
      base_rows: size,
      header: input.header
    }
  end

  @doc """
  A reshaping per-row step's output chunk (spec/04 §1.4, §4.7): the rows at `indexes` of
  the run of `count` rows from `first` of `input`, repeats allowed, under `header`
  (`{name, type}` in order): a column of `added` (a map from name to its values) packed
  from them, any other gathered from the input's column of that name by copying its
  slots. Named as `gather/5` names its chunk, at the run's first slot; nothing hashed.
  """
  @spec reshape(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          [non_neg_integer()],
          term(),
          list(),
          map()
        ) ::
          t()
  def reshape(%__MODULE__{} = input, first, _count, indexes, step_key, header, added) do
    view = as_read(input)
    {at, base} = located(indexes, first)
    size = Indexes.count(at)

    columns =
      Map.new(header, fn {name, type} ->
        case added do
          %{^name => values} ->
            {:ok, col} = Column.written(type, values, name, size)
            {name, col}

          _ ->
            {name, Column.gather(Map.fetch!(view, name), at, base)}
        end
      end)

    key = at_slot(step_key, first)

    %__MODULE__{
      size: size,
      columns: columns,
      id: {input.id, key},
      digest: nil,
      derivation: Digest.term({[version(input)], key}),
      base_rows: size,
      header: header
    }
  end

  # A gather's step key named at its run's first slot: rows counted from the run name the
  # input's slots only with it (macaw_data#145). A run from slot 0 keeps the step key
  # itself, so a whole chunk's output is `{input id, step key}`, as `derive/3`'s is.
  defp at_slot(step_key, 0), do: step_key
  defp at_slot(step_key, first), do: {step_key, {:from, first}}

  # A run's rows as rows of the chunk as read, so a column is gathered from its whole
  # storage and never sliced first: a slot's place, a bitmap's bit and a text offset are
  # the same read either way.
  defp read_at(0, indexes), do: indexes
  defp read_at(first, indexes), do: Enum.map(indexes, &(&1 + first))

  # A run's indexes as the columns read them: packed ones with the run's first row as their
  # base, added as each is read; a list as rows of the chunk as read (`read_at/2`).
  defp located(indexes, first) when is_binary(indexes), do: {indexes, first}
  defp located(indexes, first), do: {read_at(first, indexes), 0}

  # The chunk's columns as read: its base's with no delta; with one, its state's read
  # view, built once when the state was made (spec/01 §1.1.4), so no read rebuilds it. A
  # cold chunk is fetched for it, as `Macaw.Data.Table.warm/1` would.
  defp as_read(%__MODULE__{delta: nil, fetch: nil, columns: columns}), do: columns
  defp as_read(%__MODULE__{read: %{columns: columns}}), do: columns
  defp as_read(%__MODULE__{} = chunk), do: chunk |> warm() |> as_read()

  @doc false
  # The chunk's canonical term, what the kernel's digest encodes in its place
  # (`Macaw.Base.Digest`): `{"macaw.table.chunk", header, digest}`, its content digest
  # as a one-chunk table, the one it keeps, else hashed as read; a pending one is warmed.
  @spec canonical(t()) :: {String.t(), [{term(), atom()}], String.t()}
  def canonical(%__MODULE__{header: header, digest: digest}) when is_binary(digest),
    do: Digest.chunk_canonical(header, digest)

  def canonical(%__MODULE__{digest: :pending} = chunk), do: chunk |> warm() |> canonical()

  def canonical(%__MODULE__{header: header, size: size} = chunk) do
    segments = for {name, _type} <- header, do: [fn -> {storage(chunk, name, 0, size), size} end]
    Digest.chunk_canonical(header, Digest.digest(header, size, segments))
  end

  # A run of the chunk's rows as a chunk of its own: each column's storage as read, sliced,
  # under `header`, with no id, digest, derivation, delta or fetch (`Table.detached/1`).
  @doc false
  @spec detached(t(), [{term(), atom()}], non_neg_integer(), non_neg_integer()) :: t()
  def detached(%__MODULE__{} = chunk, header, first, count) do
    columns = Map.new(header, fn {name, _type} -> {name, storage(chunk, name, first, count)} end)
    of_storage(header, columns, count)
  end

  # A chunk of `count` rows of the packed `columns` (a name's storage, as `storage/4`
  # answers it) under `header`, with no id, digest, derivation, delta or fetch: rows
  # other chunks hold, read as a chunk of their own and copied from none
  # (`detached/4`; the budget's reducer input, `Source.Finish.Columns.series/4`).
  @doc false
  @spec of_storage([{term(), atom()}], %{term() => Column.t()}, non_neg_integer()) :: t()
  def of_storage(header, columns, count) do
    %__MODULE__{
      size: count,
      columns: columns,
      id: nil,
      digest: nil,
      derivation: nil,
      base_rows: count,
      base_digest: nil,
      header: header
    }
  end

  # The storage of column `name` as read, whole: its buffers for a kernel to read in place,
  # a view's rows counted from the view's first (spec/04 §1.7). A cold chunk is fetched.
  @doc false
  @spec packed(t(), term()) :: Column.t()
  def packed(%__MODULE__{} = chunk, name), do: chunk |> as_read() |> Map.fetch!(name)

  # The storage of column `name` sliced to the run of `count` rows from `first`.
  @doc false
  @spec storage(t(), term(), non_neg_integer(), non_neg_integer()) :: Column.t()
  def storage(%__MODULE__{size: size, columns: columns, delta: nil, fetch: nil}, name, 0, size),
    do: Map.fetch!(columns, name)

  def storage(%__MODULE__{} = chunk, name, first, count),
    do: chunk |> as_read() |> Map.fetch!(name) |> Column.slice(first, count)

  @doc false
  # A chunk's delta as the changes an inverse update applies to its base's part
  # (spec/04 §1.5): `removed`, a view of the base's rows the delta takes out, and
  # `inserted`, one of its side rows in the order they read, each a chunk of its own,
  # nothing hashed; `gone`, the removed rows' base indexes; and where each base row and
  # each inserted row lies in the chunk as read, `base` and `side` (tuples of positions,
  # `nil` for a removed base row).
  @spec changes(t()) :: map()
  def changes(%__MODULE__{delta: delta, read: %{}} = chunk) when delta != nil do
    {base, side} =
      chunk
      |> refs()
      |> Enum.with_index()
      |> Enum.reduce(
        {Tuple.duplicate(nil, chunk.base_rows), Tuple.duplicate(nil, length(delta.side))},
        fn
          {{:base, i}, p}, {base, side} -> {put_elem(base, i, p), side}
          {{:side, j}, p}, {base, side} -> {base, put_elem(side, j, p)}
        end
      )

    gone = for i <- 0..(chunk.base_rows - 1)//1, elem(base, i) == nil, do: i
    removed = Map.new(chunk.columns, fn {name, col} -> {name, Column.gather(col, gone)} end)

    # The side rows in the order they read, so the inserted part reads them so too.
    {side_rows, side} =
      delta.side
      |> Enum.with_index(&{&1, elem(side, &2)})
      |> Enum.sort_by(&elem(&1, 1))
      |> Enum.unzip()

    {:ok, side_columns} = pack(chunk.header, side_rows)
    removed = local(chunk, removed, length(gone))
    inserted = local(chunk, side_columns, length(side_rows))

    %{
      removed: {removed, 0, length(gone)},
      inserted: {inserted, 0, length(side_rows)},
      gone: MapSet.new(gone),
      base: base,
      side: List.to_tuple(side)
    }
  end

  # A chunk of the rows of `columns` under `chunk`'s header, held for a step's part alone:
  # no id of its own and nothing hashed.
  defp local(chunk, columns, size) do
    %__MODULE__{
      size: size,
      columns: columns,
      id: {chunk.id, :changes},
      digest: nil,
      derivation: nil,
      base_rows: size,
      header: chunk.header
    }
  end
end

defimpl Macaw.Base.Digest, for: Macaw.Data.Table.Chunk do
  # A chunk's digest is of its contents, never its layout, nor where it sits.
  def canonical(chunk), do: Macaw.Data.Table.Chunk.canonical(chunk)
end
