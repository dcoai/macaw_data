defmodule Macaw.Data.Operations.Transforms.Cumulative do
  @moduledoc """
  `cumulative` (spec/04 §4.13): along the rows' order, or ascending `order`'s, a running
  `fn` of `field`'s readings (`sum`, `count`, `min`, `max` or `mean`) as the new column
  `as`, each row holding the statistic of every reading up to and including its own,
  `nil`s dropped. It starts again at each change of `by`'s value along that order. The
  running value is the statistic's own streaming form (spec/04 §5), so a sum is exact
  and the last row's value is the statistic of every reading. With `before`, a second
  column of that name holds the statistic of the readings strictly before the row, the
  statistic's empty value at a run's start: a waterfall bar's start, beside `as`'s end.
  """
  @behaviour Macaw.Data.Transform

  alias Macaw.Data.{Checked, Exact, Operations, Table}
  alias Macaw.Data.Operations.{Aggregates, Option, Step, Transforms}
  alias Macaw.Data.Source.Order

  @fns %{
    sum: Aggregates.Sum,
    count: Aggregates.Count,
    min: Aggregates.Min,
    max: Aggregates.Max,
    mean: Aggregates.Mean
  }

  @impl true
  def name, do: "cumulative"

  @impl true
  def options do
    [
      Transforms.field_option(),
      {"fn",
       %Option{
         type: {:enum, [:sum, :count, :min, :max, :mean]},
         default: :sum,
         doc: "the running statistic"
       }},
      {"order",
       %Option{type: :field, default: nil, doc: "the column ordered by; the rows' order else"}},
      {"by",
       %Option{
         type: {:one_of, [:field, {:list, :field}]},
         default: nil,
         doc: "where it starts again"
       }},
      {"as", %Option{type: :name, default: "cumulative", doc: "the running value's column"}},
      {"before",
       %Option{
         type: :name,
         default: nil,
         doc: "a column of the value before the row; none by default"
       }}
    ]
  end

  # `before` names a column of its own, never `as`'s (spec/04 §3.1).
  @impl true
  def check(%{"as" => as, "before" => before}) do
    if before != nil and Transforms.spell(before) == Transforms.spell(as),
      do: [{"before", {:duplicate, before}}],
      else: []
  end

  @impl true
  def needs, do: []

  @impl true
  def outputs(%{"field" => field, "fn" => fun, "as" => as} = node, columns) do
    type = Map.fetch!(@fns, fun).output(Transforms.type_of(columns, field), %{})
    before = if node["before"], do: [{node["before"], type}], else: []
    Transforms.put_columns(columns, [{as, type} | before])
  end

  @impl true
  def run(node, table, context), do: Step.answer(__MODULE__, node, table, context)

  # A global step (spec/04 §1.4): a row's running value reads every row before it, in
  # every chunk before its own, and an exact sum's value past a float's range is the
  # step's fault, which only the whole input shows. Each chunk's part is its readings,
  # `by`'s keys and `order`'s readings; the merge runs the statistic along the order and
  # gathers the rows across the chunks with the new column.
  @impl true
  def class(_node), do: :global

  @impl true
  def reads, do: []

  @impl true
  def bind(%{"field" => field, "fn" => fun, "order" => order, "by" => by}, table, _context) do
    names = Table.names(table)
    name = Transforms.name_in(names, field)

    case Transforms.readings(table, name, Macaw.Data.Aggregate.reads(Map.fetch!(@fns, fun))) do
      :ok ->
        %{
          field: name,
          order: order && Transforms.name_in(names, order),
          by: Enum.map(by_list(by), &Transforms.name_in(names, &1))
        }

      {:error, reason} ->
        {:error, {"field", reason}}
    end
  end

  @impl true
  # The bound context alone: a chunk's part depends not on where it sits (`:at`, `:rows`),
  # so its step key holds while other chunks come and go.
  def resolve(_node, _view, bound), do: Map.drop(bound, [:at, :rows])

  # Along the rows' order with no `by`, every row's running value reads only the field, so
  # the merge folds each chunk's run of it where it lies (`Transforms.fold_view/4`), and a
  # chunk's part is its count of rows.
  @impl true
  def chunk(_node, {_chunk, _first, count}, %{order: nil, by: []}), do: {:rows, count}

  def chunk(_node, {_chunk, _first, count} = view, %{field: field, order: order, by: by}) do
    keys =
      case by do
        [] -> List.duplicate([], count)
        by -> by |> Enum.map(&Transforms.view_values(view, &1)) |> Enum.zip_with(& &1)
      end

    orders = if order, do: Transforms.view_values(view, order), else: List.duplicate(nil, count)
    Enum.zip([Transforms.view_values(view, field), keys, orders])
  end

  @impl true
  # The path is the one `chunk/3` chose, read from its parts, so the two never disagree:
  # an `order` or `by` naming no column resolves to none there, whatever the node says.
  def finish(%{"fn" => fun, "field" => field} = node, [{:rows, _} | _] = partials, at) do
    %{input: input, key: key} = at
    {init, step, finish} = form(Map.fetch!(@fns, fun))
    name = Transforms.name_in(Table.names(input), field)

    {values, _state} =
      Enum.reduce(Table.chunks(input), {[], init}, fn view, held ->
        Transforms.fold_view(view, name, held, fn
          nil, {values, state} -> {[finish.(state) | values], state}
          reading, {values, state} -> running_row(step.(state, reading), values, finish)
        end)
      end)

    picks =
      for {{:rows, count}, v} <- Enum.with_index(partials), i <- 0..(count - 1)//1, do: {v, i}

    # Along the rows with no `by`, the value before a row is the row before's value, and
    # the empty value before the first: read from the values, nothing run again.
    values = Enum.reverse(values)

    befores =
      if node["before"] && values != [], do: [finish.(init) | Enum.drop(values, -1)]

    gathered(node, input, key, picks, values, befores || [])
  end

  def finish(%{"fn" => fun, "order" => order} = node, partials, at) do
    %{input: input, key: key} = at
    aggregate = Map.fetch!(@fns, fun)

    rows =
      partials
      |> Enum.with_index()
      |> Enum.flat_map(fn {rows, v} ->
        rows |> Enum.with_index() |> Enum.map(fn {row, i} -> {row, {v, i}} end)
      end)
      |> ordered(order, input)

    {values, befores} = running(aggregate, rows, node["before"] != nil)
    gathered(node, input, key, Enum.map(rows, &elem(&1, 1)), values, befores)
  end

  # The rows gathered across the chunks at the picks, the running value added under `as`
  # and, with `before`, the value before each row; or the fault of a value no float holds.
  # A value before a row is a value after the row before it, so only the values after
  # need looking at.
  defp gathered(%{"as" => as} = node, input, key, picks, values, befores) do
    case Enum.find(values, &match?({:error, _}, &1)) do
      nil ->
        columns = outputs(node, Operations.columns(input))

        added =
          if node["before"], do: %{as => values, node["before"] => befores}, else: %{as => values}

        Step.gather(input, picks, columns, added, key)

      {:error, reason} ->
        {:error, {"field", reason}}
    end
  end

  # The rows in the input's order, or stably by `order`'s readings ascending, as `sort`
  # orders them under the column's type, `nil` last.
  defp ordered(rows, nil, _input), do: rows

  defp ordered(rows, order, input) do
    type = Table.column_type(input, Transforms.name_in(Table.names(input), order))
    Order.sort_by(rows, [{:asc, Order.key(type), fn {{_v, _k, o}, _pick} -> o end}])
  end

  # Each row's running value, the statistic's state stepped by every reading since the
  # last change of key, finished at the row; and the value before it, the state finished
  # before its reading is stepped.
  defp running(aggregate, rows, before?) do
    {init, step, finish} = form(aggregate)

    {values, {_last, befores}} =
      Enum.map_reduce(rows, {nil, []}, fn {{reading, key, _order}, _pick}, {last, befores} ->
        state =
          case last do
            {^key, state} -> state
            _start -> init
          end

        befores = if before?, do: [finish.(state) | befores], else: befores
        state = if reading == nil, do: state, else: step.(state, reading)
        {finish.(state), {{key, state}, befores}}
      end)

    {values, Enum.reverse(befores)}
  end

  defp running_row(state, values, finish), do: {[finish.(state) | values], state}

  # The statistic's streaming form, read at every row. A sum's, and a mean's, is a running
  # exact sum (`Macaw.Data.Exact.running_add/2`): the same value, to the bit, as the
  # statistic's state finished, at one count of each float's units rather than one a read.
  defp form(Aggregates.Sum), do: {Exact.running_zero(), &Exact.running_add/2, &summed/1}

  defp form(Aggregates.Mean) do
    {{Exact.running_zero(), 0},
     fn {sum, n}, reading -> {Exact.running_add(sum, reading), n + 1} end,
     fn
       {_sum, 0} ->
         nil

       {sum, n} ->
         with value when is_number(value) <- summed(sum),
              do: Aggregates.checked(Checked.divide(value, n))
     end}
  end

  defp form(aggregate),
    do: {aggregate.init(%{}), &aggregate.step(&1, &2, %{}), &aggregate.finish(&1, %{})}

  defp summed(sum) do
    case Exact.running_value(sum) do
      {:ok, value} -> value
      {:error, :overflow} = beyond -> beyond
    end
  end

  defp by_list(nil), do: []
  defp by_list(by) when is_list(by), do: by
  defp by_list(by), do: [by]
end
