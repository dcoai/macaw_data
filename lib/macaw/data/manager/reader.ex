defmodule Macaw.Data.Manager.Reader do
  @moduledoc """
  A reader of a source manager's table (spec/01 §6.4.6): a reader's window read from what
  the manager published, in the reader's own process, **never calling the manager**, so
  a manager busy with a write never holds a read.

  `read/3` looks the manager up in the supervisor's `Registry`, takes the published object
  of its index, held slots and status, and, when the reader's window lies in the held
  slots, reads it with `Macaw.Data.Source.Manager.read/3` over a lookup of the table. A
  version the index names and the table no longer holds (the manager superseded it
  meanwhile) is read again from the index published since, up to three times. It answers
  `{status, delivery}`, the delivery finished for the request (window, box, region,
  latest, order, budget and reducer) once for every reader asking it
  (`Macaw.Data.Manager.Finished`), or `{status, nil}` for a window not held, `status`
  then `:loading` unless the source is down.
  """

  alias Macaw.Data.Delivery
  alias Macaw.Data.Source.{Ranges, Request, Subscriptions}
  alias Macaw.Data.Source.Manager, as: Value
  alias Macaw.Data.Source.Manager.Index
  alias Macaw.Data.Manager
  alias Macaw.Data.Manager.Finished

  @tries 3

  @doc """
  The window `request` asks of the manager of `key`: `{status, delivery}`, `{status, nil}`
  for a window it doesn't hold (no manager running, nothing published, or slots not read
  yet), or `{{:down, {:finish, faults}}, nil}` for a request finishing refuses.
  """
  @spec read(atom(), Manager.key(), Request.t()) ::
          {Manager.status(), Macaw.Data.Delivery.t() | nil}
  def read(sup, key, %Request{} = request) do
    case Manager.lookup(sup, key) do
      {:ok, _pid, table} -> read_table(table, request, @tries)
      :error -> {:loading, nil}
    end
  end

  @doc """
  The published index of the manager of `key` and its status: `{:ok, index, status}`, or
  `:error` before anything is published or with no manager running.
  """
  @spec index(atom(), Manager.key()) :: {:ok, Index.t(), Manager.status()} | :error
  def index(sup, key) do
    with {:ok, _pid, table} <- Manager.lookup(sup, key),
         [{:index, %Index{} = index, _held, status, _params}] <- :ets.lookup(table, :index) do
      {:ok, index, status}
    else
      _none -> :error
    end
  end

  @doc """
  The status the manager of `key` published: `:loading` with none running.
  """
  @spec status(atom(), Manager.key()) :: Manager.status()
  def status(sup, key) do
    with {:ok, _pid, table} <- Manager.lookup(sup, key),
         [{:index, _index, _held, status, _params}] <- :ets.lookup(table, :index) do
      status
    else
      _none -> :loading
    end
  end

  defp read_table(table, _request, 0), do: {status_of(table), nil}

  defp read_table(table, request, tries) do
    case :ets.lookup(table, :index) do
      [{:index, %Index{schema: schema} = index, held, status, params}] when schema != nil ->
        if covered?(index, held, request.window) do
          finished = Finished.key(index, request)
          compute = fn -> stated(Value.read(index, &lookup(table, &1), request), params) end

          case Finished.once(table, finished, compute) do
            {:ok, delivery} -> {status, delivery}
            {:error, {:missing, _id, _seq}} -> read_table(table, request, tries - 1)
            {:error, :nothing_published} -> {unheld(status), nil}
            {:error, faults} -> {{:down, {:finish, faults}}, nil}
          end
        else
          {unheld(status), nil}
        end

      [{:index, _index, _held, status, _params}] ->
        {unheld(status), nil}

      [] ->
        {:loading, nil}
    end
  end

  defp status_of(table) do
    case :ets.lookup(table, :index) do
      [{:index, _index, _held, status, _params}] -> unheld(status)
      [] -> :loading
    end
  end

  # The read's delivery stating the params its manager's reads ask, as a direct fetch's
  # states those it was answered for; every other served fact is `Manager.read/3`'s own
  # (spec/01 §6.4.3).
  defp stated({:ok, %Delivery{served: served} = delivery}, params),
    do: {:ok, %{delivery | served: %{served | params: params}}}

  defp stated(other, _params), do: other

  defp lookup(table, key) do
    case :ets.lookup(table, key) do
      [{^key, view}] -> view
      [] -> nil
    end
  end

  # Whether the slots a window touches all lie in the held slots.
  defp covered?(%Index{axis: axis}, held, window) when axis != nil,
    do: Ranges.covers?(held, Subscriptions.slots_of(axis, window, :outer))

  defp covered?(_index, _held, _window), do: false

  # A window not held is loading, unless the source is down.
  defp unheld({:down, _reason} = down), do: down
  defp unheld(_status), do: :loading
end
