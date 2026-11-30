defmodule Macaw.Data.ManagersSupervisorTest do
  # The managers' supervisor and what a manager is given rather than built in (spec/01
  # §6.4.6, #450, #461): no macaw_live runs, and the moved code names none of it.
  use ExUnit.Case, async: true

  doctest Macaw.Data.Manager.Budget
  doctest Macaw.Data.Manager.Supervisor

  import Macaw.Data.Test.Managers

  alias Macaw.Data.Clock.Manual
  alias Macaw.Data.Manager
  alias Macaw.Data.Source.Request
  alias Macaw.Data.Test.{Series, Topics}

  defp flush(tag) do
    receive do
      message when elem(message, 0) == tag -> [message | flush(tag)]
    after
      0 -> []
    end
  end

  # A reader of this process subscribed to the last hour of the series, held: the
  # manager's key and pid, every read it made so far taken.
  defp held(host, entry) do
    now = Series.now()
    request = Request.new!(window: [DateTime.add(now, -3_600, :second), now], now: now)
    {key, pid} = ensure(host, "series", entry, request)
    assert subscribe(key, pid, :reader, request) == :live
    settle(pid)
    _reads = flush(:series)
    {key, pid}
  end

  @tag verifies: "managers-process-supervisor"
  test "macaw_data's own supervisor runs a named source's manager, its children named from its name" do
    host = start()
    entry = {%Series{n: 20_000, notify: self()}, nil}
    {key, pid} = held(host, entry)

    assert {:ok, ^pid, _table} = Manager.lookup(host.sup, key)

    for child <- [:registry, :managers, :tasks, :tables],
        do: assert(is_pid(Process.whereis(Manager.Supervisor.child(host.sup, child))))

    assert [{_id, ^pid, :worker, _modules}] =
             DynamicSupervisor.which_children(Manager.Supervisor.child(host.sup, :managers))

    refute Code.ensure_loaded?(Macaw.Live.Supervisor)
  end

  @tag verifies: ["managers-process-supervisor", "managers-process-readers"]
  test "its child spec is a supervisor's under the name given; a manager's published status is read by its key without calling it, and info/1 asks it at its default bound" do
    assert %{id: :managers, type: :supervisor, start: {Manager.Supervisor, :start_link, _}} =
             Manager.Supervisor.child_spec(name: :managers)

    host = start()
    entry = {%Series{n: 20_000, notify: self()}, nil}
    {key, pid} = held(host, entry)

    :ok = :sys.suspend(pid, :infinity)
    assert Manager.Reader.status(host.sup, key) == :live
    :ok = :sys.resume(pid, :infinity)

    other = Manager.key("other", entry, Request.new!(now: Series.now()), true)
    assert Manager.Reader.status(host.sup, other) == :loading
    assert {:ok, %{key: ^key, status: :live}} = Manager.info(pid)
  end

  @tag verifies: "managers-process-supervisor"
  test "options it can't use are every fault at once, by key" do
    assert Manager.Supervisor.start_link(:nope) == {:error, [{[], {:type, :keyword}}]}

    assert {:error, faults} =
             Manager.Supervisor.start_link(
               memory: 0,
               detectors: %{"s" => {String, []}},
               notify: {String, nil},
               told?: :yes,
               grace: -1,
               nope: 1
             )

    assert faults == [
             {[:detectors, "s"], {:type, Macaw.Data.Source.Detector}},
             {[:grace], {:type, :non_neg_integer}},
             {[:memory], {:type, :pos_integer}},
             {[:name], :required},
             {[:nope], :unknown_key},
             {[:notify], {:type, :notify}},
             {[:told?], {:type, :function}},
             {[:topic], :required}
           ]

    assert Manager.Supervisor.start_link(name: :nope, detectors: [], topic: "t") ==
             {:error, [{[:detectors], {:type, :map}}, {[:topic], {:type, :function}}]}
  end

  @tag verifies: "managers-process-notify"
  test "a manager subscribes to its source's topic through the transport given, and reads what a change notice names" do
    topics = :"Elixir.Macaw.Data.ManagersSupervisorTest.T#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: topics})
    host = start(notify: {Topics, topics}, topic: &("source:" <> &1))
    entry = {%Series{n: 20_000, notify: self()}, nil}
    {_key, pid} = held(host, entry)

    assert [{^pid, nil}] = Registry.lookup(topics, "source:series")

    Topics.broadcast(topics, "source:series", {:macaw_data, :changed, "series", :all})
    settle(pid)
    assert [_one | _reads] = flush(:series)

    # Another source's notice reads nothing.
    Topics.broadcast(topics, "source:series", {:macaw_data, :changed, "other", :all})
    settle(pid)
    assert flush(:series) == []
  end

  @tag verifies: "managers-process-notify"
  test "a source told? says its owner tells is never polled, and one it doesn't is polled every tick" do
    entry = {%Series{n: 20_000, notify: self()}, nil}

    told = start(told?: fn {%Series{}, nil} -> true end)
    {_key, pid} = held(told, entry)
    Manual.advance(told.clock, 1_000)
    settle(pid)
    assert flush(:series) == []

    polled = start()
    {_key, pid} = held(polled, entry)
    Manual.advance(polled.clock, 1_000)
    settle(pid)
    assert [{:series, _rows, _window}] = flush(:series)
  end

  # The moved code's files: the manager, its parts and its supervisor.
  defp moved, do: ["lib/macaw/data/manager.ex" | Path.wildcard("lib/macaw/data/manager/**/*.ex")]

  defp named(text), do: Regex.scan(~r/\b(Phoenix|Macaw\.Live)\b/, text) |> Enum.map(&hd/1)

  @tag verifies: "managers-process-no-live"
  test "no module of the moved code names Phoenix or macaw_live's modules, and the check sees a planted one" do
    assert length(moved()) >= 6
    for file <- moved(), do: assert(named(File.read!(file)) == [], file)

    assert named("alias Macaw.Live.Edge") == ["Macaw.Live"]
    assert named("Phoenix.PubSub.subscribe(pubsub, topic)") == ["Phoenix"]
    assert named("macaw_live's manager, Macaw.LiveView") == []
  end
end
