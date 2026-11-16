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

  defp built(delivery, schema, opts) do
    with {:ok, schema} <- inferred(schema, delivery),
         {:ok, description} <- description(schema, opts),
         :ok <- judged(delivery, schema) do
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

  @doc false
  # The rows held to the schema, as the kit holds a source's answer: every column described,
  # every value packing as its field's type, every identity field holding a value.
  @spec judged(Delivery.t(), Schema.t()) :: :ok | {:error, [fault(), ...]}
  def judged(%Delivery{} = delivery, %Schema{} = schema) do
    with :ok <- named(delivery),
         {:ok, packed} <- under(:rows, Delivery.table(delivery)),
         [] <- undescribed(packed, schema),
         {:ok, typed} <- typed(delivery, packed, schema),
         [] <- identities(typed, schema) do
      :ok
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

  defp identities(table, schema) do
    names = Table.names(table)

    for field <- Schema.identity(schema),
        name = Enum.find(names, &(to_string(&1) == field)),
        name == nil or Enum.any?(Table.column(table, name), &is_nil/1),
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
  def words(_reason), do: nil
end
