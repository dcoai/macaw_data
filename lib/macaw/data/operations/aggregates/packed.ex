defmodule Macaw.Data.Operations.Aggregates.Packed do
  @moduledoc false
  # A streaming statistic folded over a packed run where it lies (spec/04 §1.4,
  # macaw_data#319): the run of `count` slots from `offset` of a chunk's column
  # (`Macaw.Data.Table.Chunk.packed/2`), never decoded into a list. `over/6` answers the
  # state `step/3` folded over the run's readings in order gives. A statistic that reads
  # only the run's count, its sum, its extent or its ends reads only those, by matching the
  # buffers with the accumulators as arguments, so over an int64 run it allocates no term a
  # row. Any other is its `step/3` folded over the run's values (`Column.Read.fold/5`),
  # `nil`s passed over, so it allocates only what its own states and readings are.

  alias Macaw.Data.Operations.Aggregates.{Count, Delta, Extent, First, Last, Max, Mean, Min, Sum}
  alias Macaw.Data.Table.Column
  alias Macaw.Data.Table.Column.Read

  @doc false
  @spec over(module(), Column.t(), non_neg_integer(), non_neg_integer(), term(), map()) ::
          term()
  def over(_module, _column, _offset, 0, state, _options), do: state

  def over(Count, column, offset, count, n, _options),
    do: n + Read.count_valid(column, offset, count)

  def over(Sum, {:int64, _data, _validity} = column, offset, count, {ints, floats}, _options),
    do: {ints + Read.int64_sum(column, offset, count), floats}

  def over(Mean, {:int64, _data, _validity} = column, offset, count, {{ints, fl}, n}, _options),
    do:
      {{ints + Read.int64_sum(column, offset, count), fl},
       n + Read.count_valid(column, offset, count)}

  # The run's least and greatest, each the first of its equals, stepped into the state:
  # `step/3` keeps the earlier of equals, so the state is the fold's.
  def over(module, {form, _data, _validity} = column, offset, count, state, options)
      when module in [Min, Max, Extent] and form in [:int64, :float64] do
    case Read.extent(:number, column, offset, count) do
      nil ->
        state

      {{_, least}, {_, greatest}} ->
        case module do
          Min -> Min.step(state, least, options)
          Max -> Max.step(state, greatest, options)
          Extent -> state |> Extent.step(least, options) |> Extent.step(greatest, options)
        end
    end
  end

  def over(First, column, offset, count, nil, _options) do
    case Read.first_present(column, offset, count) do
      :none -> nil
      {:ok, first} -> first
    end
  end

  def over(First, _column, _offset, _count, first, _options), do: first

  def over(Last, column, offset, count, state, _options) do
    case Read.last_present(column, offset, count) do
      :none -> state
      {:ok, last} -> last
    end
  end

  # A number column's every value is a number, so the readings between its ends need no
  # check: the state steps by the run's first, when it has none, and its last.
  def over(Delta, {form, _data, _validity} = column, offset, count, state, options)
      when form in [:int64, :float64] do
    case Read.first_present(column, offset, count) do
      :none ->
        state

      {:ok, first} ->
        {:ok, last} = Read.last_present(column, offset, count)
        state = if state == nil, do: Delta.step(nil, first, options), else: state
        Delta.step(state, last, options)
    end
  end

  def over(module, column, offset, count, state, options) do
    Read.fold(column, offset, count, state, fn
      nil, state -> state
      value, state -> module.step(state, value, options)
    end)
  end
end
