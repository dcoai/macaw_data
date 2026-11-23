defmodule Macaw.Data.Source.Manager.Reader do
  @moduledoc false
  # A reader's window read from a source manager's published index alone (spec/01
  # §6.4.3): `Macaw.Data.Source.Manager.read/3`. The chunks the window's slots cover as one
  # table, stating the served facts of the slots it reads, finished as a source that honors
  # none of the request.

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Source.{Description, Finish, Ranges, Request, Subscriptions}
  alias Macaw.Data.Source.Manager.Index

  @doc false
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
           Delivery.new(table,
             schema: Schema.version(schema),
             served: served(index, request.window)
           ) do
      Finish.finish(delivery, %Description{schema: schema}, request)
    end
  end

  def read(%Index{schema: nil}, _lookup, %Request{}), do: {:error, :nothing_published}

  # The served facts of the slots a window reads: `capped` when a capped read held any of
  # them, `reduced_by: :source` when the source reduced any of them itself.
  defp served(%Index{served: served} = index, window) do
    range = if index.whole or window == nil, do: {nil, nil}, else: outer(index.axis, window)

    within? = fn fact ->
      case Map.get(served, fact) do
        ranges when is_list(ranges) -> Ranges.intersect([range], ranges) != []
        _none -> false
      end
    end

    served
    |> Map.take([:resolution, :complete_until, :stale, :note, :position])
    |> Map.to_list()
    |> Kernel.++(if within?.(:capped), do: [capped: true], else: [])
    |> Kernel.++(if within?.(:reduced_by), do: [reduced_by: :source], else: [])
  end

  defp outer(axis, window), do: Subscriptions.slots_of(axis, window, :outer)

  defp wanted(%Index{whole: true}, _window), do: fn _k -> true end
  defp wanted(%Index{}, nil), do: fn _k -> true end

  defp wanted(%Index{axis: axis}, window) do
    {lo, hi} = outer(axis, window)
    fn k -> k != nil and (lo == nil or k >= lo) and (hi == nil or k < hi) end
  end
end
