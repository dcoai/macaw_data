defmodule Macaw.Data.Manager.Budget do
  @moduledoc """
  The host's memory budget for its source managers (spec/01 §6.4.6, dco-tek/macaw/macaw#108
  "Memory"): the supervisor's `memory:` option, the bytes every manager's chunks may hold
  together, shared among them by what each holds.

  Each manager puts its chunks' bytes (`Macaw.Data.Source.Manager.info/1`, as the BEAM
  sizes them) in the supervisor's budget table after each publication. When the host's
  total passes the budget, each manager's **share** is the budget in proportion to what it
  holds (`share/3`), and every manager over its share evicts down to it
  (`Macaw.Data.Source.Manager.evict/2`): the chunks no reader covers, the oldest and cheapest to read
  again first, the open chunk and every covered chunk never. A manager that ends leaves the
  table (its row deleted by its table's heir, the supervisor's `<name>.Tables`).

  `holders/1` names the processes holding the most binary memory, as `recon`'s
  `bin_leak/1` finds them, so a process keeping evicted chunks alive is named by
  `Macaw.Data.Manager.memory/1`.
  """

  @doc "The budget's table of each manager's bytes, by manager key."
  @spec table(atom()) :: atom()
  def table(sup), do: Macaw.Data.Manager.Supervisor.child(sup, :budget)

  @doc "The supervisor's budget in bytes, `nil` for none."
  @spec bytes(atom()) :: pos_integer() | nil
  def bytes(sup), do: Macaw.Data.Manager.Supervisor.option(sup, :memory)

  @doc """
  The manager of `key` holding `mine` bytes: `{:ok, share}` when the host's managers
  together hold more than `budget` and this one's share of it is under what it holds,
  else `:fits`.
  """
  @spec put(atom(), term(), non_neg_integer(), pos_integer()) :: {:ok, non_neg_integer()} | :fits
  def put(sup, key, mine, budget) do
    table = table(sup)
    true = :ets.insert(table, {key, mine})
    total = :ets.foldl(fn {_key, bytes}, sum -> sum + bytes end, 0, table)
    share = share(budget, mine, total)
    if share < mine, do: {:ok, share}, else: :fits
  end

  @doc """
  A manager's share of `budget`: all of it while the host's `total` fits, else the budget
  in proportion to the `mine` it holds.

      iex> Macaw.Data.Manager.Budget.share(1_000, 300, 800)
      1000
      iex> Macaw.Data.Manager.Budget.share(1_000, 300, 1_500)
      200
  """
  @spec share(pos_integer(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def share(budget, _mine, total) when total <= budget, do: budget
  def share(budget, mine, total), do: div(budget * mine, total)

  @doc "Whether the host's managers together hold more than `budget`."
  @spec over?(atom(), pos_integer()) :: boolean()
  def over?(sup, budget),
    do: :ets.foldl(fn {_key, bytes}, sum -> sum + bytes end, 0, table(sup)) > budget

  @doc "The manager of `key` out of the budget."
  @spec leave(atom(), term()) :: :ok
  def leave(sup, key) do
    :ets.delete(table(sup), key)
    :ok
  end

  @doc """
  The `n` processes holding the most binary memory: `[%{pid:, bytes:, name:}]`, most
  first, each binary counted once a process, `name` its registered name or its initial
  call.
  """
  @spec holders(pos_integer()) :: [map()]
  def holders(n) do
    Process.list()
    |> Enum.flat_map(fn pid ->
      case Process.info(pid, [:binary, :registered_name, :initial_call]) do
        [binary: binaries, registered_name: name, initial_call: call] ->
          bytes = binaries |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
          [%{pid: pid, bytes: bytes, name: if(name == [], do: call, else: name)}]

        nil ->
          []
      end
    end)
    |> Enum.sort_by(& &1.bytes, :desc)
    |> Enum.take(n)
  end
end
