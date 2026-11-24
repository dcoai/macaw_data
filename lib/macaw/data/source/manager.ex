defmodule Macaw.Data.Source.Manager do
  @moduledoc """
  A source manager, as a value (dco-tek/macaw/macaw#108, spec/01 §6.4.3): the one owner of a
  source's chunks on a host. It holds them in a `Macaw.Data.Source.Push`, knows every
  reader's window through its `Macaw.Data.Source.Subscriptions`, applies every change to
  its chunks, and **publishes** them: readers read what it published, never calling it.

  It is not a process. Its owner (macaw_live) holds it in a process's state, hands it the
  source's messages (`receive/2`), drains them each turn (`drain/2`), and puts what
  `take/1` publishes where readers read it (ETS). A reader reads its window with `read/3`
  from a published index and a lookup of the chunks put under it.

  - **What it holds is what it knows:** `held/1` is the slot ranges whose rows it holds as
    the source has them. A snapshot holds the slots wholly inside its served window,
    everything for none; a change landing outside them is applied and its chunks dropped
    (`Source.Push.drop/2`), so nothing it publishes is partial.
  - **A publication is everything changed since the last:** the chunk index, the chunks
    put at their routing versions (`{id, write_seq}`, spec/01 §1.1.3), the versions they
    superseded, the ids dropped, and the readers whose windows those changes concern.

  Errors are values: every function answers its faults, nothing raised.
  """

  alias Macaw.Data.{Delivery, Schema, Table, Window}
  alias Macaw.Data.Schema.Cache

  alias Macaw.Data.Source.{
    Change,
    Description,
    Planner,
    Push,
    Ranges,
    Request,
    Subscriptions
  }

  alias Macaw.Data.Source.Planner.Cost
  alias Macaw.Data.Source.Manager.{Answer, Distinct, Index, Reader}
  alias Macaw.Data.Table.Chunk

  defstruct [
    :name,
    :description,
    :resolution,
    :ref,
    :push,
    :subs,
    :axis,
    params: %{},
    viewer: nil,
    held: [],
    unplaced: false,
    capped: [],
    reduced: [],
    inbox: [],
    answers: [],
    flight: %{},
    next_read: 1,
    snapshot: nil,
    floor: 0,
    stale: [],
    log: %{},
    cost: nil,
    tick: 0,
    released: [],
    sizes: %{},
    evicted: 0,
    reread: 0,
    evicted_slots: [],
    touched: MapSet.new(),
    published: %{},
    entries: [],
    slots: %{},
    rejudge: false,
    version: 0,
    errors: []
  ]

  @opaque t :: %__MODULE__{}

  @typedoc "What one `take/1` publishes (spec/01 §6.4.3)."
  @type publication :: %{
          index: Index.t(),
          put: [{term(), pos_integer(), Table.view()}],
          superseded: [{term(), pos_integer()}],
          dropped: [term()],
          readers: [term()]
        }

  @type fault :: {list(), term()}

  @doc """
  A manager of the source named `name`, described by `description`, holding nothing yet.
  Options: `resolution:` the resolution its relation is held at (`nil`); `ref:` its push
  subscription's reference (a new one); `now:` the instant sliding windows are resolved
  at; `params:` and `viewer:` what every read asks. A `viewer:` given to a
  `viewer_independent` source is `{[:viewer], :viewer_independent}`: it is read as the
  anonymous viewer. Every fault at once, by path.
  """
  @spec new(term(), Description.t(), keyword()) :: {:ok, t()} | {:error, [fault(), ...]}
  def new(name, description, opts \\ [])

  def new(name, %Description{schema: %Schema{} = schema} = description, opts) do
    with {:ok, opts} <-
           Macaw.Data.Options.known(opts,
             resolution: nil,
             ref: nil,
             now: nil,
             params: %{},
             viewer: nil
           ) do
      span = Description.chunk_span(description, opts[:resolution])
      type = window_type(schema)

      faults =
        if(is_map(opts[:params]) and not is_struct(opts[:params]),
          do: [],
          else: [{[:params], {:type, :map}}]
        ) ++
          if(opts[:ref] == nil or is_reference(opts[:ref]),
            do: [],
            else: [{[:ref], {:type, :reference}}]
          ) ++
          if(opts[:viewer] != nil and description.viewer_independent,
            do: [{[:viewer], :viewer_independent}],
            else: []
          )

      with [] <- faults,
           {:ok, subs} <- Subscriptions.new(type: type, span: span, now: opts[:now]),
           {:ok, axis} <- Subscriptions.new(type: type, span: span),
           ref = opts[:ref] || make_ref(),
           {:ok, push} <-
             Push.new(name, ref,
               cache: Cache.put(%Cache{}, name, schema),
               chunk_span: span,
               lateness: description.lateness
             ),
           {:ok, cost} <- Cost.new(Map.to_list(description.cost || %{})) do
        {:ok,
         %__MODULE__{
           name: name,
           description: description,
           resolution: opts[:resolution],
           ref: ref,
           push: push,
           subs: subs,
           axis: axis,
           params: opts[:params],
           viewer: opts[:viewer],
           cost: cost
         }}
      else
        faults when is_list(faults) -> {:error, Enum.sort_by(faults, &elem(&1, 0))}
        {:error, faults} -> {:error, faults}
      end
    end
  end

  def new(_name, _description, _opts), do: {:error, [{[:description], {:type, :description}}]}

  defp window_type(schema) do
    case Schema.window_field(schema) do
      nil -> nil
      name -> get_in(schema.fields, [name, :type])
    end
  end

  # -- subscriptions ---------------------------------------------------------------------------

  @doc "`reader` subscribed to `window` with `budget` (`Subscriptions.subscribe/4`)."
  @spec subscribe(t(), term(), Subscriptions.window(), pos_integer() | nil) ::
          {:ok, t()} | {:error, [fault(), ...]}
  def subscribe(%__MODULE__{} = m, reader, window, budget),
    do: demanded(m, Subscriptions.subscribe(m.subs, reader, window, budget))

  @doc "`reader`'s window and budget moved (`Subscriptions.move/4`)."
  @spec move(t(), term(), Subscriptions.window(), pos_integer() | nil) ::
          {:ok, t()} | {:error, [fault(), ...]}
  def move(%__MODULE__{} = m, reader, window, budget),
    do: demanded(m, Subscriptions.move(m.subs, reader, window, budget))

  @doc "`reader` unsubscribed (`Subscriptions.unsubscribe/2`)."
  @spec unsubscribe(t(), term()) :: {:ok, t()}
  def unsubscribe(%__MODULE__{} = m, reader),
    do: demanded(m, Subscriptions.unsubscribe(m.subs, reader))

  @doc "Every sliding window moved to `now` (`Subscriptions.at/2`)."
  @spec at(t(), term()) :: {:ok, t()} | {:error, [fault(), ...]}
  def at(%__MODULE__{} = m, now), do: demanded(m, Subscriptions.at(m.subs, now))

  defp demanded(%__MODULE__{} = m, {:ok, subs, %{released: released}}) do
    tick = m.tick + 1
    {:ok, %{m | subs: subs, tick: tick, released: m.released ++ Enum.map(released, &{&1, tick})}}
  end

  defp demanded(_m, {:error, faults}), do: {:error, faults}

  @doc "The readers' subscriptions."
  @spec subscriptions(t()) :: Subscriptions.t()
  def subscriptions(%__MODULE__{subs: subs}), do: subs

  @doc "The slot ranges whose rows the manager holds as the source has them."
  @spec held(t()) :: [Ranges.range()]
  def held(%__MODULE__{held: held}), do: held

  @doc "The holding, a `Source.Push`, for a reader of what the manager holds itself."
  @spec push(t()) :: Push.t()
  def push(%__MODULE__{push: push}), do: push

  # -- events ------------------------------------------------------------------------------------

  @doc """
  A message of the source's push subscription (spec/01 §4), buffered: `{:ok, manager}`, or
  `:ignore` for one not under its reference.
  """
  @spec receive(t(), term()) :: {:ok, t()} | :ignore
  def receive(%__MODULE__{ref: ref, inbox: inbox} = m, {:macaw_source, ref, _message} = msg),
    do: {:ok, %{m | inbox: [msg | inbox]}}

  def receive(%__MODULE__{}, _message), do: :ignore

  @doc """
  Everything buffered applied (`Source.Push.drain/2`, `describe` its describe function): a
  snapshot holds the slots wholly inside its served window, and the chunks a change made
  outside what is held are dropped.
  """
  @spec drain(t(), Cache.describe()) :: t()
  def drain(%__MODULE__{inbox: [], answers: []} = m, _describe), do: m

  def drain(%__MODULE__{inbox: inbox, answers: answers} = m, describe) do
    messages = Enum.reverse(inbox)
    answers = Enum.reverse(answers)
    m = %{m | inbox: [], answers: []}

    {m, messages} =
      if pushing?(m) do
        answers
        |> Enum.sort_by(fn {_read, d} -> d.served.position end)
        |> Enum.reduce({m, messages}, &handoff(&1, &2, describe))
      else
        {Enum.reduce(answers, m, fn {read, d}, m -> applied(m, read, d, describe) end), messages}
      end

    m
    |> feed(messages, describe)
    |> rejudged(describe)
    |> outside_dropped()
    |> errors_taken()
    |> logged()
  end

  # A pushing source's answers left waiting for the stream handed off once more, every
  # message drained (spec/01 §6.4.4): a snapshot handed in after one in the same drain, the
  # snapshot read's answer at the same position or the source's own later, can have
  # brought the holding to its position or past it, so it applies, or is superseded and
  # dropped, now rather than waiting, its slots kept in flight, for a drain nothing calls.
  defp rejudged(%__MODULE__{answers: []} = m, _describe), do: m

  defp rejudged(%__MODULE__{answers: answers} = m, describe) do
    {m, []} =
      answers
      |> Enum.reverse()
      |> Enum.sort_by(fn {_read, d} -> d.served.position end)
      |> Enum.reduce({%{m | answers: []}, []}, &handoff(&1, &2, describe))

    m
  end

  # The source's messages applied (`Source.Push.drain/2`), a snapshot by itself so the
  # slots it holds are judged by whether it was taken; a pushing source's increments kept
  # while a read is out, for an answer the stream passes.
  defp feed(m, [], _describe), do: m

  defp feed(m, messages, describe) do
    log =
      if pushing?(m),
        do:
          Enum.reduce(messages, m.log, fn
            {:macaw_source, _ref, {:increment, seq, d}}, log -> Map.put(log, seq, d)
            _message, log -> log
          end),
        else: m.log

    messages
    |> Enum.chunk_by(&snapshot?/1)
    |> Enum.reduce(%{m | log: log}, fn messages, m -> taken(m, messages, describe) end)
  end

  defp snapshot?({:macaw_source, _ref, {:snapshot, _delivery}}), do: true
  defp snapshot?({:snapshot_read, _read, _delivery}), do: true
  defp snapshot?(_message), do: false

  # A run of messages drained; a snapshot by itself, so the slots it holds are judged by
  # whether it was taken: a source's, the slots inside its served window; a snapshot read's
  # (spec/01 §6.4.4), handed in as `Push.snapshot/2`, those of its read inside it.
  defp taken(
         m,
         [{:macaw_source, _ref, {:snapshot, %Delivery{served: served}}} = msg | rest],
         describe
       ) do
    {:ok, push} = Push.receive(m.push, msg)
    m = snapshot_taken(m, push, served, {nil, nil}, describe)
    taken(m, rest, describe)
  end

  defp taken(m, [{:snapshot_read, read, %Delivery{served: served} = d} | rest], describe) do
    m =
      snapshot_taken(%{m | snapshot: nil}, Push.snapshot(m.push, d), served, read.range, describe)

    taken(m, rest, describe)
  end

  defp taken(m, [], _describe), do: m

  defp taken(m, messages, describe) do
    push = Enum.reduce(messages, m.push, fn msg, push -> elem(Push.receive(push, msg), 1) end)
    push = Push.drain(push, describe)
    touched(%{m | push: push}, push)
  end

  # A snapshot drained; taken, it holds the slots of `range` inside its served window and
  # sets the floor: an answer from before its position is superseded by it.
  defp snapshot_taken(m, push, served, range, describe) do
    before = Push.position(m.push)
    push = Push.drain(push, describe)
    m = touched(%{m | push: push}, push)

    if Push.drained(push) > 0 and is_integer(served.position) and served.position >= before do
      inner = Subscriptions.slots_of(m.subs, served.window, :inner)
      held = Ranges.intersect([range], [inner])

      %{
        m
        | held: held,
          unplaced: served.window == nil and range == {nil, nil},
          rejudge: true,
          floor: served.position,
          capped: if(served.capped, do: held, else: []),
          reduced: if(served.reduced_by == :source, do: held, else: [])
      }
    else
      m
    end
  end

  defp touched(m, push) do
    %{changed: changed, dropped: dropped} = Push.changed(push)
    ids = Enum.map(changed, &elem(&1, 0)) ++ dropped
    %{m | touched: Enum.into(ids, m.touched)}
  end

  # The chunks outside the held slots dropped: a change into slots never read made them,
  # so only the chunks changed since the last take are judged, unless the held slots
  # themselves changed (a snapshot), when every chunk is.
  defp outside_dropped(m) do
    candidates =
      if m.rejudge do
        case Push.held(m.push) do
          %Delivery{rows: %Table{} = table} ->
            for {chunk, _first, _count} <- Table.chunks(table), do: Chunk.id(chunk)

          _nothing ->
            []
        end
      else
        m.touched
      end

    case for id <- candidates, not held_chunk?(m, id), do: id do
      [] ->
        %{m | rejudge: false}

      outside ->
        %{
          m
          | push: Push.drop(m.push, outside),
            touched: Enum.into(outside, m.touched),
            rejudge: false
        }
    end
  end

  # Whether a chunk's slot lies in the held slots.
  defp held_chunk?(%__MODULE__{axis: axis, held: held, unplaced: unplaced}, id) do
    case slot(axis, id) do
      :whole -> Ranges.covers?(held, {nil, nil})
      :unplaced -> unplaced
      :invalid -> false
      k -> Ranges.covers?(held, {k, k + 1})
    end
  end

  # A chunk's slot number on the axis, `:unplaced` for rows with no window value, `:whole`
  # for a source demanded whole, `:invalid` for an id the axis can't place.
  defp slot(axis, {_source, _resolution, slot}) do
    cond do
      whole?(axis) -> :whole
      slot == nil -> :unplaced
      true -> Subscriptions.slot_index(axis, slot) || :invalid
    end
  end

  defp slot(axis, _id), do: if(whole?(axis), do: :whole, else: :invalid)

  defp whole?(axis), do: Subscriptions.whole?(axis)

  # The source's faults kept, but those about rows the manager does not hold.
  defp errors_taken(m) do
    {errors, push} = Push.take_errors(m.push)
    %{m | push: push, errors: m.errors ++ Enum.reject(errors, &unheld_fault?(m, &1))}
  end

  defp unheld_fault?(m, {:retract, kind, row}) when kind in [:not_held, :moved] do
    with %Schema{} = schema <- schema(m),
         field when field != nil <- Schema.window_field(schema),
         value when value != nil <- Table.get(row, field),
         true <- Window.time?(value) do
      range = Subscriptions.slots_of(m.axis, [value, value], :outer)
      not Ranges.covers?(m.held, range)
    else
      _unplaced -> not m.unplaced
    end
  end

  defp unheld_fault?(_m, _error), do: false

  @doc """
  The faults recorded since they were last taken, as `Source.Push.take_errors/1` answers
  them, but for those about rows the manager does not hold, and the manager holding none.
  """
  @spec take_errors(t()) :: {[term()], t()}
  def take_errors(%__MODULE__{errors: errors} = m), do: {errors, %{m | errors: []}}

  defp schema(%__MODULE__{description: %Description{schema: schema}}), do: schema

  # -- reads (spec/01 §6.4.4) ------------------------------------------------------------------

  @typedoc """
  A read the owner runs: its id, the slots it covers, their window, and whether it is a
  snapshot read, its answer handed in as `Source.Push.snapshot/2`.
  """
  @type read :: %{
          id: pos_integer(),
          range: Ranges.range(),
          window: [term()] | nil,
          snapshot: boolean()
        }

  @doc """
  The reads to run now (spec/01 §6.4.4): `{reads, manager}`, the read planner's for the
  demand, avoiding what is held and fresh and what is in flight, at the measured cost; one
  whole read for a source that doesn't name `:window` or is demanded whole; a pushing
  source's read reaching the demand's top open-ended. Each is in flight until answered.

  A pushing source whose holding asks a snapshot (`Source.Push.refetch/1`: a gap, or an
  increment at another resolution) is answered one read marked `snapshot: true`, over
  everything demanded or held from its first slot on, and no other read, once: not again
  while it is out, and again only once it has landed or failed and the holding still
  asks one.
  """
  @spec take_reads(t()) :: {[read()], t()}
  def take_reads(%__MODULE__{} = m) do
    case snapshot_read(m) do
      nil -> planned_reads(m)
      range -> flown(m, [range], true)
    end
  end

  # The slots a snapshot read covers, when the holding asks one and none is out: from the
  # first slot demanded or held on, everything for a source demanded whole.
  defp snapshot_read(%__MODULE__{snapshot: nil} = m) do
    with true <- pushing?(m),
         refetch when refetch != nil <- Push.refetch(m.push),
         [{lo, _hi} | _rest] <- Ranges.union(Subscriptions.demand(m.subs), m.held) do
      if whole?(m.axis), do: {nil, nil}, else: {lo, nil}
    else
      _none -> nil
    end
  end

  defp snapshot_read(_m), do: nil

  defp planned_reads(m) do
    demand = Subscriptions.demand(m.subs)
    avoid = Ranges.union(Ranges.subtract(m.held, m.stale), in_flight(m))
    windows = :window in m.description.supports and not whole?(m.axis)

    {:ok, ranges} =
      Planner.plan(demand, avoid, cost: m.cost, rows_per_slot: rows_per_slot(m), windows: windows)

    ranges = if pushing?(m), do: open_top(ranges, demand), else: ranges
    flown(m, ranges, false)
  end

  # Reads of `ranges` put in flight, their held slots fresh again.
  defp flown(m, ranges, snapshot?) do
    at = Push.position(m.push)

    {reads, m} =
      Enum.map_reduce(ranges, m, fn range, m ->
        read = %{
          id: m.next_read,
          range: range,
          window: window(m.axis, range),
          snapshot: snapshot?
        }

        flight = Map.put(m.flight, read.id, Map.put(read, :at, at))
        snapshot = if snapshot?, do: read.id, else: m.snapshot
        {read, %{m | next_read: m.next_read + 1, flight: flight, snapshot: snapshot}}
      end)

    reread = Enum.count(ranges, &(Ranges.intersect([&1], m.evicted_slots) != []))

    {reads,
     %{
       m
       | stale: Ranges.subtract(m.stale, ranges),
         reread: m.reread + reread,
         evicted_slots: Ranges.subtract(m.evicted_slots, ranges)
     }}
  end

  # The slots read and not yet applied: in flight, or answered and waiting for a drain.
  defp in_flight(m),
    do:
      Enum.map(m.flight, fn {_id, read} -> read.range end) ++
        Enum.map(m.answers, fn {read, _d} -> read.range end)

  # The rows a held slot holds, on average; a chunk's rows before any is held.
  defp rows_per_slot(m) do
    case Push.held(m.push) do
      %Delivery{rows: %Table{} = table} ->
        case length(Table.chunks(table)) do
          0 -> Table.chunk_rows()
          n -> max(Table.size(table) / n, 1)
        end

      _nothing ->
        Table.chunk_rows()
    end
  end

  # A pushing source's read reaching the demand's top reads everything after its start:
  # the pushes keep it current.
  defp open_top([], _demand), do: []

  defp open_top(ranges, demand) do
    {_lo, top} = List.last(demand)

    case List.last(ranges) do
      {lo, ^top} -> List.replace_at(ranges, -1, {lo, nil})
      _other -> ranges
    end
  end

  defp window(_axis, {nil, nil}), do: nil
  defp window(axis, {lo, hi}), do: [Subscriptions.start(axis, lo), Subscriptions.start(axis, hi)]

  @doc """
  A read's request (spec/01 §2.3) at `now`: its window, the manager's `params:` and
  `viewer:`, and for a pushing source its subscription, so the answer states its position.
  """
  @spec request(t(), read(), DateTime.t()) :: {:ok, Request.t()} | {:error, [fault(), ...]}
  def request(%__MODULE__{} = m, %{window: window}, now) do
    Request.new(
      window: window,
      params: m.params,
      viewer: m.viewer,
      subscription: if(pushing?(m), do: m.ref),
      now: now
    )
  end

  @doc """
  A read's answer taken (spec/01 §6.4.4): `{:ok, delivery}`, applied at the next drain as
  a range replacement of the slots the read covered, or `{:error, reason}`, recorded as
  `{:read, id, reason}`, its slots planned again. `measured:` is what the read cost, in
  the owner's unit, observed with its rows into the cost model. A pushing source's answer
  stating no position is `{:read, id, :no_position}`. A snapshot read's answer is handed in
  as `Source.Push.snapshot/2` at its stated position at the next drain, so a gap or a
  resolution change it answers closes and the increments held behind it apply; an answer
  of another read from before a snapshot's position is superseded by it, its slots read
  again where it holds none. An id not in flight is `{:error, [{[:read], :unknown}]}`.
  """
  @spec answer(t(), pos_integer(), {:ok, Delivery.t()} | {:error, term()}, keyword()) ::
          {:ok, t()} | {:error, [fault(), ...]}
  def answer(%__MODULE__{} = m, id, result, opts \\ []) do
    case Map.pop(m.flight, id) do
      {nil, _flight} ->
        {:error, [{[:read], :unknown}]}

      {read, flight} ->
        m = %{m | flight: flight}

        case result do
          {:ok, %Delivery{served: %{position: p}}} when not is_integer(p) ->
            if pushing?(m),
              do: {:ok, failed(m, read, :no_position)},
              else: answered(m, read, result, opts)

          {:ok, %Delivery{}} ->
            answered(m, read, result, opts)

          {:error, reason} ->
            {:ok, failed(m, read, reason)}

          other ->
            {:ok, failed(m, read, {:bad_answer, other})}
        end
    end
  end

  defp answered(m, read, {:ok, delivery}, opts) do
    cost =
      case Keyword.get(opts, :measured) do
        measured when is_number(measured) -> Cost.observe(m.cost, rows_of(delivery), measured)
        _none -> m.cost
      end

    {:ok, %{m | cost: cost, answers: [{read, delivery} | m.answers]}}
  end

  defp rows_of(%Delivery{rows: %Table{} = table}), do: Table.size(table)
  defp rows_of(%Delivery{rows: rows}) when is_list(rows), do: length(rows)
  defp rows_of(_delivery), do: 0

  # A read that failed: recorded, and its held slots due a read again; a snapshot read
  # asked again at the next `take_reads/1`.
  defp failed(m, read, reason) do
    stale = Ranges.union(m.stale, Ranges.intersect([read.range], m.held))
    snapshot = if m.snapshot == read.id, do: nil, else: m.snapshot
    %{m | errors: m.errors ++ [{:read, read.id, reason}], stale: stale, snapshot: snapshot}
  end

  # A pushing source's answer handed off by its position (spec/01 §4.1): the messages up
  # to it applied first; applied there, or waiting for the stream, or, the stream past it,
  # applied and the increments since replayed cut to its slots.
  # A snapshot read's answer is handed in as a snapshot at its position; another read's
  # answer from before the last snapshot's position is superseded by it.
  defp handoff({%{snapshot: true} = read, %Delivery{served: %{position: p}} = d}, acc, describe) do
    {m, messages} = acc
    {now, later} = Enum.split_with(messages, &(position_of(&1) <= p))
    {feed(m, now ++ [{:snapshot_read, read, d}], describe), later}
  end

  defp handoff({read, %Delivery{served: %{position: p}} = d}, {m, messages}, describe) do
    {now, later} = Enum.split_with(messages, &(position_of(&1) <= p))
    m = feed(m, now, describe)
    at = Push.position(m.push)

    cond do
      p < m.floor -> {m, later}
      at < p -> {%{m | answers: [{read, d} | m.answers]}, later}
      at == p -> {applied(m, read, d, describe), later}
      true -> {m |> applied(read, d, describe) |> replayed(read, p, at, describe), later}
    end
  end

  defp position_of({:macaw_source, _ref, {:increment, seq, _d}}), do: seq

  defp position_of({:macaw_source, _ref, {:snapshot, %Delivery{served: %{position: p}}}}),
    do: p || 0

  defp position_of(_message), do: 0

  # An answer applied as a range replacement of exactly its slots; held once it applies.
  defp applied(m, read, delivery, describe) do
    case read_change(m, read, delivery) do
      {:ok, change} ->
        push = m.push |> Push.change(change) |> Push.drain(describe)
        m = touched(%{m | push: push}, push)

        if Push.drained(push) > 0,
          do: %{
            m
            | held: Ranges.union(m.held, [read.range]),
              unplaced: m.unplaced or read.range == {nil, nil},
              capped: marked(m.capped, read.range, delivery.served.capped),
              reduced: marked(m.reduced, read.range, delivery.served.reduced_by == :source)
          },
          else: m

      {:error, faults} ->
        failed(m, read, {:answer, faults})
    end
  end

  # The slots an answer held marked as it served them: a capped (or reduced) answer's
  # slots added, an uncapped one's cleared, so each slot says what its last read said.
  defp marked(ranges, range, true), do: Ranges.union(ranges, [range])
  defp marked(ranges, range, false), do: Ranges.subtract(ranges, [range])

  defp read_change(m, %{range: range}, %Delivery{} = d),
    do: Answer.change(m.axis, schema(m), range, d, held_claim(m))

  defp held_claim(m) do
    case Push.held(m.push) do
      %Delivery{served: served} -> served.complete_until
      nil -> nil
    end
  end

  # The increments the stream applied after an answer's position, cut to its slots and
  # applied again after it.
  defp replayed(m, %{range: range}, p, at, describe) do
    push =
      (p + 1)..at//1
      |> Enum.flat_map(fn seq -> List.wrap(Map.get(m.log, seq)) end)
      |> Enum.reduce(m.push, fn d, push ->
        case clipped(m, d, range) do
          {:ok, change} -> Push.change(push, change)
          {:error, _faults} -> push
        end
      end)
      |> Push.drain(describe)

    touched(%{m | push: push}, push)
  end

  defp clipped(m, %Delivery{} = d, range), do: Answer.clipped(m.axis, schema(m), d, range)

  # The increments kept only while a read is out or an answer waits, from the oldest's
  # position on.
  defp logged(m) do
    ats =
      Enum.map(m.flight, fn {_id, read} -> read.at end) ++
        Enum.map(m.answers, fn {read, _d} -> read.at end)

    case ats do
      [] -> %{m | log: %{}}
      ats -> %{m | log: Map.reject(m.log, fn {seq, _d} -> seq <= Enum.min(ats) end)}
    end
  end

  defp pushing?(%__MODULE__{description: %Description{supports: supports}}), do: :push in supports

  # -- refresh by kind -------------------------------------------------------------------------

  @doc """
  What a poll can have changed, due a read (spec/01 §6.4.4): an ordered source's open
  chunk and later, the open chunk the first slot not settled by its `complete_until`, else
  the last held; an unordered source whole; each where it is demanded and held or in
  flight.
  """
  @spec poll(t()) :: {:ok, t()}
  def poll(%__MODULE__{} = m) do
    target =
      cond do
        whole?(m.axis) -> [{nil, nil}]
        k = open_slot(m) -> [{k, nil}]
        true -> []
      end

    {:ok, refreshed(m, Ranges.intersect(target, Subscriptions.demand(m.subs)))}
  end

  defp open_slot(m) do
    case held_claim(m) do
      nil ->
        case Push.held(m.push) do
          %Delivery{rows: %Table{} = table} ->
            table
            |> Table.chunks()
            |> Enum.flat_map(fn {chunk, _f, _c} ->
              case slot(m.axis, Chunk.id(chunk)) do
                k when is_integer(k) -> [k]
                _other -> []
              end
            end)
            |> Enum.max(fn -> nil end)

          nil ->
            nil
        end

      claim ->
        if Window.time?(claim),
          do: elem(Subscriptions.slots_of(m.axis, [claim, claim], :outer), 0)
    end
  end

  @doc """
  A change notice applied (spec/01 §5.1, §6.4.4): exactly what it names due a read, a
  range's slots, the chunks holding an identity (a whole source, everything), or
  everything, each where it is held or in flight. A notice for another source changes
  nothing; a term that is no `Change` is `{:error, [{[:change], {:type, :change}}]}`.
  """
  @spec notify(t(), Change.t()) :: {:ok, t()} | {:error, [fault(), ...]}
  def notify(%__MODULE__{name: name} = m, %Change{source: name, what: what}) do
    target =
      case what do
        :all -> [{nil, nil}]
        {:range, from, to} -> [Subscriptions.slots_of(m.axis, [from, to], :range)]
        {:identities, ids} -> identity_slots(m, ids) ++ in_flight(m)
      end

    {:ok, refreshed(m, target)}
  end

  def notify(%__MODULE__{} = m, %Change{}), do: {:ok, m}
  def notify(%__MODULE__{}, _change), do: {:error, [{[:change], {:type, :change}}]}

  # Slots due a read where they are held or in flight.
  defp refreshed(m, target) do
    scope = Ranges.union(m.held, in_flight(m))
    %{m | stale: Ranges.union(m.stale, Ranges.intersect(target, scope))}
  end

  # The slots of the held chunks holding a row of one of `ids`.
  defp identity_slots(m, ids) do
    wanted = MapSet.new(ids)

    case Push.held(m.push) do
      %Delivery{rows: %Table{} = table} ->
        header = header(table)

        for {chunk, _first, _count} = view <- Table.chunks(table),
            {:ok, one} <- [Table.from_chunks(header, [view])],
            {:ok, rows} <- [Table.rows(one)],
            Enum.any?(rows, &MapSet.member?(wanted, Schema.identity(schema(m), &1))),
            do: slot_range(m.axis, Chunk.id(chunk))

      nil ->
        []
    end
  end

  defp slot_range(axis, id) do
    case slot(axis, id) do
      k when is_integer(k) -> {k, k + 1}
      _whole_or_unplaced -> {nil, nil}
    end
  end

  @doc "The slots held but due a read: a poll's, a notice's, or a failed read's."
  @spec stale(t()) :: [Ranges.range()]
  def stale(%__MODULE__{stale: stale}), do: stale

  # -- memory and distinct values (spec/01 §6.4.5) ---------------------------------------------

  @doc """
  The holding under `bytes` where it can (spec/01 §6.4.5): the chunks no reader covers
  evicted, oldest uncovered first, weighted by their re-read cost, until the holding
  fits; the open chunk and every covered chunk pinned. An evicted chunk leaves the held
  slots and the next publication. A budget that is no non-negative integer is
  `{:error, [{[:bytes], {:type, :non_neg_integer}}]}`.
  """
  @spec evict(t(), non_neg_integer()) :: {:ok, t()} | {:error, [fault(), ...]}
  def evict(%__MODULE__{} = m, bytes) when is_integer(bytes) and bytes >= 0 do
    {sizes, chunks} = sized(m)
    m = %{m | sizes: sizes}
    total = chunks |> Enum.map(&elem(&1, 2)) |> Enum.sum()

    if total <= bytes do
      {:ok, m}
    else
      open = open_slot(m)

      {_left, gone} =
        chunks
        |> Enum.reject(fn {id, _rows, _size} -> pinned?(m, id, open) end)
        |> Enum.sort_by(&score(m, &1), :desc)
        |> Enum.reduce_while({total, []}, fn {id, _rows, size}, {left, gone} ->
          if left <= bytes, do: {:halt, {left, gone}}, else: {:cont, {left - size, [id | gone]}}
        end)

      {:ok, evicted(m, gone)}
    end
  end

  def evict(%__MODULE__{}, _bytes), do: {:error, [{[:bytes], {:type, :non_neg_integer}}]}

  # Each held chunk's id, rows and size, its size counted once a version.
  defp sized(m) do
    case Push.held(m.push) do
      %Delivery{rows: %Table{} = table} ->
        table
        |> Table.chunks()
        |> Enum.map_reduce(%{}, fn {chunk, _first, count} = view, sizes ->
          id = Chunk.id(chunk)
          content = content(view)

          size =
            case Map.get(m.sizes, id) do
              {^content, size} -> size
              _other -> :erlang.external_size(chunk)
            end

          {{id, count, size}, Map.put(sizes, id, {content, size})}
        end)
        |> then(fn {chunks, sizes} -> {sizes, chunks} end)

      _nothing ->
        {%{}, []}
    end
  end

  defp pinned?(m, id, open) do
    Subscriptions.pinned?(m.subs, id) or (open != nil and slot(m.axis, id) == open)
  end

  # The turns since a chunk was last covered over what re-reading it costs: the oldest and
  # cheapest go first. A chunk never covered is as old as the manager.
  defp score(m, {id, rows, _size}) do
    range = slot_range(m.axis, id)

    since =
      m.released
      |> Enum.filter(fn {released, _tick} -> Ranges.covers?([released], range) end)
      |> Enum.map(&elem(&1, 1))
      |> Enum.max(fn -> 0 end)

    (m.tick - since + 1) / max(Cost.read(m.cost, rows), 1.0e-9)
  end

  defp evicted(m, []), do: m

  defp evicted(m, ids) do
    ranges = Enum.map(ids, &slot_range(m.axis, &1))
    held = Ranges.subtract(m.held, Enum.reject(ranges, &(&1 == {nil, nil})))
    whole_gone? = {nil, nil} in ranges

    %{
      m
      | push: Push.drop(m.push, ids),
        held: if(whole_gone?, do: [], else: held),
        unplaced: m.unplaced and not whole_gone?,
        stale: Ranges.subtract(m.stale, ranges),
        touched: Enum.into(ids, m.touched),
        sizes: Map.drop(m.sizes, ids),
        evicted: m.evicted + length(ids),
        evicted_slots: Ranges.union(m.evicted_slots, ranges),
        released: Enum.filter(m.released, fn {r, _t} -> Ranges.intersect([r], held) != [] end)
    }
  end

  @doc """
  What the manager holds and what eviction cost (spec/01 §6.4.5): `%{chunks, bytes, held,
  stale, in_flight, evicted, reread}`, `bytes` its chunks' sizes as the BEAM sees them,
  `evicted` the chunks evicted so far, `reread` the reads that read an evicted slot again.
  """
  @spec info(t()) :: map()
  def info(%__MODULE__{} = m) do
    {_sizes, chunks} = sized(m)

    %{
      chunks: length(chunks),
      bytes: chunks |> Enum.map(&elem(&1, 2)) |> Enum.sum(),
      held: m.held,
      stale: m.stale,
      in_flight: map_size(m.flight),
      evicted: m.evicted,
      reread: m.reread
    }
  end

  @doc """
  A field's distinct values in a window (`nil` for everything) from what the manager holds
  (spec/01 §6.4.5): `{:ok, values}`, in no set order, `nil` among them where a row lacks
  one; `{:error, {:not_held, ranges}}` for the window's slots not held; `{:error,
  [{[:field], {:unknown_field, field}}]}`. A dictionary column is read by its codes.
  """
  @spec distinct(t(), Table.name(), Subscriptions.window()) ::
          {:ok, [term()]} | {:error, term()}
  def distinct(%__MODULE__{} = m, field, window \\ nil) do
    schema = schema(m)
    name = to_string(field)
    range = Subscriptions.slots_of(m.axis, window, :outer)
    wanted = if window == nil and not whole?(m.axis), do: m.unplaced, else: true
    missing = Ranges.subtract([range], m.held)

    cond do
      not Map.has_key?(schema.fields, name) ->
        {:error, [{[:field], {:unknown_field, field}}]}

      missing != [] or not wanted ->
        {:error, {:not_held, if(missing == [], do: [range], else: missing)}}

      true ->
        with {:ok, %Delivery{rows: %Table{} = table}} <- windowed(m, window) do
          {:ok, Distinct.values(table, name)}
        else
          {:ok, _nothing} -> {:ok, []}
          {:error, faults} -> {:error, faults}
        end
    end
  end

  # The held chunks a window covers, finished for it as a source that honors none of it.
  defp windowed(m, window) do
    case Push.held(m.push) do
      %Delivery{rows: %Table{} = table} ->
        index = %Index{
          schema: schema(m),
          header: header(table),
          sorted: Table.sorted(table),
          served: index_served(m),
          axis: m.axis,
          whole: whole?(m.axis),
          chunks:
            for(
              {chunk, _f, _c} = view <- Table.chunks(table),
              do: {slot_number(m.axis, Chunk.id(chunk)), view, 1}
            )
        }

        read(
          index,
          fn {view, 1} -> view end,
          Request.new!(window: window, now: DateTime.from_unix!(0))
        )

      nil ->
        {:ok, nil}
    end
  end

  # -- publishing --------------------------------------------------------------------------------

  @doc """
  Everything changed since the last take, published (spec/01 §6.4.3): `{publication,
  manager}`, the chunk index, the chunks put at their routing versions, the versions
  superseded (by a put or a drop), the ids dropped, and the readers whose windows cover a
  chunk put or dropped.
  """
  @spec take(t()) :: {publication(), t()}
  def take(%__MODULE__{} = m) do
    current = touched_views(m)
    version = m.version + 1

    # A chunk is put when its contents moved since it was last put, at this publication's
    # version: a routing version no other contents of the chunk ever had, though the
    # holding drop it and lay it again (a `Push.write_seq/2` count starts again at 1).
    put =
      for {id, view} <- current,
          content <- [content(view)],
          not match?({_seq, ^content}, Map.get(m.published, id)),
          do: {id, version, view, content}

    dropped =
      for id <- m.touched, not Map.has_key?(current, id), Map.has_key?(m.published, id), do: id

    superseded =
      for(
        {id, _v, _view, _c} <- put,
        {old, _c} <- [Map.get(m.published, id, {nil, nil})],
        old != nil,
        do: {id, old}
      ) ++
        for id <- dropped, do: {id, elem(Map.fetch!(m.published, id), 0)}

    readers =
      (Enum.map(put, &elem(&1, 0)) ++ dropped)
      |> Enum.flat_map(&Subscriptions.covering(m.subs, &1))
      |> Enum.uniq()

    added? = Enum.any?(put, fn {id, _v, _view, _c} -> not Map.has_key?(m.published, id) end)

    published =
      m.published
      |> Map.drop(dropped)
      |> Map.merge(Map.new(put, fn {id, v, _view, content} -> {id, {v, content}} end))

    m = %{m | published: published, touched: MapSet.new(), version: version}
    m = entries(m, put, added? or dropped != [])

    {%{
       index: index(m),
       put: for({id, v, view, _content} <- Enum.sort_by(put, &elem(&1, 0)), do: {id, v, view}),
       superseded: superseded,
       dropped: dropped,
       readers: readers
     }, m}
  end

  # What a published view holds: its chunk's version and the run it reads. A chunk whose
  # version is pending is taken to have moved.
  defp content({chunk, first, count}) do
    case Chunk.version(chunk) do
      nil -> make_ref()
      v -> {v, first, count}
    end
  end

  # The views of the held chunks changed since the last take, by id: one walk of the
  # table's chunks, judging only those.
  defp touched_views(%__MODULE__{touched: touched} = m) do
    case Push.held(m.push) do
      %Delivery{rows: %Table{} = table} when map_size(touched.map) > 0 ->
        for {chunk, _first, _count} = view <- Table.chunks(table),
            id <- [Chunk.id(chunk)],
            MapSet.member?(touched, id),
            held_chunk?(m, id),
            into: %{},
            do: {id, view}

      _nothing ->
        %{}
    end
  end

  # The index's entries, `[{slot, id, write_seq}]` in the table's order: the routing
  # versions moved in place when no chunk came or went, else laid again from the table,
  # each id's slot number read once and kept.
  defp entries(m, put, false) do
    moved = Map.new(put, fn {id, v, _view, _c} -> {id, v} end)

    if map_size(moved) == 0,
      do: m,
      else: %{m | entries: for({k, id, seq} <- m.entries, do: {k, id, Map.get(moved, id, seq)})}
  end

  defp entries(m, _put, true) do
    case Push.held(m.push) do
      %Delivery{rows: %Table{} = table} ->
        {entries, slots} =
          table
          |> Table.chunks()
          |> Enum.flat_map_reduce(%{}, fn {chunk, _first, _count}, slots ->
            id = Chunk.id(chunk)

            case Map.fetch(m.published, id) do
              {:ok, {seq, _content}} ->
                k = Map.get_lazy(m.slots, id, fn -> slot_number(m.axis, id) end)
                {[{k, id, seq}], Map.put(slots, id, k)}

              :error ->
                {[], slots}
            end
          end)

        %{m | entries: entries, slots: slots}

      _nothing ->
        %{m | entries: [], slots: %{}}
    end
  end

  defp index(m) do
    held = Push.held(m.push)
    table = held && held.rows

    %Index{
      source: m.name,
      version: m.version,
      schema: schema(m),
      header: header(table),
      sorted: table && Table.sorted(table),
      served: index_served(m),
      axis: m.axis,
      whole: whole?(m.axis),
      chunks: m.entries
    }
  end

  # The holding's served facts, its `capped` and `reduced_by` as the held slot ranges a
  # capped read, or one the source reduced itself, last held.
  defp index_served(m) do
    held = Push.held(m.push)

    ((held && held.served) || %{})
    |> Map.merge(%{
      capped: Ranges.intersect(m.capped, m.held),
      reduced_by: Ranges.intersect(m.reduced, m.held)
    })
  end

  defp slot_number(axis, id) do
    case slot(axis, id) do
      k when is_integer(k) -> k
      _whole_or_unplaced -> nil
    end
  end

  defp header(nil), do: []

  defp header(table),
    do: for(name <- Table.names(table), do: {name, Table.column_type(table, name)})

  # -- reading ---------------------------------------------------------------------------------

  @doc """
  A reader's window from a published index alone (spec/01 §6.4.3): `lookup` answers the
  view put under `{id, write_seq}`, or `nil`. The chunks whose slots the request's window
  covers (every chunk for a window of `nil` or a source demanded whole) as one table,
  finished for the request as a source that honors none of it, `capped: true` when a slot it
  reads was capped and `reduced_by: :source` when the source reduced one, as a direct fetch
  of the same answer states them (spec/01 §6.4.3): `{:ok, delivery}`,
  `{:error, {:missing, id, write_seq}}` for a version the lookup lacks, or finishing's
  faults.
  """
  @spec read(Index.t(), ({term(), pos_integer()} -> Table.view() | nil), Request.t()) ::
          {:ok, Delivery.t()} | {:error, term()}
  def read(%Index{} = index, lookup, %Request{} = request) when is_function(lookup, 1),
    do: Reader.read(index, lookup, request)
end
