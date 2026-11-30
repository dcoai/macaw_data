defmodule Macaw.Data.Test.Managers do
  @moduledoc false
  # A small host of source managers for the tests (spec/01 §6.4.6), standing in for the
  # pages that subscribe readers in macaw_live: a supervisor and a manual clock started
  # under the test, readers subscribed from the test's processes, and a manager's work
  # waited on by asking it, never by a sleep.

  import ExUnit.Callbacks, only: [start_supervised!: 2]

  alias Macaw.Data.Clock.Manual
  alias Macaw.Data.Delivery
  alias Macaw.Data.Manager
  alias Macaw.Data.Manager.Reader
  alias Macaw.Data.Source.Request
  alias Macaw.Data.Test.Series

  @doc false
  # A supervisor of the test's own, started with `opts`, and a manual clock at the
  # series' instant. The clock first, so it stops last: the managers arm their linger on
  # it as their readers leave.
  def start(opts \\ []) do
    sup = :"Elixir.Macaw.Data.Test.Managers.S#{System.unique_integer([:positive])}"
    clock = start_supervised!({Manual, at: Series.now()}, id: {:clock, sup})
    start_supervised!({Manager.Supervisor, Keyword.put(opts, :name, sup)}, id: sup)
    %{sup: sup, clock: clock}
  end

  @doc false
  # The manager of `name`'s `entry` for `request`, started when none runs, on the test's
  # clock: `{key, pid}`.
  def ensure(%{sup: sup, clock: clock}, name, entry, %Request{} = request, opts \\ []) do
    key = Manager.key(name, entry, request, Keyword.get(opts, :independent, true))

    {:ok, pid} =
      Manager.ensure(
        sup,
        key,
        [entry: entry, params: request.params, as_of: request.as_of, clock: {Manual, clock}] ++
          Keyword.delete(opts, :independent)
      )

    {key, pid}
  end

  @doc false
  # This process's reader `reader` subscribed to `request`'s window of the manager `pid`
  # of `key`, waited for until the manager tells it: its status.
  def subscribe(key, pid, reader, %Request{} = request) do
    :ok = Manager.subscribe(pid, {self(), reader}, request.window, request.budget)
    told(key, reader)
  end

  @doc false
  # The status the manager of `key` tells `reader` of, the first time it does.
  def told(key, reader) do
    receive do
      {:macaw_data, :source, ^key, %{^reader => status}} -> status
    end
  end

  @doc false
  # The window `request` asks of `name`, as a host's reader reads it: from the manager's
  # table when held, else subscribed, waited for until told, read, and left.
  def window(host, name, entry, %Request{} = request, opts \\ []) do
    {key, pid} = ensure(host, name, entry, request, opts)

    case Reader.read(host.sup, key, request) do
      {_status, %Delivery{} = delivery} ->
        {:ok, delivery}

      {_status, nil} ->
        reader = make_ref()
        status = subscribe(key, pid, reader, request)
        answer = Reader.read(host.sup, key, request)
        :ok = Manager.unsubscribe(pid, {self(), reader})

        case {status, answer} do
          {_status, {_read, %Delivery{} = delivery}} -> {:ok, delivery}
          {{:down, reason}, _answer} -> {:error, reason}
          {status, _answer} -> {:error, status}
        end
    end
  end

  @doc false
  # The manager `pid` idle: no turn running and no work asked, every message sent to it
  # before this call taken first.
  def settle(pid) do
    {:ok, info} = Manager.info(pid, :infinity)

    if info.turns == [] and not info.work do
      :ok
    else
      :erlang.yield()
      settle(pid)
    end
  end

  @doc false
  # The first message matching `pattern` (a guard allowed, `pattern when guard`), its
  # variables bound in the caller as `assert_receive` binds them: a wait on a message that
  # is certain to come, with no clock (macaw_live#88). A message that never comes is the
  # test's timeout's to report.
  defmacro await(pattern) do
    {match, guard} =
      case pattern do
        {:when, _meta, [match, guard]} -> {match, guard}
        match -> {match, true}
      end

    vars = bound(match)

    quote do
      {message, unquote(vars)} =
        receive do
          unquote(match) = message when unquote(guard) -> {message, unquote(vars)}
        end

      message
    end
  end

  # The variables a pattern binds: neither pinned, nor `_`-prefixed.
  defp bound(match) do
    {_ast, vars} =
      Macro.prewalk(match, [], fn
        {:^, _meta, [_pinned]}, acc ->
          {:pinned, acc}

        {name, _meta, context} = var, acc when is_atom(name) and is_atom(context) ->
          if String.starts_with?(Atom.to_string(name), "_"),
            do: {var, acc},
            else: {var, [var | acc]}

        node, acc ->
          {node, acc}
      end)

    vars |> Enum.reverse() |> Enum.uniq_by(fn {name, _meta, context} -> {name, context} end)
  end

  @doc false
  # `holds?` true, asked again until it is: a wait on a state that is certain to come,
  # with no clock.
  def until(holds?) do
    if holds?.() do
      :ok
    else
      :erlang.yield()
      until(holds?)
    end
  end
end
