defmodule Macaw.Data.Source.Planner.Cost do
  @moduledoc """
  A source's read cost, measured (spec/01 §6.4.2): a read's overhead and its cost a row,
  fitted from the reads the owner observes, so the planner's merge distance and an
  eviction's weight come from measurement, never a setting.

  The unit is the owner's (microseconds, reductions): every observation and estimate is in
  it. `new/1` takes an optional starting estimate, the adapter's declared `cost:`;
  `observe/3` adds a read; `estimate/1` is the fit by least squares, each earlier
  observation weighted by 0.95 against the next, once two reads of different row counts
  are seen, else the starting estimate, else a call costing a chunk's rows
  (`Macaw.Data.Table.chunk_rows/0`) at one a row. Neither part is ever negative.

      iex> alias Macaw.Data.Source.Planner.Cost
      iex> {:ok, cost} = Cost.new()
      iex> cost = cost |> Cost.observe(1_000, 3_000.0) |> Cost.observe(5_000, 7_000.0)
      iex> Cost.estimate(cost)
      {2000.0, 1.0}
      iex> Cost.merge_distance(cost, 500)
      4
  """

  alias Macaw.Data.Table

  @decay 0.95

  defstruct start: nil, w: 0.0, sx: 0.0, sy: 0.0, sxx: 0.0, sxy: 0.0

  @opaque t :: %__MODULE__{}

  @doc """
  A cost model from an optional starting estimate: `call:` a read's overhead, `row:` its
  cost a row, each a non-negative number, both or neither. A value it can't use is
  `{[key], {:type, :number}}`, every fault at once.
  """
  @spec new(keyword()) :: {:ok, t()} | {:error, [{list(), term()}, ...]}
  def new(opts \\ []) do
    with {:ok, opts} <- Macaw.Data.Options.known(opts, call: nil, row: nil) do
      faults =
        for key <- [:call, :row],
            v = opts[key],
            v != nil and not (is_number(v) and v >= 0),
            do: {[key], {:type, :number}}

      case {faults, opts[:call], opts[:row]} do
        {[], nil, nil} ->
          {:ok, %__MODULE__{}}

        {[], call, row} when call != nil and row != nil ->
          {:ok, %__MODULE__{start: {call * 1.0, row * 1.0}}}

        {[], nil, _row} ->
          {:error, [{[:call], {:type, :number}}]}

        {[], _call, nil} ->
          {:error, [{[:row], {:type, :number}}]}

        {faults, _call, _row} ->
          {:error, faults}
      end
    end
  end

  @doc "A read of `rows` rows observed to cost `measured`, in the owner's unit."
  @spec observe(t(), non_neg_integer(), number()) :: t()
  def observe(%__MODULE__{} = c, rows, measured)
      when is_integer(rows) and rows >= 0 and is_number(measured) do
    x = rows * 1.0
    y = measured * 1.0

    %{
      c
      | w: c.w * @decay + 1.0,
        sx: c.sx * @decay + x,
        sy: c.sy * @decay + y,
        sxx: c.sxx * @decay + x * x,
        sxy: c.sxy * @decay + x * y
    }
  end

  @doc "`{call, row}`: a read's overhead and its cost a row, as fitted or estimated."
  @spec estimate(t()) :: {float(), float()}
  def estimate(%__MODULE__{w: w, sx: sx, sy: sy, sxx: sxx, sxy: sxy} = c) do
    den = w * sxx - sx * sx

    if w > 0 and den > 1.0e-9 * w * sxx do
      row = (w * sxy - sx * sy) / den
      call = (sy - row * sx) / w

      cond do
        row < 0 -> {sy / w, 0.0}
        call < 0 -> {0.0, sxy / sxx}
        true -> {call, row}
      end
    else
      c.start || {Table.chunk_rows() * 1.0, 1.0}
    end
  end

  @doc """
  The whole slots of `rows_per_slot` rows each whose rows cost no more than one read's
  overhead: two gaps at most this far apart are cheaper read as one. `:infinity` when a row
  costs nothing and a call something, `0` when a call costs nothing.
  """
  @spec merge_distance(t(), number()) :: non_neg_integer() | :infinity
  def merge_distance(%__MODULE__{} = c, rows_per_slot) when is_number(rows_per_slot) do
    case estimate(c) do
      {call, _row} when call == 0 -> 0
      {_call, row} when row * rows_per_slot == 0 -> :infinity
      {call, row} -> trunc(call / (row * rows_per_slot))
    end
  end

  @doc "What a read of `rows` rows costs: its overhead and its rows."
  @spec read(t(), non_neg_integer()) :: float()
  def read(%__MODULE__{} = c, rows) do
    {call, row} = estimate(c)
    call + row * rows
  end
end
