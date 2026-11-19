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
  alias Macaw.Data.Source.{Description, Finish, Push, Ranges, Request, Subscriptions}
  alias Macaw.Data.Source.Manager.Index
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
    inbox: [],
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
             ) do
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
           viewer: opts[:viewer]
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

  defp demanded(%__MODULE__{} = m, {:ok, subs, _change}), do: {:ok, %{m | subs: subs}}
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
  def drain(%__MODULE__{inbox: []} = m, _describe), do: m

  def drain(%__MODULE__{inbox: inbox} = m, describe) do
    inbox
    |> Enum.reverse()
    |> Enum.chunk_by(&snapshot?/1)
    |> Enum.reduce(%{m | inbox: []}, fn messages, m -> taken(m, messages, describe) end)
    |> outside_dropped()
    |> errors_taken()
  end

  defp snapshot?({:macaw_source, _ref, {:snapshot, _delivery}}), do: true
  defp snapshot?(_message), do: false

  # A run of messages drained; a snapshot by itself, so the slots it holds are judged by
  # whether it was taken.
  defp taken(
         m,
         [{:macaw_source, _ref, {:snapshot, %Delivery{served: served}}} = msg | rest],
         describe
       ) do
    before = Push.position(m.push)
    {:ok, push} = Push.receive(m.push, msg)
    push = Push.drain(push, describe)
    m = touched(%{m | push: push}, push)

    m =
      if Push.drained(push) > 0 and is_integer(served.position) and served.position >= before do
        range = Subscriptions.slots_of(m.subs, served.window, :inner)
        %{m | held: Ranges.normalize([range]), unplaced: served.window == nil, rejudge: true}
      else
        m
      end

    taken(m, rest, describe)
  end

  defp taken(m, [], _describe), do: m

  defp taken(m, messages, describe) do
    push = Enum.reduce(messages, m.push, fn msg, push -> elem(Push.receive(push, msg), 1) end)
    push = Push.drain(push, describe)
    touched(%{m | push: push}, push)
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
      served: (held && held.served) || %{},
      axis: m.axis,
      whole: whole?(m.axis),
      chunks: m.entries
    }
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
  finished for the request as a source that honors none of it: `{:ok, delivery}`,
  `{:error, {:missing, id, write_seq}}` for a version the lookup lacks, or finishing's
  faults.
  """
  @spec read(Index.t(), ({term(), pos_integer()} -> Table.view() | nil), Request.t()) ::
          {:ok, Delivery.t()} | {:error, term()}
  def read(%Index{schema: %Schema{} = schema} = index, lookup, %Request{} = request)
      when is_function(lookup, 1) do
    wanted = wanted(index, request.window)

    views =
      Enum.reduce_while(index.chunks, {:ok, []}, fn {k, id, seq}, {:ok, views} ->
        cond do
          not wanted.(k) -> {:cont, {:ok, views}}
          view = lookup.({id, seq}) -> {:cont, {:ok, [view | views]}}
          true -> {:halt, {:error, {:missing, id, seq}}}
        end
      end)

    with {:ok, views} <- views,
         {:ok, table} <-
           Table.from_chunks(index.header, Enum.reverse(views), sorted: index.sorted),
         {:ok, delivery} <-
           Delivery.new(table, schema: Schema.version(schema), served: served(index)) do
      Finish.finish(delivery, %Description{schema: schema}, request)
    end
  end

  def read(%Index{schema: nil}, _lookup, %Request{}), do: {:error, :nothing_published}

  defp served(%Index{served: served}),
    do:
      served
      |> Map.take([:resolution, :complete_until, :stale, :note, :position])
      |> Map.to_list()

  defp wanted(%Index{whole: true}, _window), do: fn _k -> true end
  defp wanted(%Index{}, nil), do: fn _k -> true end

  defp wanted(%Index{axis: axis}, window) do
    {lo, hi} = Subscriptions.slots_of(axis, window, :outer)
    fn k -> k != nil and (lo == nil or k >= lo) and (hi == nil or k < hi) end
  end
end
