defmodule Macaw.Data.Manager.Supervisor do
  @moduledoc """
  The source managers' supervisor (spec/01 §6.4.6, #461): everything a host's source
  managers run under. Moved from macaw_live's supervisor with the managers
  (dco-tek/macaw/macaw#478 decision 6a, #450), so a headless pipeline runs a named
  source's manager with no macaw_live.

  **The library starts no process of its own.** A host adds one, names it, and passes the
  name wherever a manager is used (`Macaw.Data.Manager.ensure/3`, `lookup/2`,
  `Macaw.Data.Manager.Reader.read/3`):

      children = [{Macaw.Data.Manager.Supervisor, name: MyApp.Managers}]

  Its children, `:one_for_one`, each named from the name given (`child/2`):

    * `<name>.Registry`, a `Registry` of unique keys: each manager under `{:manager, key}`
      with its table. Its meta holds the options every manager reads: `memory`,
      `detectors`, `notify`, `topic` and `told?`. Nothing is held anywhere else, so two
      supervisors never share a manager, a budget or an option;
    * `<name>.Managers`, a `DynamicSupervisor` of the managers, `:transient`;
    * `<name>.Tasks`, a `Task.Supervisor` of the managers' turns (spec/01 §6.4.6);
    * `<name>.Tables`, the heir of every manager's table, which keeps it a grace past
      the manager's end, and the owner of the memory budget's table, `<name>.Budget`.
  """

  use Supervisor

  alias Macaw.Data.Manager.{Budget, Tables}

  @defaults [
    memory: nil,
    detectors: %{},
    notify: nil,
    topic: nil,
    told?: nil,
    grace: 60_000
  ]

  @typedoc "What `start_link/1` answers for options it can't use."
  @type fault :: Macaw.Layers.Fault.t()

  @doc """
  Starts the supervisor: `{:ok, pid}`, or `{:error, faults}` with every fault of its
  options at once, by key. Options:

    * `name:`, required, an atom: its registered name, every child's derived from it;
    * `memory:`, the bytes the managers may hold together (spec/01 §6.4.6), a positive
      integer, `nil` (no budget) by default;
    * `detectors:`, a source's name to its change detector (spec/01 §5): `{module, opts}`
      or `{module, opts, every: ms}` of a module implementing
      `Macaw.Data.Source.Detector`, `%{}` by default;
    * `notify:`, the change transport a manager subscribes through, `{module, arg}` of a
      loaded module exporting `subscribe/2` (`module.subscribe(arg, topic)`), `nil` (none)
      by default; and `topic:`, a function of a source's name to its topic there, required
      with `notify:`. A manager subscribes, when it starts, to its source's topic, and a
      change notice is `{:macaw_data, :changed, name, what}` on it;
    * `told?:`, a function of a source's entry to whether its owner tells its manager when
      it has an answer (a derived output's), so a read it answered `{:error, :loading}`
      waits for that notice rather than drawing its readers down, and it is never polled;
      `fn _ -> false end` by default;
    * `grace:`, how long a manager's table outlives it, 60,000 ms by default.

  Faults: `{[:name], :required}`, `{[:name], {:type, :atom}}`, `{[key], :unknown_key}`,
  `{[:memory], {:type, :pos_integer}}`, `{[:detectors], {:type, :map}}`,
  `{[:detectors, name], {:type, Macaw.Data.Source.Detector}}`, `{[:notify], {:type,
  :notify}}`, `{[:topic], {:type, :function}}` (`{[:topic], :required}` with a `notify:`),
  `{[:told?], {:type, :function}}` and `{[:grace], {:type, :non_neg_integer}}`. Options
  that aren't a keyword list are `{[], {:type, :keyword}}`.
  """
  @spec start_link(term()) :: {:ok, pid()} | {:error, [fault(), ...] | term()}
  def start_link(opts) do
    with {:ok, opts} <- options(opts) do
      Supervisor.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
    end
  end

  @doc "Its child spec, for a host's tree: a supervisor, its id the name given."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @doc """
  The name of one of the supervisor's children, derived from its name: `:registry`,
  `:managers`, `:tasks`, `:tables`, or `:budget`, the budget's table.

      iex> Macaw.Data.Manager.Supervisor.child(MyApp.Managers, :registry)
      MyApp.Managers.Registry
      iex> Macaw.Data.Manager.Supervisor.child(MyApp.Managers, :managers)
      MyApp.Managers.Managers
      iex> Macaw.Data.Manager.Supervisor.child(MyApp.Managers, :tasks)
      MyApp.Managers.Tasks
      iex> Macaw.Data.Manager.Supervisor.child(MyApp.Managers, :tables)
      MyApp.Managers.Tables
      iex> Macaw.Data.Manager.Supervisor.child(MyApp.Managers, :budget)
      MyApp.Managers.Budget
  """
  # The suffixes are strings: this module aliases `Tables` and `Budget`, and an alias
  # would expand into the name (`<name>.Macaw.Data.Manager.Tables`, #464).
  @spec child(atom(), :registry | :managers | :tasks | :tables | :budget) :: atom()
  def child(name, :registry), do: Module.concat(name, "Registry")
  def child(name, :managers), do: Module.concat(name, "Managers")
  def child(name, :tasks), do: Module.concat(name, "Tasks")
  def child(name, :tables), do: Module.concat(name, "Tables")
  def child(name, :budget), do: Module.concat(name, "Budget")

  @doc """
  One of the options the supervisor `name` was started with, as every manager reads it:
  `:memory`, `:detectors`, `:notify`, `:topic` or `:told?`, its default when not given.
  """
  @spec option(atom(), :memory | :detectors | :notify | :topic | :told?) :: term()
  def option(name, key) when key in [:memory, :detectors, :notify, :topic, :told?] do
    case Registry.meta(child(name, :registry), key) do
      {:ok, value} -> value
      :error -> default(key)
    end
  end

  defp default(:told?), do: &never/1
  defp default(key), do: Keyword.fetch!(@defaults, key)

  defp never(_entry), do: false

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)

    children = [
      {Registry,
       keys: :unique,
       name: child(name, :registry),
       meta: [
         memory: Keyword.fetch!(opts, :memory),
         detectors: Keyword.fetch!(opts, :detectors),
         notify: Keyword.fetch!(opts, :notify),
         topic: Keyword.fetch!(opts, :topic),
         told?: Keyword.fetch!(opts, :told?) || (&never/1)
       ]},
      {DynamicSupervisor, name: child(name, :managers), strategy: :one_for_one},
      {Task.Supervisor, name: child(name, :tasks)},
      # The heir of every manager's table, started before any manager.
      {Tables,
       name: child(name, :tables), budget: Budget.table(name), grace: Keyword.fetch!(opts, :grace)}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  # The options with their defaults, or every fault at once.
  defp options(opts) do
    if is_list(opts) and Keyword.keyword?(opts) do
      faults =
        unknown(opts) ++
          name(opts) ++
          memory(opts[:memory]) ++
          detectors(Keyword.get(opts, :detectors, %{})) ++
          notify(opts[:notify], opts[:topic]) ++
          function(:told?, opts[:told?]) ++
          grace(Keyword.get(opts, :grace, 60_000))

      case Macaw.Layers.Fault.sort(faults) do
        [] -> {:ok, Keyword.merge(@defaults, opts)}
        faults -> {:error, faults}
      end
    else
      {:error, [{[], {:type, :keyword}}]}
    end
  end

  defp unknown(opts) do
    for {key, _value} <- opts,
        key != :name and not Keyword.has_key?(@defaults, key),
        do: {[key], :unknown_key}
  end

  defp name(opts) do
    case Keyword.fetch(opts, :name) do
      {:ok, name} when is_atom(name) and name not in [nil, true, false] -> []
      {:ok, _other} -> [{[:name], {:type, :atom}}]
      :error -> [{[:name], :required}]
    end
  end

  defp memory(nil), do: []
  defp memory(bytes) when is_integer(bytes) and bytes > 0, do: []
  defp memory(_other), do: [{[:memory], {:type, :pos_integer}}]

  defp grace(ms) when is_integer(ms) and ms >= 0, do: []
  defp grace(_other), do: [{[:grace], {:type, :non_neg_integer}}]

  defp function(_key, nil), do: []
  defp function(_key, fun) when is_function(fun, 1), do: []
  defp function(key, _other), do: [{[key], {:type, :function}}]

  defp notify(nil, topic), do: function(:topic, topic)

  defp notify({module, _arg}, topic) when is_atom(module) do
    transport =
      if Code.ensure_loaded?(module) and Macaw.Layers.Callback.exported?(module, :subscribe, 2),
        do: [],
        else: [{[:notify], {:type, :notify}}]

    topic = if topic == nil, do: [{[:topic], :required}], else: function(:topic, topic)
    transport ++ topic
  end

  defp notify(_other, topic), do: [{[:notify], {:type, :notify}} | function(:topic, topic)]

  # The change detectors by source name (spec/01 §5): each `{module, opts}` or `{module,
  # opts, [every: ms]}` of a loaded module exporting the detector behavior's callbacks.
  defp detectors(detectors) when is_map(detectors) and not is_struct(detectors) do
    for {name, given} <- detectors, not detector?(name, given) do
      {[:detectors, name], {:type, Macaw.Data.Source.Detector}}
    end
  end

  defp detectors(_detectors), do: [{[:detectors], {:type, :map}}]

  defp detector?(name, {module, opts}) when is_binary(name),
    do: detector_module?(module) and Keyword.keyword?(opts)

  defp detector?(name, {module, opts, extra}) when is_binary(name) and is_list(extra) do
    detector_module?(module) and Keyword.keyword?(opts) and Keyword.keyword?(extra) and
      Enum.all?(extra, fn
        {:every, ms} -> is_integer(ms) and ms > 0
        _other -> false
      end)
  end

  defp detector?(_name, _given), do: false

  defp detector_module?(module) do
    is_atom(module) and Code.ensure_loaded?(module) and
      Enum.all?([init: 3, detect: 2, sees: 1], fn {fun, arity} ->
        Macaw.Layers.Callback.exported?(module, fun, arity)
      end)
  end
end
