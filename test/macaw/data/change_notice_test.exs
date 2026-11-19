defmodule Macaw.Data.ChangeNoticeTest do
  @moduledoc """
  A change notice says what changed (macaw_data#403, #398, spec/01 §5.1, §2.1, §9): a range,
  identities or everything; `concerns?/2` says, without I/O, whether it concerns a reader;
  a description declares what its pushes see, a starting cost and (reserved) a chunking;
  the conformance kit holds a pushing source to its `sees`.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.Schema
  alias Macaw.Data.Source.{Change, Conformance, Description, Request}

  doctest Macaw.Data.Source.Change

  @t0 ~U[2026-01-01 00:00:00Z]

  # -- the notice ----------------------------------------------------------------------------

  @tag verifies: ["change-notice", "sources-change-notice"]
  test "new/2 builds each kind and refuses what it can't use, every fault at once" do
    assert Change.new(:services, {:range, 10, 20}) == {:ok, Change.range(:services, 10, 20)}
    assert Change.new(:services, {:range, nil, @t0}) == {:ok, Change.range(:services, nil, @t0)}

    assert Change.new(:services, {:identities, [1, 2]}) ==
             {:ok, Change.identities(:services, [1, 2])}

    assert Change.new(:services, :all) == {:ok, Change.all(:services)}
    assert %Change{source: :services, what: {:range, 10, 20}} = Change.range(:services, 10, 20)

    assert Change.new(:s, {:range, 10, @t0}) == {:error, [{[:what], {:type, :range}}]}
    assert Change.new(:s, {:range, "a", nil}) == {:error, [{[:what], {:type, :range}}]}
    assert Change.new(:s, {:range, 20, 10}) == {:error, [{[:what], {:window, :inverted}}]}
    assert Change.new(:s, {:identities, :one}) == {:error, [{[:what], {:type, :identities}}]}
    assert Change.new(:s, :some) == {:error, [{[:what], {:type, :what}}]}
  end

  defp value_gen(:number), do: one_of([integer(-50..50), float(min: -50.0, max: 50.0)])

  defp value_gen(:time),
    do:
      bind({integer(-50..50), member_of([:utc, :naive, :date])}, fn
        {m, :utc} -> constant(DateTime.add(@t0, m, :hour))
        {m, :naive} -> constant(@t0 |> DateTime.add(m, :hour) |> DateTime.to_naive())
        {m, :date} -> constant(Date.add(~D[2026-01-01], div(m, 24)))
      end)

  defp bound_gen(type), do: one_of([value_gen(type), constant(nil)])

  defp ordered(a, b) do
    if a != nil and b != nil and Macaw.Data.Window.compare(a, b) == :gt, do: [b, a], else: [a, b]
  end

  defp p(nil, _side), do: nil
  defp p(v, _side), do: Macaw.Data.Window.position(v)

  # Whether some value lies in [from, to) and in [a, b], by positions on the instant scale.
  defp meets?([from, to], nil), do: from == nil or to == nil or p(from, :lo) < p(to, :hi)

  defp meets?([from, to], [a, b]) do
    lo = Enum.max(Enum.reject([p(from, :lo), p(a, :lo)], &is_nil/1), fn -> nil end)
    {to, b} = {p(to, :hi), p(b, :hi)}

    cond do
      from != nil and to != nil and p(from, :lo) >= to -> false
      a != nil and b != nil and p(a, :lo) > b -> false
      true -> (to == nil or lo == nil or lo < to) and (b == nil or lo == nil or lo <= b)
    end
  end

  @tag verifies: ["change-concerns", "sources-change-notice"]
  property "a range concerns exactly the windows and requests it meets; all and identities every one" do
    check all(
            type <- member_of([:number, :time]),
            {f, t} <- {bound_gen(type), bound_gen(type)},
            {a, b} <- {bound_gen(type), bound_gen(type)},
            whole? <- boolean()
          ) do
      [f, t] = ordered(f, t)
      window = if whole?, do: nil, else: ordered(a, b)
      change = Change.range(:s, f, t)
      expected = meets?([f, t], window)
      request = Request.new!(window: window, now: @t0)

      assert Change.concerns?(change, window) == expected
      assert Change.concerns?(change, request) == expected
      assert Change.concerns?(change, {:s, request}) == expected
      refute Change.concerns?(change, {:other, window})

      for change <- [Change.all(:s), Change.identities(:s, [1])] do
        assert Change.concerns?(change, window) and Change.concerns?(change, request)
        refute Change.concerns?(change, {:other, request})
      end
    end
  end

  @tag verifies: ["change-concerns", "sources-change-notice"]
  test "a range is half open: its end concerns nothing, a window's end does" do
    change = Change.range(:s, 10, 20)
    assert Change.concerns?(change, [20, 30]) == false
    assert Change.concerns?(change, [0, 10]) == true
    assert Change.concerns?(change, [19.5, 19.5]) == true
    assert Change.concerns?(Change.range(:s, 10, 10), nil) == false

    day = Change.range(:s, ~D[2026-01-01], ~N[2026-01-02 00:00:00])
    assert Change.concerns?(day, [DateTime.add(@t0, 23, :hour), nil])
    refute Change.concerns?(day, [DateTime.add(@t0, 24, :hour), nil])
  end

  # -- the declarations ------------------------------------------------------------------------

  defp schema,
    do:
      Schema.new!(%{
        t: %{type: :number, window: true},
        id: %{type: :number, identity: true},
        v: %{type: :number}
      })

  @tag verifies: ["description-declarations", "sources-description"]
  test "sees, cost and chunking default to nil, take what they declare and refuse the rest" do
    {:ok, d} = Description.new(schema: schema())
    assert {d.sees, d.cost, d.chunking} == {nil, nil, nil}
    refute Description.sees?(d, :inserts)

    for {sees, kinds} <- [
          {:inserts, [:inserts]},
          {[:inserts, :updates], [:inserts, :updates]},
          {[:updates, :inserts], [:inserts, :updates]},
          {:all, [:inserts, :updates, :deletes]}
        ] do
      {:ok, d} = Description.new(schema: schema(), sees: sees)

      for kind <- [:inserts, :updates, :deletes],
          do: assert(Description.sees?(d, kind) == kind in kinds)
    end

    {:ok, d} = Description.new(schema: schema(), cost: [call: 400, row: 0.5])
    assert d.cost == %{call: 400, row: 0.5}
    {:ok, d} = Description.new(schema: schema(), cost: %{call: 0, row: 2})
    assert d.cost == %{call: 0, row: 2}

    assert Description.new(
             schema: schema(),
             sees: [:deletes],
             cost: %{call: -1, row: 1},
             chunking: "host"
           ) ==
             {:error,
              [
                {[:chunking], :reserved},
                {[:cost], {:type, :cost}},
                {[:sees], {:type, :sees}}
              ]}

    assert Description.new(schema: schema(), cost: [call: 1], sees: :updates) ==
             {:error, [{[:cost], {:type, :cost}}, {[:sees], {:type, :sees}}]}
  end

  # -- the kit's check --------------------------------------------------------------------------

  defmodule Seeing do
    @moduledoc """
    A pushing source over `%{t, id, v}` rows, `id` its identity, declaring `sees`, whose
    `emit/1` pushes the one increment its `change` names.
    """
    @behaviour Macaw.Data.Source

    alias Macaw.Data.{Delivery, Schema}
    alias Macaw.Data.Source.{Description, Push}

    defstruct [:agent, :sees, :change]

    def new(sees, change) do
      {:ok, agent} = Agent.start_link(fn -> %{subscribers: %{}} end)
      %__MODULE__{agent: agent, sees: sees, change: change}
    end

    def schema,
      do:
        Schema.new!(%{
          t: %{type: :number, window: true},
          id: %{type: :number, identity: true},
          v: %{type: :number}
        })

    @impl true
    def describe(%__MODULE__{sees: sees}, _context),
      do: {:ok, Description.new!(schema: schema(), supports: [:push], sees: sees)}

    @impl true
    def fetch(%__MODULE__{agent: agent}, request) do
      position = Agent.get(agent, &Map.get(&1.subscribers, request.subscription, {nil, 0}))

      Delivery.new([%{t: 1, id: 1, v: 1}, %{t: 2, id: 2, v: 2}],
        schema: Schema.version(schema()),
        served: [resolution: 1, position: if(request.subscription, do: elem(position, 1))]
      )
    end

    @impl true
    def subscribe(%__MODULE__{agent: agent}, pid) do
      ref = make_ref()
      Agent.update(agent, &put_in(&1.subscribers[ref], {pid, 0}))
      send(pid, Push.schema_message(ref, schema()))
      {:ok, ref}
    end

    @impl true
    def unsubscribe(%__MODULE__{agent: agent}, ref),
      do: Agent.update(agent, &%{&1 | subscribers: Map.delete(&1.subscribers, ref)})

    def emit(%__MODULE__{agent: agent, change: change}) do
      subscribers =
        Agent.get_and_update(agent, fn state ->
          subs = Map.new(state.subscribers, fn {ref, {pid, seq}} -> {ref, {pid, seq + 1}} end)
          {subs, %{state | subscribers: subs}}
        end)

      delivery =
        Delivery.new!(
          rows(change),
          [schema: Schema.version(schema()), served: [resolution: 1]] ++ changes(change)
        )

      for {ref, {pid, seq}} <- subscribers,
          do: send(pid, Push.increment_message(ref, seq, delivery))

      :ok
    end

    defp rows(:insert), do: [%{t: 3, id: 3, v: 3}]
    defp rows(:update), do: [%{t: 1, id: 1, v: 10}]
    defp rows(_change), do: []

    defp changes(:update), do: [retracted: [%{t: 1, id: 1}]]
    defp changes(:delete), do: [retracted: [%{t: 2, id: 2}]]

    defp changes(:replace_update),
      do: [replace: [%{from: 0, to: 5, identities: [1], rows: [%{t: 1, id: 1, v: 9}]}]]

    defp changes(:replace_delete), do: [replace: [%{from: 0, to: 5, identities: nil, rows: []}]]
    defp changes(_change), do: []
  end

  defp sees_findings(sees, change) do
    source = Seeing.new(sees, change)

    for {:push, {:sees, _, _, _} = finding} <-
          Conformance.check(:push, source, push: &Seeing.emit/1, quiet: 50),
        do: finding
  end

  @tag verifies: ["conformance-sees", "sources-conformance"]
  test "the push check refuses a kind of change the source declares its pushes don't see" do
    assert sees_findings(:inserts, :insert) == []
    assert sees_findings(:inserts, :update) == [{:sees, :inserts, :updates, 1}]
    assert sees_findings(:inserts, :delete) == [{:sees, :inserts, :deletes, 1}]
    assert sees_findings([:inserts, :updates], :update) == []
    assert sees_findings([:inserts, :updates], :replace_update) == []

    assert sees_findings([:inserts, :updates], :delete) == [
             {:sees, [:inserts, :updates], :deletes, 1}
           ]

    assert sees_findings([:inserts, :updates], :replace_delete) == [
             {:sees, [:inserts, :updates], :deletes, 1}
           ]

    for change <- [:insert, :update, :delete, :replace_update, :replace_delete],
        sees <- [:all, nil],
        do: assert(sees_findings(sees, change) == [])

    # The rest of the check still holds the source to the contract.
    assert Conformance.check(:push, Seeing.new(:all, :delete), push: &Seeing.emit/1, quiet: 50) ==
             []
  end

  @tag verifies: ["conformance-sees", "sources-conformance"]
  test "a finding is worded" do
    assert Conformance.format({:push, {:sees, :inserts, :deletes, 4}}) ==
             "push: increment 4 deletes, but the source declares its pushes see :inserts (sees:)"
  end
end
