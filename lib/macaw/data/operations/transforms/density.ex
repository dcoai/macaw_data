defmodule Macaw.Data.Operations.Transforms.Density do
  @moduledoc """
  `density` (spec/04 §4.12): a kernel density estimate of `field`'s readings, `nil`s
  dropped, at `n` evenly spaced points over their extent or the `extent` given, one row
  a point, `as`'s two columns holding the point and its density. With `by`, one estimate
  a group, in order of first appearance, each over its own readings, extent and
  bandwidth, for a violin or a ridgeline per category.

  The kernel is `gaussian` or `epanechnikov`, the bandwidth `bandwidth`, else Scott's
  normal reference rule over the group's readings: `1.06 · min(σ, IQR / 1.34) · n^(−1/5)`,
  falling back to `σ`, then `|q1|`, then `1` where that is zero.
  """
  @behaviour Macaw.Data.Transform

  alias Macaw.Data.{Checked, Exact, Operations, Table}
  alias Macaw.Data.Operations.{Option, Step, Transforms}
  alias Macaw.Data.Operations.Aggregates.{Deviation, Quantile}
  alias Macaw.Data.Table.{Chunk, Column}

  # 1 / √(2π), the Gaussian kernel's height.
  @gaussian 0.3989422804014327

  @impl true
  def name, do: "density"

  @impl true
  def options do
    [
      Transforms.field_option(),
      {"by", %Option{type: {:one_of, [:field, {:list, :field}]}, default: nil, doc: "the group"}},
      {"extent",
       %Option{type: {:pair, :number}, default: nil, doc: "the span; the readings' by default"}},
      {"n", %Option{type: {:integer, 2}, default: 64, doc: "the points, evenly spaced"}},
      {"kernel",
       %Option{type: {:enum, [:gaussian, :epanechnikov]}, default: :gaussian, doc: "the kernel"}},
      {"bandwidth",
       %Option{type: :positive, default: nil, doc: "the kernel's width; Scott's rule by default"}},
      {"as",
       %Option{type: {:pair, :name}, default: ["value", "density"], doc: "the point and density"}}
    ]
  end

  @impl true
  def needs, do: []

  @impl true
  def outputs(%{"by" => by, "as" => [value, density]}, columns) do
    for(name <- by_list(by), do: {name, Transforms.type_of(columns, name)}) ++
      [{value, :number}, {density, :number}]
  end

  @impl true
  def run(node, table, context), do: Step.answer(__MODULE__, node, table, context)

  # A combine (spec/04 §1.4): each group's extent and bandwidth are bound over the whole
  # input once, never a chunk's; each chunk's part is every group's kernel sums at the
  # points over its own readings, summed exactly, and the parts merge by adding the sums,
  # so any chunking gives the same bits.
  @impl true
  def class(_node), do: :combine

  @impl true
  def reads, do: []

  @impl true
  def bind(%{"field" => field, "by" => by} = node, table, _context) do
    names = Table.names(table)
    name = Transforms.name_in(names, field)
    by = Enum.map(by_list(by), &Transforms.name_in(names, &1))

    case Transforms.readings(table, name, :number) do
      :ok ->
        {order, readings} =
          table
          |> Table.chunks()
          |> Enum.reduce({[], %{}}, &collect(&1, name, by, &2))

        bound_groups(node, Enum.reverse(order), readings, name, by)

      {:error, reason} ->
        {:error, {"field", reason}}
    end
  end

  # Each group's extent, bandwidth and count, in order of first appearance, or the first
  # group's fault.
  defp bound_groups(node, order, readings, name, by) do
    Enum.reduce_while(order, %{name: name, by: by, groups: %{}}, fn key, bound ->
      case group(node, readings |> Map.fetch!(key) |> Enum.reverse()) do
        {:ok, params} -> {:cont, put_in(bound, [:groups, key], params)}
        {:error, _fault} = error -> {:halt, error}
      end
    end)
  end

  # A group's `{lo, hi, h, count}`: its extent (the node's, else its readings'), its
  # bandwidth and its count of readings; `{:error, {key, :overflow}}` when the bandwidth or
  # the points are past a float's range.
  defp group(node, readings) do
    sorted = readings |> Enum.sort() |> List.to_tuple()
    count = tuple_size(sorted)

    {lo, hi} =
      case node["extent"] do
        nil -> {elem(sorted, 0), elem(sorted, count - 1)}
        [a, b] -> {min(a, b), max(a, b)}
      end

    with {:points, [_ | _]} <- {:points, points(lo, hi, node["n"])},
         h when is_number(h) <- node["bandwidth"] || scott(sorted, readings) do
      {:ok, {lo, hi, h, count}}
    else
      {:points, :overflow} ->
        {:error, {if(node["extent"], do: "extent", else: "field"), :overflow}}

      :overflow ->
        {:error, {"field", :overflow}}
    end
  end

  # Scott's normal reference rule, as vega-statistics reads it: `1.06 · s · n^(−1/5)`, `s`
  # the least of σ and IQR / 1.34 that is not zero, else `|q1|`, else 1. `:overflow` when
  # it is past a float's range, or so small it is zero.
  defp scott(sorted, readings) do
    count = tuple_size(sorted)

    sigma =
      case Deviation.reduce(readings, %{}) do
        nil -> 0
        {:error, :overflow} -> :overflow
        sigma -> sigma
      end

    q1 = Quantile.at(sorted, 0.25)
    q3 = Quantile.at(sorted, 0.75)
    iqr = if is_number(q1) and is_number(q3), do: Checked.subtract(q3, q1), else: :overflow

    with true <- is_number(sigma) and is_number(iqr),
         scaled when is_number(scaled) <- Checked.divide(iqr, 1.34),
         spread = spread([min(sigma, scaled), sigma, abs(q1), 1]),
         h when is_number(h) and h > 0 <-
           1.06 |> Checked.multiply(spread) |> Checked.multiply(:math.pow(count, -0.2)) do
      h
    else
      _overflow -> :overflow
    end
  end

  defp spread([s | rest]) when s == 0, do: spread(rest)
  defp spread([s | _rest]), do: s

  # The `n` points evenly spaced over `[lo, hi]`, `lo · (1 − t) + hi · t`, both ends
  # included; `:overflow` for an extent past a float's range.
  defp points(lo, hi, n) do
    points =
      for i <- 0..(n - 1) do
        t = i / (n - 1)
        Checked.add(Checked.multiply(lo, 1 - t), Checked.multiply(hi, t))
      end

    if :overflow in points, do: :overflow, else: points
  end

  @impl true
  # The bound context alone: a chunk's part depends not on where it sits (`:at`, `:rows`),
  # so its step key holds while other chunks come and go.
  def resolve(_node, _view, bound), do: Map.drop(bound, [:at, :rows])

  # One chunk's groups in order of first appearance, each with its extent and bandwidth
  # and, at each point, the exact sum of its readings' kernels.
  @impl true
  # Ungrouped, each point's sum folds the field's run where it lies
  # (`Transforms.fold_view/4`), and a chunk with no reading has no group.
  def chunk(%{"kernel" => kernel, "n" => n}, {chunk, first, count} = view, %{by: []} = bound)
      when bound.name != nil do
    %{name: name, groups: groups} = bound

    if Column.Read.count_valid(Chunk.packed(chunk, name), first, count) == 0 do
      {[], %{}}
    else
      {lo, hi, h, _count} = params = Map.fetch!(groups, [])

      sums =
        for x <- points(lo, hi, n) do
          Transforms.fold_view(view, name, Exact.zero(), fn
            nil, sum -> sum
            v, sum -> Exact.add(sum, kernel(kernel, x, v, h))
          end)
        end

      {[[]], %{[] => {params, sums}}}
    end
  end

  def chunk(%{"kernel" => kernel, "n" => n}, view, %{name: name, by: by, groups: groups}) do
    {order, readings} = collect(view, name, by, {[], %{}})

    sums =
      Map.new(readings, fn {key, values} ->
        {lo, hi, h, _count} = params = Map.fetch!(groups, key)
        {key, {params, sums(kernel, points(lo, hi, n), Enum.reverse(values), h)}}
      end)

    {Enum.reverse(order), sums}
  end

  defp sums(kernel, points, values, h) do
    for x <- points do
      Enum.reduce(values, Exact.zero(), &Exact.add(&2, kernel(kernel, x, &1, h)))
    end
  end

  # A reading's kernel at `x`, its distance in bandwidths `u = (x − v) / h`. A distance
  # past a float's range is far enough to be zero, as one past 40 bandwidths is.
  defp kernel(kernel, x, v, h) do
    case scaled(x, v, h) do
      :overflow -> 0.0
      u when abs(u) > 40 -> 0.0
      u -> at(kernel, u)
    end
  end

  defp at(:gaussian, u), do: @gaussian * :math.exp(-u * u / 2)
  defp at(:epanechnikov, u) when abs(u) <= 1, do: 0.75 * (1 - u * u)
  defp at(:epanechnikov, _u), do: 0.0

  # `(x − v) / h`, the BEAM's own where no term can pass a float's range.
  defp scaled(x, v, h) do
    case Checked.subtract(x, v) do
      :overflow -> :overflow
      d when abs(d) < 1.0e290 and h >= 1.0e-10 and h < 1.0e290 -> d / h
      d -> Checked.divide(d, h)
    end
  end

  @impl true
  def combine(_node, {order_a, a}, {order_b, b}) do
    sums =
      Map.merge(a, b, fn _key, {params, sums_a}, {params, sums_b} ->
        {params, Enum.zip_with(sums_a, sums_b, &Exact.merge/2)}
      end)

    {order_a ++ Enum.reject(order_b, &Map.has_key?(a, &1)), sums}
  end

  @impl true
  def finish(%{"n" => n} = node, merged, %{input: input, key: key}) do
    {order, sums} = merged || {[], %{}}

    estimates =
      Enum.map(order, fn group ->
        {{lo, hi, h, count}, group_sums} = Map.fetch!(sums, group)
        {group, points(lo, hi, n), Enum.map(group_sums, &density(&1, count, h))}
      end)

    if Enum.any?(estimates, fn {_group, _points, densities} -> :overflow in densities end) do
      {:error, {if(node["bandwidth"], do: "bandwidth", else: "field"), :overflow}}
    else
      columns = outputs(node, Operations.columns(input))
      groups = Enum.flat_map(estimates, fn {group, _, _} -> List.duplicate(group, n) end)

      values =
        Enum.with_index(by_list(node["by"]), fn _name, i -> Enum.map(groups, &Enum.at(&1, i)) end) ++
          [
            Enum.flat_map(estimates, &elem(&1, 1)),
            Enum.flat_map(estimates, &elem(&1, 2))
          ]

      Step.output(input, key, Enum.zip_with(columns, values, fn {c, t}, v -> {c, t, v} end))
    end
  end

  # A point's density, the kernels' sum over the count and the bandwidth: `:overflow` when
  # a bandwidth small enough puts it past a float's range.
  defp density(sum, count, h) do
    {:ok, total} = Exact.value(sum)
    total |> Checked.divide(count) |> Checked.divide(h)
  end

  # A view's readings by group, `nil`s dropped: the groups newest first and each one's
  # readings newest first, added to `acc`.
  defp collect({_chunk, _first, count} = view, name, by, acc) do
    keys =
      case by do
        [] -> List.duplicate([], count)
        by -> by |> Enum.map(&Transforms.view_values(view, &1)) |> Enum.zip_with(& &1)
      end

    keys
    |> Enum.zip(Transforms.view_values(view, name))
    |> Enum.reduce(acc, fn
      {_key, nil}, acc ->
        acc

      {key, reading}, {order, groups} ->
        case groups do
          %{^key => readings} -> {order, %{groups | key => [reading | readings]}}
          _ -> {[key | order], Map.put(groups, key, [reading])}
        end
    end)
  end

  defp by_list(nil), do: []
  defp by_list(by) when is_list(by), do: by
  defp by_list(by), do: [by]
end
