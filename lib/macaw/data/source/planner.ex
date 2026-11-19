defmodule Macaw.Data.Source.Planner do
  @moduledoc """
  The reads a source manager makes, from a demand change and what it holds (spec/01
  §6.4.2): as few, well-sized reads as the adapter allows.

  `plan(needed, held, opts)` answers the slot ranges to read (`Macaw.Data.Source.Ranges`),
  sorted and disjoint: the slots `needed` lacks from `held` (held, or asked and not yet
  answered), with

  - **gaps at most the merge distance apart read as one**, the slots between them too,
    since one call costs more than their rows (`Cost.merge_distance/2` of `cost:` at
    `rows_per_slot:` rows a slot);
  - **a bounded read longer than `cap:` slots** split into pieces of at most `cap:`, in
    order, so its first part is not held back;
  - **`ahead:` slots read ahead** past the last read, up to the first slot held, on a
    moving leading edge;
  - **one whole read**, `{nil, nil}`, for an adapter that doesn't honor windows
    (`windows: false`).

  No other slot is read. Options it can't use are faults by path, every one at once.

      iex> alias Macaw.Data.Source.Planner
      iex> alias Macaw.Data.Source.Planner.Cost
      iex> {:ok, cost} = Cost.new(call: 2.0, row: 1.0)
      iex> Planner.plan([{0, 20}], [{5, 7}, {12, 18}], cost: cost, rows_per_slot: 1)
      {:ok, [{0, 12}, {18, 20}]}
  """

  alias Macaw.Data.Source.Planner.Cost
  alias Macaw.Data.Source.Ranges
  alias Macaw.Data.Table

  @type range :: Ranges.range()

  @doc """
  The reads to make for `needed` given `held`: `{:ok, reads}`, or the options' faults.
  Options: `cost:` a `Cost` (`Cost.new/0`'s by default), `rows_per_slot:` the rows a
  slot holds (`Macaw.Data.Table.chunk_rows/0`), `cap:` the most slots a bounded read takes (64),
  `ahead:` the slots to read ahead (0) and `windows:` whether the adapter honors windows
  (`true`).
  """
  @spec plan([range()], [range()], keyword()) ::
          {:ok, [range()]} | {:error, [{list(), term()}, ...]}
  def plan(needed, held, opts \\ []) do
    with {:ok, opts} <-
           Macaw.Data.Options.known(opts,
             cost: nil,
             rows_per_slot: Table.chunk_rows(),
             cap: 64,
             ahead: 0,
             windows: true
           ),
         :ok <- checked(opts) do
      held = Ranges.normalize(held)
      gaps = Ranges.subtract(needed, held)

      cond do
        gaps == [] ->
          {:ok, []}

        opts[:windows] == false ->
          {:ok, [{nil, nil}]}

        true ->
          {:ok, cost} = if opts[:cost], do: {:ok, opts[:cost]}, else: Cost.new()
          distance = Cost.merge_distance(cost, opts[:rows_per_slot])

          reads =
            gaps
            |> merged(distance)
            |> ahead(held, opts[:ahead])
            |> Enum.flat_map(&split(&1, opts[:cap]))

          {:ok, reads}
      end
    end
  end

  defp checked(opts) do
    faults =
      [
        {:cost, &(&1 == nil or is_struct(&1, Cost)), :cost},
        {:rows_per_slot, &(is_number(&1) and &1 > 0), :number},
        {:cap, &(is_integer(&1) and &1 > 0), :pos_integer},
        {:ahead, &(is_integer(&1) and &1 >= 0), :non_neg_integer},
        {:windows, &is_boolean/1, :boolean}
      ]
      |> Enum.reject(fn {key, ok?, _type} -> ok?.(opts[key]) end)
      |> Enum.map(fn {key, _ok?, type} -> {[key], {:type, type}} end)

    if faults == [], do: :ok, else: {:error, faults}
  end

  # Neighboring gaps at most `distance` slots apart joined, the slots between read too.
  defp merged([first | rest], distance) do
    rest
    |> Enum.reduce([first], fn {lo, hi}, [{plo, phi} | done] ->
      if within?(lo - phi, distance), do: [{plo, hi} | done], else: [{lo, hi}, {plo, phi} | done]
    end)
    |> Enum.reverse()
  end

  defp within?(_gap, :infinity), do: true
  defp within?(gap, distance), do: gap <= distance

  # The last read reaching `ahead` slots further, up to the first slot held.
  defp ahead(reads, _held, 0), do: reads

  defp ahead(reads, held, ahead) do
    case List.last(reads) do
      {lo, hi} when is_integer(hi) ->
        reach =
          case Ranges.subtract([{hi, hi + ahead}], held) do
            [{^hi, to} | _rest] -> to
            _held -> hi
          end

        List.replace_at(reads, -1, {lo, reach})

      _open ->
        reads
    end
  end

  # A bounded read cut into pieces of at most `cap` slots, in order.
  defp split({lo, hi}, cap) when is_integer(lo) and is_integer(hi) and hi - lo > cap,
    do: [{lo, lo + cap} | split({lo + cap, hi}, cap)]

  defp split(read, _cap), do: [read]
end
