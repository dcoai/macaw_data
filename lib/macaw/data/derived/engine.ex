defmodule Macaw.Data.Derived.Engine do
  @moduledoc """
  Where derived sources run (spec/02 §8): a **value** its owner holds and calls from its
  own callbacks, as a `Macaw.Data.Source.Push` is held. One owner, and no second process
  between the owner and its sources' rows. On a Macaw page the owner is `macaw_compose`'s
  runtime.

  `new/2` defines the sources (every input resolved, cycles refused by name, ranks
  assigned). `push/4` shows the engine its sources' latest deliveries: a source that
  changed marks the derived sources that read it, and the first mark makes a **pulse** due
  `debounce:` milliseconds later. `run/2` runs a due pulse: the marked sources in rank
  order, each at most once, every call bounded (`Macaw.Data.Derived.Sandbox.run/3`). A
  source that fails keeps its last good output, and the pulse goes no further along it.
  The engine never reads a clock: `now` is the owner's monotonic milliseconds.

      iex> alias Macaw.Data.{Delivery, Derived, Schema}
      iex> alias Macaw.Data.Derived.Engine
      iex> count = Derived.new!(id: :count, from: [hosts: nil],
      ...>   schema: %{n: %{type: :number}}, elixir: "fn %{hosts: rows} -> [%{n: Enum.count(rows)}] end")
      iex> {:ok, engine} = Engine.new(%{["count"] => count}, sources: [:hosts], debounce: 0)
      iex> hosts = Schema.new!(%{host: %{type: :category}})
      iex> engine = Engine.push(engine, %{hosts: Delivery.new!([%{host: "a"}, %{host: "b"}])}, %{hosts: hosts}, 0)
      iex> engine = Engine.run(engine, 0)
      iex> Delivery.rows!(Engine.outputs(engine)[["count"]])
      [%{"n" => 2}]
      iex> Engine.status(engine)
      %{["count"] => :live}

  Ported from visualize's `Visualize.VirtualSource.Engine`, without its variables (a
  variable is an input, spec/02 §2.3) and with sources in place of feeds.
  """

  alias Macaw.Data.{Delivery, Derived, Operations, Schema, Table, Window}
  alias Macaw.Data.Derived.{Context, Output, Sandbox}
  alias Macaw.Data.Derived.Sandbox.Cache
  alias Macaw.Data.Derived.Sandbox.Names, as: Spelling
  alias Macaw.Layers.Names

  defstruct derived: %{},
            sources: [],
            inputs: %{},
            ranks: %{},
            readers: %{},
            functions: %{},
            compiled: %{},
            arities: %{},
            cache: %Cache{},
            outputs: %{},
            faults: %{},
            runs: %{},
            seen: %{},
            delivered_at: %{},
            idle_after: %{},
            source_schemas: %{},
            checked: %{},
            marked: :gb_sets.empty(),
            due: nil,
            debounce: 250,
            run_opts: [],
            operations: nil

  @type path :: [String.t(), ...]
  @type ref :: {:derived, path()} | {:source, String.t()}

  @typedoc "A scope's path, `[]` the outermost (spec/02 §3)."
  @type scope :: [atom() | String.t()]

  @type t :: %__MODULE__{}

  @typedoc "A definition fault: the source's path, where in it, and why (spec/02 §8.1)."
  @type error :: {path(), list(), term()}

  @typedoc """
  What a pulse did (spec/02 §8.2): the paths of the sources it ran and of those whose
  output it replaced, each in the order they ran (`pulse/2`).
  """
  @type pulse :: %{ran: [path()], changed: [path()]}

  @typedoc "A source's fault (spec/02 §8.3): its kind and its detail, never a value."
  @type fault :: %{kind: atom(), detail: term()}

  # -- defining (spec/02 §8.1) -------------------------------------------------------------

  @doc "As `new/2` with no options."
  @spec new(%{list() => Derived.t()}) :: {:ok, t()} | {:error, [error(), ...]}
  def new(derived), do: new(derived, [])

  @doc """
  The engine over derived sources by path, defined (spec/02 §8.1): `{:ok, engine}`, or
  `{:error, errors}`: every input that resolves to nothing, every host function the
  registry lacks, then every cycle by name. Options (spec/02 §8.4): `sources:` (the names
  of the sources the derived sources may read, `[]`), `functions:` (the registry, `%{}`,
  default closed), `packages:` (the packages of operations a stored function may reach
  besides `macaw_data`'s own, `[]`, default closed, spec/04 §6.1), `debounce:`
  (milliseconds, `250`), `idle_after:` (by source name, the milliseconds after which a
  source that has delivered nothing is left out of a watermark, each its description's
  `idle_after`, spec/02 §8.6; `%{}`), and `max_reductions:`, `timeout:` and `max_heap:`
  (each call's bounds, tighten-only).
  """
  @spec new(%{list() => Derived.t()}, keyword()) :: {:ok, t()} | {:error, [error(), ...]}
  def new(derived, opts) when is_map(derived) do
    case Macaw.Data.Options.known(opts,
           sources: [],
           functions: %{},
           packages: [],
           debounce: 250,
           idle_after: %{},
           max_reductions: 100_000_000,
           timeout: 30_000,
           max_heap: 10_000_000
         ) do
      {:ok, opts} -> defined(derived, opts)
      {:error, faults} -> {:error, for({at, why} <- faults, do: {[], at, why})}
    end
  end

  defp defined(derived, opts) do
    {run_opts, bound_errors} =
      case opts |> Keyword.take([:max_reductions, :timeout, :max_heap]) |> Sandbox.tightened() do
        {:ok, run_opts} ->
          {run_opts, []}

        {:error, faults} ->
          {[], for({nil, {:bound, key, _} = why} <- faults, do: {[], [key], why})}
      end

    sources = opts[:sources] |> Enum.map(&Names.name/1) |> Enum.uniq()
    functions = opts[:functions]
    derived = Map.new(derived, fn {path, source} -> {Enum.map(path, &Names.name/1), source} end)
    paths = Map.keys(derived)

    {inputs, errors} =
      Enum.reduce(derived, {%{}, []}, fn {path, source}, {inputs, errors} ->
        {resolved, faults} = references(source, path, paths, sources, functions)
        # Ahead of those before: the errors are sorted once they are all in.
        {Map.put(inputs, path, resolved), faults ++ errors}
      end)

    errors = if errors == [], do: cycles(inputs), else: errors
    errors = bound_errors ++ errors

    # The packages' registry (spec/04 §2): a fault of it is the engine's, under
    # `[:packages]` at the root.
    {operations, errors} =
      case Operations.registry(opts[:packages]) do
        {:ok, registry} ->
          {registry, errors}

        {:error, faults} ->
          {nil, errors ++ for({at, why} <- faults, do: {[], [:packages | at], why})}
      end

    case Enum.sort(errors) do
      [] ->
        engine = %__MODULE__{
          derived: derived,
          sources: sources,
          inputs: inputs,
          functions: functions,
          debounce: opts[:debounce],
          idle_after: Map.new(opts[:idle_after], fn {name, ms} -> {Names.name(name), ms} end),
          run_opts: run_opts,
          operations: operations
        }

        {:ok, engine |> rank() |> compile()}

      errors ->
        {:error, errors}
    end
  end

  # Every input resolved from the scope its source stands in: a derived source from the
  # inside out, else a source (spec/02 §3).
  defp references(source, path, paths, sources, functions) do
    scope = Enum.drop(path, -1)

    {resolved, faults} =
      source.from
      |> Enum.with_index()
      |> Enum.map_reduce([], fn {{name, window}, i}, faults ->
        case lookup(paths, sources, scope, name) do
          {:ok, ref} -> {{Derived.key(name), name, ref, window}, faults}
          :error -> {nil, [{path, [:from, i], {:unknown_input, name}} | faults]}
        end
      end)

    faults =
      case source.function do
        name when is_binary(name) ->
          if Names.key(functions, name) == :error,
            do: [{path, [:function], {:undeclared, :function, name}} | faults],
            else: faults

        nil ->
          faults
      end

    {resolved, Enum.reverse(faults)}
  end

  # `{:source, name}` is a source; a path a derived source; a short id a derived source
  # from the inside out, else the source of its spelling.
  defp lookup(_paths, sources, _scope, {:source, name}), do: named_source(sources, name)

  defp lookup(paths, sources, scope, name) do
    case Derived.resolve(paths, scope, name) do
      {:ok, path} -> {:ok, {:derived, path}}
      :error when is_list(name) -> :error
      :error -> named_source(sources, name)
    end
  end

  defp named_source(sources, name) do
    case Enum.find(sources, &Names.same?(&1, name)) do
      nil -> :error
      source -> {:ok, {:source, source}}
    end
  end

  @doc """
  What a name read from a scope names (spec/02 §8.4): `{:derived, path}` for a derived
  source, resolved from the inside out, else `{:source, name}` for a source the engine may
  read, else `:error`.
  """
  @spec resolve(t(), scope(), term()) :: ref() | :error
  def resolve(%__MODULE__{derived: derived, sources: sources}, scope, name) do
    case lookup(Map.keys(derived), sources, scope, name) do
      {:ok, ref} -> ref
      :error -> :error
    end
  end

  # Each cycle named (spec/02 §3), at its first member's `from`.
  defp cycles(inputs) do
    reads =
      Map.new(inputs, fn {path, refs} ->
        {path, for({_key, _name, {:derived, from}, _window} <- refs, do: from)}
      end)

    for [first | _] = members <- Derived.cycles(reads), do: {first, [:from], {:cycle, members}}
  end

  # Ranks: a derived source over sources alone is 0, any other one more than its greatest
  # derived input. The pulse order is by rank, then path: the marks are held so ordered.
  defp rank(engine) do
    ranks =
      Enum.reduce(Map.keys(engine.inputs), %{}, fn path, ranks -> rank_of(engine, path, ranks) end)

    readers =
      Enum.reduce(engine.inputs, %{}, fn {path, refs}, readers ->
        Enum.reduce(refs, readers, fn {_key, _name, ref, _window}, acc ->
          Map.update(acc, ref, [path], &[path | &1])
        end)
      end)

    %{engine | ranks: ranks, readers: readers}
  end

  defp rank_of(engine, path, ranks) do
    case Map.fetch(ranks, path) do
      {:ok, _rank} ->
        ranks

      :error ->
        derived = for {_key, _name, {:derived, from}, _window} <- engine.inputs[path], do: from
        ranks = Enum.reduce(derived, ranks, &rank_of(engine, &1, &2))
        rank = derived |> Enum.map(&(Map.fetch!(ranks, &1) + 1)) |> Enum.max(fn -> 0 end)
        Map.put(ranks, path, rank)
    end
  end

  # Every stored function compiled once into the cache; a host's captured by the arity
  # `defsource` recorded (spec/02 §7).
  defp compile(engine) do
    Enum.reduce(engine.derived, engine, fn
      {path, %{elixir: text}}, engine when is_binary(text) ->
        case Cache.compile(engine.cache, text, [operations: engine.operations] ++ engine.run_opts) do
          {:ok, compiled, cache} ->
            %{
              engine
              | cache: cache,
                compiled: Map.put(engine.compiled, path, compiled.fun),
                arities: Map.put(engine.arities, path, compiled.arity)
            }

          {:error, faults, cache} ->
            %{engine | cache: cache} |> fault(path, :restricted, faults)
        end

      {path, %{function: name}}, engine ->
        {:ok, key} = Names.key(engine.functions, name)
        {module, arity} = Map.fetch!(engine.functions, key)

        # The function's atom is the one its module defines: found, never made.
        {function, ^arity, _text} =
          Enum.find(module.__derived__(), fn {f, _a, _t} ->
            Atom.to_string(f) == Names.name(name)
          end)

        %{
          engine
          | compiled: Map.put(engine.compiled, path, Function.capture(module, function, arity)),
            arities: Map.put(engine.arities, path, arity)
        }
    end)
  end

  # -- pulses (spec/02 §8.2) ---------------------------------------------------------------

  @doc """
  The sources' latest deliveries and their schemas, each by name, shown to the engine at
  the owner's monotonic millisecond `now` (spec/02 §8.2): every derived source that reads
  a source whose delivery is not the one last seen is marked, and the first mark makes the
  next pulse due `debounce` later. A source the push does not name keeps the delivery and
  the schema last shown, so an owner pushes only what changed: a push costs the
  deliveries and schemas it names, never a walk of the sources the engine reads
  (macaw_data#365).
  """
  @spec push(t(), map(), map(), integer()) :: t()
  def push(%__MODULE__{} = engine, deliveries, schemas, now) do
    engine =
      Enum.reduce(schemas, engine, fn {key, schema}, engine ->
        case read_name(engine, schemas, key) do
          {:ok, name} when schema != nil ->
            %{engine | source_schemas: Map.put(engine.source_schemas, name, schema)}

          _other ->
            engine
        end
      end)

    Enum.reduce(deliveries, engine, fn {key, delivery}, engine ->
      with {:ok, name} <- read_name(engine, deliveries, key),
           false <- same_delivery?(delivery, Map.get(engine.seen, name)) do
        %{
          engine
          | seen: Map.put(engine.seen, name, delivery),
            delivered_at: Map.put(engine.delivered_at, name, now)
        }
        |> mark({:source, name}, now)
      else
        _same_or_unread -> engine
      end
    end)
  end

  # A key of the owner's map as the name of a source some derived source reads, else
  # `:unread`. An owner keys by atom or string; a name keyed both ways is read by its
  # string, as `Names.key/2` finds it, so each name is shown once.
  defp read_name(engine, map, key) do
    name = Names.name(key)

    cond do
      not is_binary(name) -> :unread
      is_atom(key) and is_map_key(map, name) -> :unread
      is_map_key(engine.readers, {:source, name}) -> {:ok, name}
      true -> :unread
    end
  end

  # A delivery is new when it is not, value for value, the one last seen (spec/02 §8.2):
  # everything but its rows exactly (`===`, so `1` and `1.0` differ, in a served fact or
  # a retracted row alike), and its rows by the table's identity (spec/01 §1.1.2), the
  # comparison that tells an answer's change (`answered/6`). Two tables are
  # `Table.equal?/2`, their chunks' digests where both are canonical, however they are
  # chunked; any other rows are `===`. A table and a list are two forms, so a change.
  defp same_delivery?(%Delivery{rows: %Table{} = a} = x, %Delivery{rows: %Table{} = b} = y),
    do: %{x | rows: nil} === %{y | rows: nil} and Table.equal?(a, b)

  defp same_delivery?(x, y), do: x === y

  defp mark(engine, ref, now), do: mark_paths(engine, Map.get(engine.readers, ref, []), now)

  defp mark_paths(engine, [], _now), do: engine

  # The marks are held ordered as a pulse runs them, `{rank, path}` (macaw_data#346), so a
  # pulse takes the next one and never walks the sources that are not marked.
  defp mark_paths(engine, paths, now) do
    due = engine.due || now + engine.debounce

    marked =
      Enum.reduce(paths, engine.marked, fn path, marked ->
        :gb_sets.add_element({Map.fetch!(engine.ranks, path), path}, marked)
      end)

    %{engine | marked: marked, due: due}
  end

  @doc "The monotonic millisecond the next pulse is due, or `nil` (spec/02 §8.2)."
  @spec due(t()) :: integer() | nil
  def due(%__MODULE__{due: due}), do: due

  @doc """
  The due pulse run at `now`, the engine after it (spec/02 §8.2): `pulse/2`'s engine,
  without its answer.
  """
  @spec run(t(), integer()) :: t()
  def run(%__MODULE__{} = engine, now), do: engine |> pulse(now) |> elem(0)

  @doc """
  The due pulse run at `now`, and what it did (spec/02 §8.2): `{engine, %{ran: ran,
  changed: changed}}`. The marked sources run in rank order, each at most once; a changed
  answer marks its readers, which run later in the same pulse.

  - `ran` is the path of every source whose function the pulse called, in the order it
    called them, one that failed among them; a source waiting on an input, or refused in
    context, did not run.
  - `changed` is the path of every source whose output the pulse replaced, in the same
    order: each of `ran` whose answer differs from its last one (its table, watermark or
    `stale`), its new output `outputs/1`'s. A source that failed keeps its last good output,
    so it is not among them.

  The answer costs what the pulse ran, so an owner needs neither `runs/1` nor `outputs/1`
  around it to learn either (macaw_data#365). No pulse is due: the engine as it is and
  `%{ran: [], changed: []}`.
  """
  @spec pulse(t(), integer()) :: {t(), pulse()}
  def pulse(%__MODULE__{due: due} = engine, now) when is_integer(due) and now >= due do
    {engine, ran, changed} = take_marks(engine, now, [], [])
    {%{engine | due: nil}, %{ran: Enum.reverse(ran), changed: Enum.reverse(changed)}}
  end

  def pulse(%__MODULE__{} = engine, _now), do: {engine, %{ran: [], changed: []}}

  # The lowest-ranked mark taken and run, until none is left (macaw_data#346): a pulse
  # costs the sources it runs, never a walk of every derived source. A changed answer
  # marks its readers, each of a greater rank, so each runs later in the pulse, and once.
  # What ran and what changed are gathered newest first.
  defp take_marks(engine, now, ran, changed) do
    case :gb_sets.is_empty(engine.marked) do
      true ->
        {engine, ran, changed}

      false ->
        {{_rank, path}, marked} = :gb_sets.take_smallest(engine.marked)

        case compute(%{engine | marked: marked}, path, now) do
          {engine, :none} -> take_marks(engine, now, ran, changed)
          {engine, :ran} -> take_marks(engine, now, [path | ran], changed)
          {engine, :changed} -> take_marks(engine, now, [path | ran], [path | changed])
        end
    end
  end

  # One source run: its inputs gathered and windowed, checked in context, called bounded,
  # its answer held to its schema. A changed answer marks its readers. Answers the engine
  # and whether the source ran and its output changed: `:none`, `:ran` or `:changed`.
  defp compute(engine, path, now) do
    source = Map.fetch!(engine.derived, path)

    with {:ok, inputs} <- gather(engine, path),
         {:ok, engine} <- in_context(engine, path, source, inputs),
         {:ok, fun} <- function(engine, path) do
      engine = %{engine | runs: Map.update(engine.runs, path, 1, &(&1 + 1))}

      case call(source, fun, inputs, context(engine, path, source, inputs), engine.run_opts) do
        {:ok, rows} ->
          served = %{complete_until: watermark(engine, path, now), stale: stale?(engine, path)}
          answered(engine, path, source, rows, served, now)

        {:error, kind, detail} ->
          {fault(engine, path, kind, detail), :ran}
      end
    else
      :waiting -> {engine, :none}
      {:restricted, engine} -> {engine, :none}
      :no_function -> {engine, :none}
    end
  end

  # Every input in its window, its schema and its delivery, or `:waiting` while one has
  # none (spec/02 §8.2). A table is windowed as a table, on its columns, and rows as rows:
  # its rows are made at the call (`rows/1`), never here.
  defp gather(engine, path) do
    Enum.reduce_while(engine.inputs[path], {:ok, []}, fn {key, name, ref, window}, {:ok, acc} ->
      case input(engine, ref) do
        {%Delivery{} = delivery, %Schema{} = schema} ->
          rows = delivery |> subject() |> Derived.window(window, schema)
          input = %{key: key, name: name, rows: rows, schema: schema, delivery: delivery}
          {:cont, {:ok, [input | acc]}}

        _missing ->
          {:halt, :waiting}
      end
    end)
    |> case do
      {:ok, inputs} -> {:ok, Enum.reverse(inputs)}
      :waiting -> :waiting
    end
  end

  # What a window reads of a delivery: its table, or its rows as they came. A column map
  # or a tensor is read as rows, as a source's rows of those shapes always were.
  defp subject(%Delivery{rows: %Table{} = table}), do: table
  defp subject(%Delivery{rows: rows}) when is_list(rows), do: rows
  # A delivery `Delivery.new/2` built: its rows' shape is checked, so they read.
  defp subject(%Delivery{} = delivery), do: Delivery.rows!(delivery)

  defp input(engine, {:source, name}), do: {engine.seen[name], engine.source_schemas[name]}

  defp input(engine, {:derived, path}),
    do: {engine.outputs[path], Map.fetch!(engine.derived, path).schema}

  # Validated given its inputs' schemas before it first runs, and again when one of their
  # versions changes (spec/02 §8.2); a refusal is the fault `:restricted`.
  defp in_context(engine, path, source, inputs) do
    key = Enum.map(inputs, & &1.schema.version)

    result =
      case Map.fetch(engine.checked, path) do
        {:ok, {^key, result}} ->
          result

        _stale ->
          schemas = Map.new(inputs, &{&1.key, &1.schema})

          Derived.validate(source,
            inputs: schemas,
            functions: engine.functions,
            operations: engine.operations
          )
      end

    engine = %{engine | checked: Map.put(engine.checked, path, {key, result})}

    case result do
      :ok -> {:ok, engine}
      {:error, errors} -> {:restricted, fault(engine, path, :restricted, errors)}
    end
  end

  # A function of two arguments' context (spec/02 §2.3), read as its inputs are: a stored
  # function's values by its literals' rule, a host's as given. `[]` for one of one.
  defp context(engine, path, source, inputs) do
    case Map.get(engine.arities, path) do
      2 -> [Context.new(inputs, &argument_key(source, &1), value(source))]
      _one -> []
    end
  end

  defp argument_key(%{elixir: elixir}, key) when is_binary(elixir), do: Spelling.spelling(key)
  defp argument_key(_source, key), do: key

  defp value(%{elixir: elixir}) when is_binary(elixir), do: &Spelling.spelling/1
  defp value(_source), do: & &1

  defp function(engine, path) do
    case Map.fetch(engine.compiled, path) do
      {:ok, fun} -> {:ok, fun}
      :error -> :no_function
    end
  end

  # One bounded call: the whole inputs, or per identity every entity's call in one batch.
  # Here, and only here, the inputs take the form the function reads (spec/02 §2.2), once,
  # in the engine's process, so the call's bounds count the function alone: under
  # `input: :rows` a windowed table becomes its rows; under `input: :columns` rows become
  # a table, and a stored function's tables are detached from their origin.
  defp call(source, fun, inputs, context, opts) do
    case read_as(source, inputs) do
      {:ok, inputs} -> bounded(source, fun, inputs, context, opts)
      {:error, kind, detail} -> {:error, kind, detail}
    end
  end

  defp bounded(%{per: nil} = source, fun, inputs, context, opts),
    do: Sandbox.run(fun, [Derived.argument(source, inputs) | context], opts)

  defp bounded(source, fun, inputs, context, opts) do
    batch = fn -> Derived.per(source, inputs, &apply(fun, [&1 | context])) end

    case Sandbox.run(batch, [], opts) do
      {:ok, {:ok, rows}} -> {:ok, rows}
      {:ok, {:error, kind, detail}} -> {:error, kind, detail}
      {:error, kind, detail} -> {:error, kind, detail}
    end
  end

  defp read_as(%{input: :rows}, inputs), do: {:ok, rows(inputs)}

  defp read_as(%{input: :columns} = source, inputs) do
    Enum.reduce_while(inputs, {:ok, []}, fn input, {:ok, acc} ->
      case input_table(input.rows, input.schema) do
        {:ok, table} ->
          table = if stored?(source), do: Table.detached(table), else: table
          {:cont, {:ok, [%{input | rows: table} | acc]}}

        {:error, faults} ->
          {:halt, {:error, :nonconforming, {:input, input.key, faults}}}
      end
    end)
    |> case do
      {:ok, inputs} -> {:ok, Enum.reverse(inputs)}
      error -> error
    end
  end

  defp stored?(%{elixir: elixir}), do: is_binary(elixir)

  # An input's rows as a table: a table as it is; rows (a list delivery, or a request
  # window's finished rows) packed under the input's schema, a column a field, named by
  # its string, in name order, each read by either spelling. Rows that do not pack are
  # `Table.new/2`'s faults, each at a field and an index, never a value.
  defp input_table(%Table{} = table, _schema), do: {:ok, table}

  defp input_table(rows, %Schema{fields: fields}) when is_list(rows) do
    Table.new(
      for {name, %{type: type}} <- Enum.sort(fields),
          do: {name, type, Enum.map(rows, &Table.get(&1, name))}
    )
  end

  defp rows(inputs), do: Enum.map(inputs, &%{&1 | rows: input_rows(&1.rows)})

  # A table always answers its rows.
  defp input_rows(%Table{} = table), do: Table.rows!(table)
  defp input_rows(rows) when is_list(rows), do: rows

  # -- answers and faults (spec/02 §8.3) ---------------------------------------------------

  defp answered(engine, path, source, rows, served, now) do
    case Derived.conform(source, rows) do
      {:ok, conformed} ->
        table = output(source.schema, conformed)
        previous = engine.outputs[path]

        # The answer's identity is its table's (spec/01 §1.1.2): two canonical tables
        # compare their chunks' digests. A change of the watermark or of `stale` alone is
        # a changed answer (spec/02 §8.6, §8.7).
        changed? =
          previous == nil or not Table.equal?(previous.rows, table) or
            previous.served.complete_until !== served.complete_until or
            previous.served.stale !== served.stale

        delivery =
          Delivery.new!(table,
            schema: Schema.version(source.schema),
            served: [complete_until: served.complete_until, stale: served.stale]
          )

        engine = %{
          engine
          | outputs: Map.put(engine.outputs, path, if(changed?, do: delivery, else: previous)),
            faults: Map.delete(engine.faults, path)
        }

        if changed?,
          do: {mark(engine, {:derived, path}, now), :changed},
          else: {engine, :ran}

      {:error, detail} ->
        {fault(engine, path, :nonconforming, detail), :ran}
    end
  end

  # An answer packed once, under its schema: a column a field, by its name's string, of
  # its type, in name order, `nil` where a row lacks it (spec/02 §8.4). The rows
  # conformed, so they pack.
  defp output(_schema, %Table{} = table), do: table

  defp output(%Schema{fields: fields}, rows) do
    columns =
      for {name, %{type: type}} <- Enum.sort(fields),
          do: {name, type, Enum.map(rows, &Map.get(&1, name))}

    {:ok, table} = Table.new(columns)
    table
  end

  # -- stale (spec/02 §8.7) ----------------------------------------------------------------

  # Stale when any input's delivery is (macaw_data#148): its rows are in the answer. An
  # idle input counts, unlike in the watermark: a source that keeps serving its last good
  # answer delivers nothing new, so it goes idle, and leaving it out would draw stale rows
  # as live.
  defp stale?(engine, path) do
    Enum.any?(engine.inputs[path], fn {_key, _name, ref, _window} ->
      {delivery, _schema} = input(engine, ref)
      delivery.served.stale
    end)
  end

  # -- watermarks (spec/02 §8.6) -----------------------------------------------------------

  # The minimum of the inputs' complete_until, each capped by its request window's upper
  # bound, an idle input left out unless every input is; `nil` when an input claims
  # nothing or the claims can't be compared.
  defp watermark(engine, path, now) do
    claims =
      for {_key, _name, ref, window} <- engine.inputs[path] do
        {delivery, _schema} = input(engine, ref)
        {capped(delivery.served.complete_until, window), idle?(engine, ref, now)}
      end

    claims
    |> Enum.reject(fn {_claim, idle?} -> idle? end)
    |> case do
      [] -> claims
      active -> active
    end
    |> Enum.map(&elem(&1, 0))
    |> minimum()
  end

  defp capped(nil, _window), do: nil

  defp capped(claim, %{window: [_from, to]}) when to != nil,
    do: if(Window.position(to) < Window.position(claim), do: to, else: claim)

  defp capped(claim, _window), do: claim

  defp idle?(engine, {:source, name}, now) do
    case {Map.fetch(engine.idle_after, name), Map.fetch(engine.delivered_at, name)} do
      {{:ok, after_ms}, {:ok, at}} -> now - at >= after_ms
      _never -> false
    end
  end

  defp idle?(_engine, {:derived, _path}, _now), do: false

  defp minimum(claims) do
    kinds = claims |> Enum.map(&kind/1) |> Enum.uniq()

    if nil in claims or length(kinds) != 1,
      do: nil,
      else: Enum.min_by(claims, &Window.position/1)
  end

  defp kind(claim) when is_number(claim), do: :number
  defp kind(%module{}), do: module
  defp kind(_other), do: :other

  # The last good output stays, and nothing is marked: the pulse stops here.
  defp fault(engine, path, kind, detail),
    do: %{engine | faults: Map.put(engine.faults, path, %{kind: kind, detail: detail})}

  # -- reading it (spec/02 §8.4) -----------------------------------------------------------

  @doc """
  Every derived source's last good output by path, a `%Macaw.Data.Delivery{}` naming its
  output schema's version, its rows a `Macaw.Data.Table` packed once under that schema
  (spec/02 §8.2).
  """
  @spec outputs(t()) :: %{path() => Delivery.t()}
  def outputs(%__MODULE__{outputs: outputs}), do: outputs

  @doc "The sources some derived source reads, sorted."
  @spec sources_read(t()) :: [String.t()]
  def sources_read(%__MODULE__{inputs: inputs}) do
    inputs
    |> Map.values()
    |> List.flatten()
    |> Enum.flat_map(fn
      {_key, _name, {:source, source}, _window} -> [source]
      _other -> []
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc "Every derived source's output schema, by path."
  @spec schemas(t()) :: %{path() => Schema.t()}
  def schemas(%__MODULE__{derived: derived}),
    do: Map.new(derived, fn {path, source} -> {path, source.schema} end)

  @doc """
  Every derived source's state by path (spec/02 §8.3): `:loading` before its first
  answer, `:live` after, and `{:down, {:derived, id, kind}}` while it fails.
  """
  @spec status(t()) :: %{path() => :loading | :live | {:down, term()}}
  def status(%__MODULE__{} = engine) do
    Map.new(engine.derived, fn {path, source} ->
      state =
        case {Map.fetch(engine.faults, path), Map.has_key?(engine.outputs, path)} do
          {{:ok, %{kind: kind}}, _output} -> {:down, {:derived, source.id, kind}}
          {:error, true} -> :live
          {:error, false} -> :loading
        end

      {path, state}
    end)
  end

  @doc "Every failing derived source's fault by path, `%{kind: kind, detail: detail}`."
  @spec faults(t()) :: %{path() => fault()}
  def faults(%__MODULE__{faults: faults}), do: faults

  @doc "How many times each derived source has run, by path."
  @spec runs(t()) :: %{path() => non_neg_integer()}
  def runs(%__MODULE__{} = engine),
    do: Map.new(engine.derived, fn {path, _source} -> {path, Map.get(engine.runs, path, 0)} end)

  @doc "As `source/3` with no options."
  @spec source(t(), list()) :: {:ok, Output.t()} | {:error, [{list(), term()}, ...]}
  def source(engine, path), do: source(engine, path, [])

  @doc """
  The derived source at `path` as a `Macaw.Data.Source` (spec/02 §8.5): `{:ok, output}`,
  a `%Macaw.Data.Derived.Output{}` over its last good output and its output schema.
  `viewer_independent:` is the owner's to declare (`false`): the engine sees its inputs'
  deliveries, not their descriptions. A path the engine does not define is `{:error,
  [{[:path], :unknown_path}]}`, and an option it does not take `{[key], :unknown_key}`
  (spec/00 §5); `source!/3` answers the output or raises.
  """
  @spec source(t(), list(), keyword()) :: {:ok, Output.t()} | {:error, [{list(), term()}, ...]}
  def source(%__MODULE__{} = engine, path, opts) when is_list(path) do
    path = Enum.map(path, &Names.name/1)

    with {:ok, opts} <- Macaw.Data.Options.known(opts, viewer_independent: false) do
      case Map.fetch(engine.derived, path) do
        {:ok, %{schema: schema}} ->
          {:ok,
           %Output{
             schema: schema,
             delivery: Map.get(engine.outputs, path),
             viewer_independent: opts[:viewer_independent]
           }}

        :error ->
          {:error, [{[:path], :unknown_path}]}
      end
    end
  end

  @doc "As `source/3`, the output alone, raising `Macaw.Data.Error` naming the faults."
  @spec source!(t(), list(), keyword()) :: Output.t()
  def source!(%__MODULE__{} = engine, path, opts \\ []) do
    case source(engine, path, opts) do
      {:ok, output} ->
        output

      {:error, faults} ->
        raise Macaw.Data.Error, reason: faults, what: "not a derived source of the engine"
    end
  end
end
