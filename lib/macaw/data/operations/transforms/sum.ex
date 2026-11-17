defmodule Macaw.Data.Operations.Transforms.Sum do
  @moduledoc """
  `sum` (spec/04 §4.10): `aggregate` with `fn: "sum"`, `as` `"sum"` by default. It is
  vocabulary a design writes, not a deprecated alias.
  """
  @behaviour Macaw.Data.Transform

  alias Macaw.Data.Operations.Aggregates
  alias Macaw.Data.Operations.{Option, Step}
  alias Macaw.Data.Operations.Transforms.Aggregate

  @impl true
  def name, do: "sum"

  @impl true
  def options do
    [
      {"field", %Option{type: :field, required: true, doc: "the column summed"}},
      {"by", %Option{type: {:one_of, [:field, {:list, :field}]}, default: nil, doc: "the group"}},
      {"as", %Option{type: :name, default: "sum", doc: "the sum's column"}}
    ]
  end

  @impl true
  def needs, do: []

  @impl true
  def outputs(node, columns), do: Aggregate.group_outputs(node, Aggregates.Sum, columns)

  @impl true
  def run(node, table, context), do: Step.answer(__MODULE__, node, table, context)

  # A combine (spec/04 §1.4): each chunk's groups summed exactly, the sums merged.
  @impl true
  def class(_node), do: :combine

  @impl true
  def reads, do: []

  @impl true
  def bind(node, table, _context), do: Aggregate.group_bind(node, Aggregates.Sum, table)

  @impl true
  # The bound context alone: a chunk's part depends not on where it sits (`:at`, `:rows`),
  # so its step key holds while other chunks come and go.
  def resolve(_node, _view, bound), do: Map.drop(bound, [:at, :rows])

  @impl true
  def chunk(node, view, bound),
    do: Aggregate.group_chunk(node, Aggregates.Sum, view, bound, name())

  @impl true
  def combine(node, a, b), do: Aggregate.group_combine(Aggregates.Sum, node, a, b)

  # An inverse update while every reading is an integer (spec/04 §1.5).
  @impl true
  def update(node, partial, change, _bound),
    do: Aggregate.group_update(Aggregates.Sum, node, partial, change)

  @impl true
  def finish(node, merged, at), do: Aggregate.group_finish(node, Aggregates.Sum, merged, at)
end
