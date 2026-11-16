defmodule Macaw.Data.Operations.DensityTest do
  # `density` (spec/04 §4.12, macaw_data#309): a kernel density estimate at evenly spaced
  # points, each group's bandwidth bound over the whole input and the kernels summed
  # exactly a chunk at a time. Errors are values: a malformed option or a reading past a
  # float's range is a fault, never a raise.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Ops, Operations, Table}
  alias Macaw.Data.Derived.Sandbox
  alias Macaw.Data.Operations.Transforms.Density
  alias Macaw.Data.Test.Storage

  @registry Operations.registry()
  @gaussian 0.3989422804014327

  defp run(node, rows), do: @registry |> Operations.apply!([node], rows) |> Table.rows!()

  defp checked(node) do
    {:ok, [checked]} = Operations.validate(@registry, [node], %{})
    checked
  end

  # Scott's rule as vega-statistics states it, over plain floats.
  defp scott(values) do
    n = length(values)
    mean = Enum.sum(values) / n

    sd =
      if n < 2, do: 0, else: :math.sqrt(Enum.sum(for v <- values, do: (v - mean) ** 2) / (n - 1))

    {:ok, q1} = Operations.aggregate(@registry, "quantile", values, %{p: 0.25})
    {:ok, q3} = Operations.aggregate(@registry, "quantile", values, %{p: 0.75})
    s = Enum.find([min(sd, (q3 - q1) / 1.34), sd, abs(q1), 1], &(&1 != 0))
    1.06 * s * :math.pow(n, -0.2)
  end

  defp estimate(values, x, h, :gaussian),
    do:
      Enum.sum(for v <- values, do: @gaussian * :math.exp(-(((x - v) / h) ** 2) / 2)) /
        (length(values) * h)

  defp estimate(values, x, h, :epanechnikov) do
    kernels = for v <- values, u = (x - v) / h, abs(u) <= 1, do: 0.75 * (1 - u * u)
    Enum.sum(kernels) / (length(values) * h)
  end

  describe "the estimate (spec/04 §4.12)" do
    @tag verifies: "operations-density-estimate"
    test "64 points over the readings' extent, each the kernels' mean over the bandwidth" do
      values = [1, 2, 2.5, 4, 7, 7.5]
      rows = Enum.map(values, &%{v: &1}) ++ [%{v: nil}, %{w: 3}]
      h = scott(values)
      out = run(%{op: "density", field: :v}, rows)

      assert length(out) == 64
      assert hd(out)["value"] == 1.0
      assert List.last(out)["value"] == 7.5
      assert Enum.map(out, &Map.keys/1) |> Enum.uniq() == [["density", "value"]]

      for %{"value" => x, "density" => d} <- out,
          do: assert_in_delta(d, estimate(values, x, h, :gaussian), 1.0e-12)

      # The points are evenly spaced, both ends included.
      xs = Enum.map(out, & &1["value"])

      for [a, b] <- Enum.chunk_every(xs, 2, 1, :discard),
          do: assert_in_delta(b - a, 6.5 / 63, 1.0e-12)
    end

    @tag verifies: "operations-density-estimate"
    test "kernel, bandwidth, extent, n and as are the node's" do
      values = [0, 1, 1, 3]
      rows = Enum.map(values, &%{v: &1})

      out =
        run(
          %{
            op: "density",
            field: "v",
            kernel: :epanechnikov,
            bandwidth: 1.5,
            extent: [5, -2],
            n: 8,
            as: ["x", :y]
          },
          rows
        )

      assert Enum.map(out, & &1["x"]) == Enum.map(0..7, &(-2 * (1 - &1 / 7) + 5 * (&1 / 7)))

      for %{"x" => x, y: d} <- out,
          do: assert_in_delta(d, estimate(values, x, 1.5, :epanechnikov), 1.0e-12)

      # One reading: no deviation and no IQR, so the spread is |q1|, else 1.
      assert [%{"density" => d} | _] = run(%{op: "density", field: "v", n: 2}, [%{v: 0}])
      assert_in_delta d, @gaussian / 1.06, 1.0e-12
      assert [%{"density" => d} | _] = run(%{op: "density", field: "v", n: 2}, [%{v: 4}])
      assert_in_delta d, @gaussian / (1.06 * 4), 1.0e-12

      # No readings yield no rows.
      assert run(%{op: "density", field: "v"}, [%{v: nil}, %{w: 1}]) == []
      assert run(%{op: "density", field: "v", by: "k"}, []) == []
    end

    @tag verifies: "operations-density-estimate"
    test "by groups estimate apart, in order of first appearance, each over its own readings" do
      rows =
        for {k, v} <- [{"b", 1}, {"a", 10}, {"b", 2}, {"a", 14}, {"b", 6}, {nil, 3}, {"a", nil}],
            do: %{k: k, v: v}

      out = run(%{op: "density", field: "v", by: :k, n: 3}, rows)
      assert Enum.map(out, & &1.k) == ~w(b b b a a a) ++ [nil, nil, nil]

      for {k, values} <- [{"b", [1, 2, 6]}, {"a", [10, 14]}, {nil, [3]}] do
        group = Enum.filter(out, &(&1.k == k))
        assert hd(group)["value"] == Enum.min(values) * 1.0
        assert List.last(group)["value"] == Enum.max(values) * 1.0

        for %{"value" => x, "density" => d} <- group,
            do: assert_in_delta(d, estimate(values, x, scott(values), :gaussian), 1.0e-12)
      end

      # Its outputs name the columns its run answers.
      {:ok, table} = Operations.apply(@registry, [%{op: "density", field: "v", by: :k}], rows)
      {:ok, input} = Table.from(rows)

      assert Operations.outputs(
               @registry,
               [%{op: "density", field: "v", by: :k}],
               Operations.columns(input)
             ) ==
               {:ok, Operations.columns(table)}

      assert Operations.columns(table) == [
               {:k, :text},
               {"value", :number},
               {"density", :number}
             ]
    end

    @tag verifies: "operations-density-estimate"
    test "a stored function calls it through Ops, and its faults are values" do
      rows = [%{v: 1}, %{v: 2}, %{v: 4}]

      {:ok, compiled} =
        Sandbox.compile(
          ~S|fn rows -> Macaw.Data.Ops.transform!(rows, "density", %{field: "v", n: 4}) end|
        )

      assert Sandbox.run(compiled, [rows]) ==
               {:ok, Ops.transform!(rows, "density", %{field: "v", n: 4})}

      assert Ops.transform([%{v: "x"}], "density", %{field: "v"}) ==
               {:error, [{[0, "field"], {:reads, :number}}]}

      for {key, value} <- [n: 1, kernel: "box", extent: [1], bandwidth: 0, as: ["a"], by: 3] do
        assert {:error, [{[0, path], {:type, _}}]} =
                 Ops.transform(rows, "density", %{:field => "v", key => value})

        assert path == Atom.to_string(key)
      end

      # Arithmetic past a float's range is a fault at the key it comes from.
      huge = [%{v: 1.0e308}, %{v: -1.0e308}]

      assert Ops.transform(huge, "density", %{field: "v"}) ==
               {:error, [{[0, "field"], :overflow}]}

      assert Ops.transform(rows, "density", %{field: "v", extent: [-(10 ** 400), 1]}) ==
               {:error, [{[0, "extent"], :overflow}]}

      assert Ops.transform(rows, "density", %{field: "v", bandwidth: 5.0e-324}) ==
               {:error, [{[0, "bandwidth"], :overflow}]}
    end
  end

  describe "the integral (spec/04 §4.12)" do
    @tag verifies: "operations-density-integral"
    # The trapezoid rule over 8001 points, 0.01 apart: exact enough for a Gaussian of any
    # width (Scott's rule's among them), and for an Epanechnikov kernel, whose ends are
    # kinks, at a bandwidth of 0.4 and more.
    property "the density integrates to 1 over a wide extent, for either kernel" do
      check all(
              values <- list_of(integer(-5..5), min_length: 1, max_length: 12),
              {kernel, bandwidth} <-
                one_of([
                  tuple(
                    {constant(:gaussian), one_of([constant(nil), float(min: 0.1, max: 3.0)])}
                  ),
                  tuple({constant(:epanechnikov), float(min: 0.4, max: 3.0)})
                ]),
              max_runs: 25
            ) do
        node = %{op: "density", field: "v", kernel: kernel, extent: [-40, 40], n: 8001}
        node = if bandwidth, do: Map.put(node, :bandwidth, bandwidth), else: node
        densities = node |> run(Enum.map(values, &%{v: &1})) |> Enum.map(& &1["density"])
        integral = 0.01 * (Enum.sum(densities) - (hd(densities) + List.last(densities)) / 2)
        assert_in_delta integral, 1.0, 1.0e-3
      end
    end
  end

  describe "the merge (spec/04 §1.4, §4.12)" do
    @tag verifies: "operations-density-chunks"
    property "a combine whose bandwidth is the whole input's: every chunking gives the same bits" do
      check all(
              rows <-
                list_of(
                  fixed_map(%{
                    "v" => one_of([float(min: -50.0, max: 50.0), integer(-9..9), constant(nil)]),
                    "k" => member_of(["a", "b", nil])
                  }),
                  max_length: 40
                ),
              by <- member_of([nil, "k"]),
              kernel <- member_of([:gaussian, :epanechnikov]),
              max_runs: 40
            ) do
        table =
          Table.new!([
            {"v", :number, Enum.map(rows, & &1["v"])},
            {"k", :category, Enum.map(rows, & &1["k"])}
          ])

        node = %{op: "density", field: "v", kernel: kernel, n: 9}
        node = if by, do: Map.put(node, :by, by), else: node
        whole = Operations.apply!(@registry, [node], Storage.chunked(table, :one))

        for size <- [1, 3, 7] do
          assert Table.rows!(Operations.apply!(@registry, [node], Storage.chunked(table, size))) ==
                   Table.rows!(whole)
        end
      end
    end

    @tag verifies: "operations-density-chunks"
    test "it is a combine, its bandwidth bound once over every chunk" do
      assert Density.class(checked(%{op: "density", field: "v"})) == :combine

      # A chunk of one reading alone would take a bandwidth of 1.06; the whole input's
      # is Scott's over all four.
      table = Storage.chunked(Table.new!([{"v", :number, [0, 1, 2, 9]}]), 1)
      node = checked(%{op: "density", field: "v"})
      bound = Density.bind(node, table, %{})
      assert %{[] => {0, 9, h, 4}} = bound.groups
      assert_in_delta h, scott([0, 1, 2, 9]), 1.0e-12
    end
  end
end
