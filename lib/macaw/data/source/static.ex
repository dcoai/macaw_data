defmodule Macaw.Data.Source.Static do
  @moduledoc """
  A source of fixed data (spec/01 §10.4): rows written once, served as they are, so a
  tutorial, a test fixture or a demo needs no source of its own.

  `new/2` takes rows in any shape a delivery takes (`Macaw.Data.Delivery.new/2`): row
  maps, tuples with `names:`, a map or keyword list of columns, an `Nx.Tensor` with
  `names:`, or a `Macaw.Data.Table`. Its schema is `schema:` (a `Macaw.Data.Schema`, its
  map form, or the fields `Macaw.Data.Schema.new/1` takes), else one inferred from the
  rows by `Macaw.Data.Table.column_types/1`, and its description takes `params:`,
  `viewer_independent:`, `lateness:`, `idle_after:` and `chunk_span:` as
  `Macaw.Data.Source.Description.new/1` judges them.

  **As a source** it is pulled, never pushed, and `describe/2` reads nothing but the
  value. It answers every request with its rows as given: one stored answer honors no
  capability for every request without recomputing it, so its `supports` is `[]`, and a
  window, box, region, `latest`, order or budget a request asks is finished by the runtime
  (spec/01 §2.4), which only removes rows. Its delivery names its schema's version and
  serves the request's parameters; it states no window, resolution or cut. It reads no
  clock: the request's `now` is the only time there is. It answers every viewer alike, so
  it is `viewer_independent` unless `viewer_independent: false` says otherwise. It is a
  plain value, holding no process.

  `capture/2` makes one of a source's answer instead: fetched again it answers that same
  delivery, every served fact included, so a reader draws the state the answer was taken
  with. `to_map/1` and `to_json/1` write either as data, and `from_map/2` and
  `from_json/2` read it back.

  ## Examples

      iex> alias Macaw.Data.{Schema, Source}
      iex> {:ok, static} = Source.Static.new([%{t: 1, v: 3.5}, %{t: 2, v: 4.0}])
      iex> {:ok, description} = Source.describe(static, nil)
      iex> {description.supports, Schema.window_field(description.schema)}
      {[], nil}
      iex> request = Source.Request.new!(now: ~U[2026-11-16 00:00:00Z])
      iex> {:ok, delivery} = Source.fetch(static, description, request)
      iex> Macaw.Data.Delivery.rows(delivery)
      {:ok, [%{t: 1, v: 3.5}, %{t: 2, v: 4.0}]}

      iex> Macaw.Data.Source.Static.new([%{t: "x"}], schema: %{t: %{type: :number}}, span: 1)
      {:error, [{[:span], :unknown_key}]}
  """

  @behaviour Macaw.Data.Source

  alias Macaw.Data.{Delivery, Fault, Schema, Table}
  alias Macaw.Data.Source.{Description, Request}
  alias Macaw.Data.Source.Static.Form

  @defaults [
    schema: nil,
    names: nil,
    params: %{},
    viewer_independent: true,
    lateness: nil,
    idle_after: nil,
    chunk_span: nil
  ]

  @enforce_keys [:delivery, :description]
  defstruct [:delivery, :description, captured: false]

  @typedoc """
  A static source: the delivery it answers, its description, and whether the delivery is
  a captured answer, served with its own parameters, or rows, served with the request's.
  """
  @type t :: %__MODULE__{
          delivery: Delivery.t(),
          description: Description.t(),
          captured: boolean()
        }

  @typedoc "A fault: where, and why (`format_error/1`)."
  @type fault :: {[term()], term()}

  @doc """
  A static source of `rows`: `{:ok, source}`, or every fault at once (spec/00 §5).

  Options: `schema:` (a `Macaw.Data.Schema`, its map form, `Schema.to_map/1`'s pairs, or
  the fields `Schema.new/1` takes), `names:` (tuple rows' or a tensor's column names, in
  order), and the description's `params:`, `viewer_independent:` (`true`), `lateness:`,
  `idle_after:` and `chunk_span:`.

  **Without `schema:`** the schema is inferred: each column of the type
  `Macaw.Data.Table.column_types/1` reads, a column it leaves out (mixed or empty) `:text`,
  and the one `:time` column, when there is exactly one, the window field.

  **The rows are judged against the schema,** as a source's answer is (spec/01 §9's
  `:deliveries`), so the source passes the conformance kit as built: a column the schema
  does not describe is `{[:rows, name], :undescribed}`, a value its field's type does not
  pack `{[:rows, name, i], {:type, type}}` (a table's column of another type
  `{[:rows, name], {:type, type}}`), and a declared identity field without a value in some
  row `{[:rows, name], :no_identity}`.

  The other faults: `{[], {:type, :keyword}}` for options that are not a keyword list and
  `{[key], :unknown_key}` for one it does not take; `Delivery.new/2`'s for the rows and
  `names:`; the schema's own under `[:schema]` (`{[:schema], {:type, :schema}}` for a term
  that is no schema nor a form of one); and `Description.new/1`'s for the description's
  options.
  """
  @spec new(term(), term()) :: {:ok, t()} | {:error, [fault(), ...]}
  def new(rows, opts \\ []) do
    with {:ok, opts} <- Macaw.Data.Options.known(opts, @defaults) do
      case {Delivery.new(rows, names: opts[:names]), schema(opts[:schema])} do
        {{:ok, delivery}, {:ok, schema}} -> built(delivery, schema, opts)
        {delivery, schema} -> {:error, faults(delivery) ++ faults(schema)}
      end
    end
  end

  @doc "As `new/2`, the source alone, raising `Macaw.Data.Error` naming the faults."
  @spec new!(term(), term()) :: t()
  def new!(rows, opts \\ []) do
    case new(rows, opts) do
      {:ok, static} -> static
      {:error, faults} -> raise Macaw.Data.Error, reason: faults, message: message(faults)
    end
  end

  @doc """
  A captured answer as a static source: `delivery`, as some source answered it, and that
  source's `description`. Fetched again it answers **the same delivery**, its rows and every
  served fact (`window`, `resolution`, `capped`, `stale`, `reduced_by`, `reduced_with`,
  `ordered`, `params`, `note`, `position`, `complete_until`) and its `origin`, so a reader
  draws the state it was taken with (`stale`, `capped`), never a fresh `live`; `as_of` is the
  captured one, and no clock is read. `{:ok, source}`, or every fault at once.

  Its description is the captured source's, its parameters, `lateness`, `idle_after` and
  `chunk_span` kept, with `supports: []`: a request asking another window, order or budget
  is finished by the runtime (spec/01 §2.4), the stored rows never recomputed. It answers
  every viewer alike, `viewer_independent: true`: a captured answer is the rows of the
  viewer it was taken for, shown to whoever reads the static source.

  The faults: `{[:delivery], {:type, :delivery}}` and `{[:description], {:type,
  :description}}` for a term that is no `Macaw.Data.Delivery` or
  `Macaw.Data.Source.Description`, and each one's own faults under its key, as
  `Delivery.new/2` and `Description.new/1` judge them; `{[:delivery, :retracted],
  :increment}` and `{[:delivery, :replace], :increment}` for a pushed increment's changes,
  since a captured answer is a snapshot (spec/01 §2.5); `{[:delivery, :schema], {:version,
  named, described}}` for a delivery naming another schema version than the description's;
  and the rows' faults against the schema under `[:delivery, :rows]`, as `new/2` judges them.
  """
  @spec capture(term(), term()) :: {:ok, t()} | {:error, [fault(), ...]}
  def capture(delivery, description) do
    case {captured_delivery(delivery), captured_description(description)} do
      {{:ok, delivery}, {:ok, description}} -> assembled(delivery, description, true)
      {delivery, description} -> {:error, faults(delivery) ++ faults(description)}
    end
  end

  @doc "As `capture/2`, the source alone, raising `Macaw.Data.Error` naming the faults."
  @spec capture!(term(), term()) :: t()
  def capture!(delivery, description) do
    case capture(delivery, description) do
      {:ok, static} -> static
      {:error, faults} -> raise Macaw.Data.Error, reason: faults, message: message(faults)
    end
  end

  # A delivery judged again by `Delivery.new/2`, as a struct built by hand may hold anything:
  # one `new/2` built comes back equal.
  defp captured_delivery(%Delivery{} = d) when is_map(d.served) and not is_struct(d.served) do
    opts = [
      names: d.names,
      types: d.types,
      served: d.served,
      schema: d.schema,
      origin: d.origin,
      retracted: d.retracted,
      replace: d.replace
    ]

    with {:ok, judged} <- under(:delivery, Delivery.new(d.rows, opts)) do
      case for(key <- [:retracted, :replace], Map.fetch!(judged, key) != [], do: key) do
        [] -> {:ok, judged}
        changes -> {:error, for(key <- changes, do: {[:delivery, key], :increment})}
      end
    end
  end

  defp captured_delivery(%Delivery{}), do: {:error, [{[:delivery, :served], {:type, :keyword}}]}
  defp captured_delivery(_other), do: {:error, [{[:delivery], {:type, :delivery}}]}

  defp captured_description(%Description{} = d) do
    fields = d |> Map.from_struct() |> Map.merge(%{supports: [], viewer_independent: true})
    under(:description, Description.new(fields))
  end

  defp captured_description(_other), do: {:error, [{[:description], {:type, :description}}]}

  @doc """
  A static source from its parts, as `Delivery.new/2` and `Description.new/1` answer them
  (spec/01 §10.4): `{:ok, source}`, or every fault at once.

  It is how a reader of a document builds the source it read: the parts are values
  already, so neither is judged again as `capture/2` judges an answer some other source
  gave. What holds them together is checked:
  - the delivery names the description's schema version, else `{[:delivery, :schema],
    {:version, named, described}}`;
  - the description supports nothing, else `{[:description, :supports], :static}`: one
    stored answer honors no capability for every request;
  - the rows are the schema's (`judge/2`), their faults under `[:delivery]`.

  Option `captured:` (a boolean, `false` by default) says whether the delivery is a
  captured answer, served with its own parameters, or rows, served with the request's.
  A delivery or a description that is none is `{[:delivery], {:type, :delivery}}` or
  `{[:description], {:type, :description}}`; options that are no keyword list are
  `{[], {:type, :keyword}}`, an unknown one `{[key], :unknown_key}`, and a `captured:`
  that is no boolean `{[:captured], {:type, :boolean}}`.
  """
  @spec assemble(term(), term(), term()) :: {:ok, t()} | {:error, [fault(), ...]}
  def assemble(delivery, description, opts \\ [])

  def assemble(%Delivery{} = delivery, %Description{} = description, opts) do
    case captured_option(opts) do
      {:ok, captured} -> assembled(delivery, description, captured)
      {:error, faults} -> {:error, faults}
    end
  end

  def assemble(delivery, description, opts) do
    parts =
      [{:delivery, Delivery, delivery}, {:description, Description, description}]
      |> Enum.reject(fn {_key, module, value} -> is_struct(value, module) end)
      |> Enum.map(fn {key, _module, _value} -> {[key], {:type, key}} end)

    {:error, parts ++ faults(captured_option(opts))}
  end

  defp captured_option(opts) do
    if Keyword.keyword?(opts) do
      case Enum.flat_map(opts, &captured_fault/1) do
        [] -> {:ok, Keyword.get(opts, :captured, false)}
        faults -> {:error, faults}
      end
    else
      {:error, [{[], {:type, :keyword}}]}
    end
  end

  defp captured_fault({:captured, value}) when is_boolean(value), do: []
  defp captured_fault({:captured, _value}), do: [{[:captured], {:type, :boolean}}]
  defp captured_fault({key, _value}), do: [{[key], :unknown_key}]

  # The parts held together: the delivery naming the schema's version, its rows the
  # schema's, nothing supported. `capture/2` reaches it after judging its parts again.
  defp assembled(delivery, %Description{schema: schema} = description, captured) do
    version = Schema.version(schema)

    version_faults =
      if delivery.schema == version,
        do: [],
        else: [{[:delivery, :schema], {:version, delivery.schema, version}}]

    supports_faults =
      if description.supports == [],
        do: [],
        else: [{[:description, :supports], :static}]

    row_faults =
      if version_faults == [],
        do: faults(under(:delivery, judged(delivery, schema))),
        else: []

    case version_faults ++ supports_faults ++ row_faults do
      [] ->
        {:ok, %__MODULE__{delivery: delivery, description: description, captured: captured}}

      faults ->
        {:error, faults}
    end
  end

  defp built(delivery, schema, opts) do
    with {:ok, schema} <- inferred(schema, delivery),
         {:ok, description} <- description(schema, opts),
         {:ok, _table} <- judged(delivery, schema) do
      delivery = %{delivery | schema: Schema.version(schema)}
      {:ok, %__MODULE__{delivery: delivery, description: description}}
    end
  end

  defp faults({:ok, _value}), do: []
  defp faults({:error, faults}), do: faults

  # The schema given: a schema as it is, its map form's pairs, or the fields `new/1` takes.
  defp schema(nil), do: {:ok, nil}
  defp schema(%Schema{} = schema), do: {:ok, schema}
  defp schema(pairs) when is_list(pairs), do: under(:schema, Schema.from_map(pairs))

  defp schema(fields) when is_map(fields) and not is_struct(fields),
    do: under(:schema, Schema.new(fields))

  defp schema(_other), do: {:error, [{[:schema], {:type, :schema}}]}

  defp under(_key, {:ok, value}), do: {:ok, value}

  # A fault of reading tuple rows by their names is the names', where `Delivery.new/2`
  # puts it; every other is under the key.
  defp under(key, {:error, faults}) do
    {:error,
     for(
       {path, r} <- faults,
       do: if(match?([:names | _], path), do: {path, r}, else: {[key | path], r})
     )}
  end

  defp description(schema, opts) do
    opts
    |> Keyword.take([:params, :viewer_independent, :lateness, :idle_after, :chunk_span])
    |> Keyword.merge(schema: schema, supports: [])
    |> Description.new()
  end

  # -- the schema inferred ------------------------------------------------------------------

  defp inferred(%Schema{} = schema, _delivery), do: {:ok, schema}

  defp inferred(nil, delivery) do
    with :ok <- named(delivery),
         {:ok, packed} <- under(:rows, Delivery.table(delivery)),
         {:ok, types} <- under(:rows, Table.column_types(packed_source(delivery, packed))) do
      fields =
        Map.new(Table.names(packed), fn name -> {name, %{type: Map.get(types, name, :text)}} end)

      fields =
        case for({name, %{type: :time}} <- fields, do: name) do
          [time] -> Map.update!(fields, time, &Map.put(&1, :window, true))
          _none_or_many -> fields
        end

      under(:schema, Schema.new(fields))
    end
  end

  # What `column_types/1` reads: the rows as given, named where they are tuples or a
  # tensor, so a column is typed by its own values and not by packing's normal form.
  defp packed_source(%Delivery{rows: %Table{} = table}, _packed), do: table

  defp packed_source(%Delivery{names: nil, rows: rows}, _packed), do: rows

  defp packed_source(%Delivery{} = delivery, packed) do
    case Delivery.named_rows(delivery) do
      {:ok, rows} -> rows
      {:error, _faults} -> packed
    end
  end

  # -- the rows judged ----------------------------------------------------------------------

  @doc """
  A delivery's rows held to a schema, as the conformance kit holds a source's answer
  (spec/01 §10.4): `{:ok, table}`, the table the rows pack into under the schema's types,
  or `{:error, faults}`: every fault of the first check that fails, in this order.

  Every column is described (`{[:rows, name], :undescribed}`), every value packs as its
  field's type (`{[:rows, name, i], {:type, type}}`, a table's column of another type
  `{[:rows, name], {:type, type}}`), and every identity field holds a value in each row
  (`{[:rows, name], :no_identity}`). Tuple rows and a tensor need their names
  (`Delivery.new/2`'s faults, under `[:rows]`).

  The table is what a writer of the source's rows writes: `new/2` and `assemble/3` judge
  the rows with it. A delivery or a schema that is none is `{[:delivery], {:type,
  :delivery}}` or `{[:schema], {:type, :schema}}`.
  """
  @spec judge(term(), term()) :: {:ok, Table.t()} | {:error, [fault(), ...]}
  def judge(%Delivery{} = delivery, %Schema{} = schema), do: judged(delivery, schema)

  def judge(delivery, schema) do
    {:error,
     if(is_struct(delivery, Delivery), do: [], else: [{[:delivery], {:type, :delivery}}]) ++
       if(is_struct(schema, Schema), do: [], else: [{[:schema], {:type, :schema}}])}
  end

  defp judged(delivery, schema) do
    with :ok <- named(delivery),
         {:ok, packed} <- under(:rows, Delivery.table(delivery)),
         [] <- undescribed(packed, schema),
         {:ok, typed} <- typed(delivery, packed, schema),
         [] <- identities(typed, schema) do
      {:ok, typed}
    else
      {:error, faults} -> {:error, faults}
      faults -> {:error, faults}
    end
  end

  # Rows a reader reads by name (spec/01 §3): tuple rows and a tensor need their names.
  defp named(%Delivery{rows: %Table{}}), do: :ok

  defp named(delivery) do
    case Delivery.named_rows(delivery) do
      {:ok, _rows} -> :ok
      {:error, faults} -> under(:rows, {:error, faults})
    end
  end

  defp undescribed(packed, schema) do
    for name <- Table.names(packed),
        Schema.fetch(schema, name) == :error,
        do: {[:rows, name], :undescribed}
  end

  # A table passes as it is, so its columns' own types are compared with the schema's;
  # anything else is packed under the schema's types, its refusals the faults.
  defp typed(%Delivery{rows: %Table{} = table}, _packed, schema) do
    case for(
           name <- Table.names(table),
           type = field_type(schema, name),
           Table.column_type(table, name) != type,
           do: {[:rows, name], {:type, type}}
         ) do
      [] -> {:ok, table}
      faults -> {:error, faults}
    end
  end

  defp typed(delivery, packed, schema) do
    types = Map.new(Table.names(packed), &{&1, field_type(schema, &1)})
    under(:rows, Delivery.table(delivery, types: types))
  end

  defp field_type(schema, name) do
    {:ok, %{type: type}} = Schema.fetch(schema, name)
    type
  end

  # A value missing from an identity column is a validity bit unset: counted where the
  # bits lie, no value decoded (macaw_data#343).
  defp identities(table, schema) do
    names = Table.names(table)

    for field <- Schema.identity(schema),
        name = Enum.find(names, &(to_string(&1) == field)),
        name == nil or Table.count_valid(table, name) < Table.size(table),
        do: {[:rows, field], :no_identity}
  end

  # -- the source ---------------------------------------------------------------------------

  @impl Macaw.Data.Source
  def describe(%__MODULE__{description: description}, _context), do: {:ok, description}

  # The stored answer, whatever the request asks: what it does not honor, finishing does
  # (spec/01 §2.4). Rows are served for the request's parameters; a captured answer keeps
  # its own.
  @impl Macaw.Data.Source
  def fetch(%__MODULE__{delivery: delivery, captured: true}, %Request{}), do: {:ok, delivery}

  def fetch(%__MODULE__{delivery: delivery}, %Request{params: params}),
    do: {:ok, %{delivery | served: %{delivery.served | params: params}}}

  # -- forms --------------------------------------------------------------------------------

  @doc """
  The source's map form, JSON-ready (spec/01 §10.4): `{:ok, map}`, or every value without a
  form, by path. It holds `"delivery"`, the stored answer: its rows as the columns they pack
  into under the schema's types (`[name, type, values]` each, in the table's order), its
  served facts, its origin and its schema's version; `"description"`, its schema in
  `Macaw.Data.Schema.to_map/1`'s form beside its other facts; and `"captured"`.

  Values are written as JSON holds them, and what it can't by a tag: a `DateTime` in
  `Etc/UTC` `{"$time": iso}` (the kernel's), a `NaiveDateTime` `{"$naive": iso}`, a `Date`
  `{"$date": iso}`, a `Duration` `{"$duration": iso}`, a point `{"$point": [x, y]}`. An atom is written as its string,
  so a name or a category reads back as its string, as a packed table reads it; a key that
  starts with `$` is written with a second. A value with none of these forms (a time in
  another zone, a tuple, a function, a string that is not UTF-8) is `{path, {:type, :term}}`.
  """
  @spec to_map(t()) :: {:ok, map()} | {:error, [fault(), ...]}
  def to_map(%__MODULE__{} = static), do: Form.to_map(static)

  @doc "The source's JSON form: `to_map/1`, stamped `\"$version\"` and encoded."
  @spec to_json(t()) :: {:ok, String.t()} | {:error, [fault(), ...]}
  def to_json(%__MODULE__{} = static), do: Form.to_json(static)

  @doc """
  The static source a map form holds: through `macaw_layers`' gates
  (`Macaw.Layers.Form.gates/3`: the depth and item limits, the version), `limits:`
  tightening or raising them, then read making no atom (each word through its closed
  vocabulary) and judged as `capture/2` judges an answer: the rows packed as a
  `Macaw.Data.Table` of the written types, the delivery by `Delivery.new/2`, the description
  by `Description.new/1`, its schema by `Macaw.Data.Schema.from_map/1`. `{:ok, source}`, or
  every fault: a key the form does not have is `{[key], :unknown_key}`, a missing one
  `{[key], :required}`, a tag it does not read `{path, {:unknown_tag, tag}}`, a value of
  the wrong shape `{path, {:type, type}}`, and a description supporting anything
  `{[:description, :supports], :static}`.

  `from_map(to_map(source))` is a source whose `to_map/1` is the same map, which fetched
  answers the same rows, packed, and the same served facts in the form's terms.
  """
  @spec from_map(term(), keyword()) :: {:ok, t()} | {:error, [fault(), ...]}
  def from_map(map, opts \\ []), do: Form.read(map, opts)

  @doc "As `from_map/2`, raising `Macaw.Data.Error` naming every fault."
  @spec from_map!(term(), keyword()) :: t()
  def from_map!(map, opts \\ []) do
    case from_map(map, opts) do
      {:ok, static} -> static
      {:error, faults} -> raise Macaw.Data.Error, reason: faults, message: message(faults)
    end
  end

  @doc """
  The static source a JSON document holds: as `from_map/2`, its bytes and nesting held to
  the limits before it is decoded.
  """
  @spec from_json(term(), keyword()) :: {:ok, t()} | {:error, [fault(), ...]}
  def from_json(json, opts \\ []), do: Form.read(json, opts)

  @doc "As `from_json/2`, raising `Macaw.Data.Error` naming every fault."
  @spec from_json!(term(), keyword()) :: t()
  def from_json!(json, opts \\ []) do
    case from_json(json, opts) do
      {:ok, static} -> static
      {:error, faults} -> raise Macaw.Data.Error, reason: faults, message: message(faults)
    end
  end

  # -- words --------------------------------------------------------------------------------

  @doc "A fault's words (spec/00 §5): this module's, else the library's."
  @spec format_error(fault() | term()) :: String.t()
  def format_error([_ | _] = faults), do: Enum.map_join(faults, "; ", &format_error/1)

  def format_error({[:schema | path], reason}) when path != [],
    do: "schema." <> Schema.format_error({path, reason})

  def format_error(reason), do: Fault.sentence(reason, words: &words/1, root: "static source")

  defp message(faults), do: "not a static source: " <> format_error(faults)

  @doc false
  # This module's words for a reason, `nil` for one the library's vocabulary words.
  @spec words(term()) :: String.t() | nil
  def words(:undescribed), do: "is a column the schema does not describe"
  def words(:no_identity), do: "is an identity field, and some row has no value for it"
  def words(:increment), do: "holds a pushed increment's changes; a captured answer is a snapshot"
  def words(:static), do: "must be empty: a static source honors nothing, finishing does"
  def words({:unknown_tag, tag}), do: "is a tag #{inspect(tag)} the form does not read"

  def words({:version, named, described}),
    do: "names schema version #{inspect(named)}, and the description's is #{inspect(described)}"

  def words({:type, :delivery}), do: "must be a Macaw.Data.Delivery"
  def words({:type, :description}), do: "must be a Macaw.Data.Source.Description"
  def words({:type, :boolean}), do: "must be true or false"
  def words(_reason), do: nil
end
