defmodule Macaw.Data.Operations.Transforms.Outliers do
  @moduledoc """
  `outliers` (spec/04 §4.15): the rows whose reading of `field` lies beyond its group's
  box-plot fences, the rows a box plot draws as points beside the box `aggregate(fn:
  "box")` writes. A group is a distinct value of `by` (a list of fields groups by every
  one, a `nil` value a group of its own), or every row without `by`. The fences lie
  `whisker` IQRs beyond the group's quartiles, as `box`'s do
  (`Macaw.Data.Operations.Aggregates.Box.fences/2`), so the two agree by construction.

  The rows are kept as they are, every column, in the input's order: gathered from the
  input's buffers, nothing added.
  """
  @behaviour Macaw.Data.Transform

  alias Macaw.Data.{Operations, Table}
  alias Macaw.Data.Operations.{Option, Step, Transforms}
  alias Macaw.Data.Operations.Aggregates.Box
  alias Macaw.Data.Operations.Transforms.Aggregate

  @impl true
  def name, do: "outliers"

  @impl true
  def options do
    [
      Transforms.field_option(),
      {"by", %Option{type: {:one_of, [:field, {:list, :field}]}, default: nil, doc: "the group"}},
      {"whisker", %Option{type: :positive, default: 1.5, doc: "the whiskers' reach, in IQRs"}}
    ]
  end

  @impl true
  def needs, do: []

  @impl true
  def outputs(_node, columns), do: columns

  @impl true
  def run(node, table, context), do: Step.answer(__MODULE__, node, table, context)

  # A global step (spec/04 §1.4): a group's fences read every one of its readings, in every
  # chunk. Each chunk's part is its keys and readings; the merge finds each group's fences
  # and gathers the rows beyond them across the chunks.
  @impl true
  def class(_node), do: :global

  @impl true
  def reads, do: []

  @impl true
  def bind(%{"field" => field, "by" => by}, table, _context) do
    names = Table.names(table)
    name = Transforms.name_in(names, field)

    case Transforms.readings(table, name, :number) do
      :ok -> %{field: {field, name}, by: Enum.map(by_list(by), &Transforms.name_in(names, &1))}
      {:error, reason} -> {:error, {"field", reason}}
    end
  end

  @impl true
  # The bound context alone: a chunk's part depends not on where it sits (`:at`, `:rows`),
  # so its step key holds while other chunks come and go.
  def resolve(_node, _view, bound), do: Map.drop(bound, [:at, :rows])

  @impl true
  def chunk(_node, view, bound), do: Aggregate.global_chunk(view, bound, name())

  @impl true
  def finish(%{"whisker" => whisker}, partials, %{input: input, key: key}) do
    rows =
      partials
      |> Enum.with_index()
      |> Enum.flat_map(fn {{keys, readings}, v} ->
        [keys, readings]
        |> Enum.zip_with(fn [k, reading] -> {k, reading} end)
        |> Enum.with_index(fn row, i -> {row, {v, i}} end)
      end)

    groups =
      rows
      |> Enum.reduce(%{}, fn
        {{_k, nil}, _pick}, groups -> groups
        {{k, reading}, _pick}, groups -> Map.update(groups, k, [reading], &[reading | &1])
      end)
      |> Enum.reduce_while(%{}, fn {k, readings}, fences ->
        case Box.fences(readings, %{"whisker" => whisker}) do
          {:error, _reason} = fault -> {:halt, fault}
          fenced -> {:cont, Map.put(fences, k, fenced)}
        end
      end)

    case groups do
      {:error, reason} ->
        {:error, {"field", reason}}

      fences ->
        picks =
          for {{k, reading}, pick} <- rows,
              reading != nil,
              Box.outlier?(reading, Map.fetch!(fences, k)),
              do: pick

        Step.gather(input, picks, Operations.columns(input), %{}, key)
    end
  end

  defp by_list(nil), do: []
  defp by_list(by) when is_list(by), do: by
  defp by_list(by), do: [by]
end
