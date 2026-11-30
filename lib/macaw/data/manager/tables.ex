defmodule Macaw.Data.Manager.Tables do
  @moduledoc false
  # The heir of every source manager's table (spec/01 §6.4.6): a manager's ETS table names this
  # process as its heir, so when a manager ends its table passes here and is deleted
  # `grace` later, never at once. A reader that found the table just before its manager
  # ended reads it whole; no reader ever reads a deleted table, which would raise.
  #
  # One per supervisor, `<name>.Tables`. It also owns the host's memory budget table
  # (`Macaw.Data.Manager.Budget`, spec/01 §6.4.6), public, of each manager's bytes, and
  # deletes a manager's row when its table passes here.

  use GenServer

  # Long past any read: a read takes a lookup of the index and one of each chunk it needs.
  @grace 60_000

  @doc false
  def start_link(opts) do
    GenServer.start_link(
      __MODULE__,
      {Keyword.get(opts, :grace, @grace), Keyword.fetch!(opts, :budget)},
      name: Keyword.fetch!(opts, :name)
    )
  end

  @impl true
  def init({grace, budget}) do
    _table = :ets.new(budget, [:named_table, :public, :set, {:write_concurrency, true}])
    {:ok, %{grace: grace, budget: budget}}
  end

  @impl true
  # A manager ended: its table is this process's now, deleted after the grace, and its
  # bytes leave the budget.
  def handle_info({:"ETS-TRANSFER", table, _from, data}, state) do
    with {:manager, key} <- data, do: :ets.delete(state.budget, key)
    Process.send_after(self(), {:macaw_data, :delete, table}, state.grace)
    {:noreply, state}
  end

  def handle_info({:macaw_data, :delete, table}, state) do
    :ets.delete(table)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}
end
