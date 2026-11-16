defmodule Macaw.Data.Operations.AggregatesEndsBoxTest do
  # `first`, `last` and `box` (spec/04 §5, macaw_data#309): the readings at the ends, with
  # their combining forms merged in chunk order, and a box plot's summary by `quantile`'s
  # interpolation and `whisker` IQRs. Errors are values: a malformed whisker is a fault.
  use ExUnit.Case, async: true
  use ExUnitProperties

  @moduletag :capture_log

  alias Macaw.Data.{Ops, Table}
  alias Macaw.Data.Derived.Sandbox
  alias Macaw.Data.Operations
  alias Macaw.Data.Operations.Aggregates
  alias Macaw.Data.Operations.Aggregates.{Box, First, Last, Quantile}

  @registry Operations.registry()

  defp agg(name, values, options \\ %{}) do
    {:ok, value} = Operations.aggregate(@registry, name, values, options)
    value
  end

  defp reading do
    one_of([
      integer(-1000..1000),
      float(min: -1.0e6, max: 1.0e6),
      string(:alphanumeric, max_length: 3),
      constant(~U[2026-01-01 00:00:00Z]),
      constant(~D[2026-01-02]),
      constant(:ok)
    ])
  end

  # The readings cut into runs at the cuts' sizes, the rest last; empty runs kept, since
  # a chunk may hold no reading of a field.
  defp runs(values, cuts) do
    {runs, rest} =
      Enum.reduce(cuts, {[], values}, fn cut, {runs, rest} ->
        {run, rest} = Enum.split(rest, cut)
        {[run | runs], rest}
      end)

    Enum.reverse([rest | runs])
  end

  defp state(module, run), do: Enum.reduce(run, module.init(%{}), &module.step(&2, &1, %{}))

  # A tree of merges over the states in order: the run split at `at`, each side merged.
  defp tree(_module, [state], _at), do: state

  defp tree(module, states, at) do
    {a, b} = Enum.split(states, max(1, rem(at, length(states))))
    module.merge(tree(module, a, at + 1), tree(module, b, at + 3), %{})
  end

  describe "first and last (spec/04 §5)" do
    @tag verifies: "operations-statistics-first-last"
    test "the readings at the first and the last place, of any kind, nil of none" do
      assert agg("first", [3, 1, 4]) == 3
      assert agg("last", [3, 1, 4]) == 4
      assert agg("first", [nil, nil, 2.5, nil, 7]) == 2.5
      assert agg("last", [2.5, 7, nil]) == 7
      assert agg("first", ["down", "up"]) == "down"
      assert agg("last", [~D[2026-01-01], ~U[2026-01-02 00:00:00Z]]) == ~U[2026-01-02 00:00:00Z]
      assert agg("first", [[1, 2], {3, 4}]) == [1, 2]
      assert agg("last", [1, "mixed", :kinds]) == :kinds
      for name <- ~w(first last), do: assert(agg(name, []) == nil)
      for name <- ~w(first last), do: assert(agg(name, [nil]) == nil)

      for module <- [First, Last] do
        assert module.reads() == :any
        assert module.keeps_unit?()

        for type <- [:number, :time, :category, :term],
            do: assert(module.output(type, %{}) == type)
      end

      assert Ops.aggregate([5, 6, 7], "first") == {:ok, 5}
      assert Ops.aggregate!([5, 6, 7], "last") == 7

      assert Ops.aggregate([1], "first", %{whisker: 1}) ==
               {:error, [{["whisker"], {:invalid_for, "first"}}]}
    end

    @tag verifies: "operations-statistics-first-last"
    property "their combining form equals the whole input under every chunking and grouping" do
      check all(
              values <- list_of(reading(), max_length: 30),
              cuts <- list_of(integer(0..8), max_length: 6),
              at <- integer(0..10)
            ) do
        states_of = fn module -> Enum.map(runs(values, cuts), &state(module, &1)) end

        for module <- [First, Last] do
          whole = module.reduce(values, %{})
          assert whole == if(module == First, do: List.first(values), else: List.last(values))

          folded = Enum.reduce(states_of.(module), &module.merge(&2, &1, %{}))
          assert module.finish(folded, %{}) === whole
          assert module.finish(tree(module, states_of.(module), at), %{}) === whole
        end
      end
    end

    @tag verifies: "operations-statistics-first-last"
    property "aggregate and bin by first, last, min and max give OHLC under every chunking" do
      check all(
              rows <-
                list_of(
                  fixed_map(%{
                    "k" => member_of(["a", "b", "c"]),
                    "v" => one_of([integer(-50..50), float(min: -50.0, max: 50.0), constant(nil)])
                  }),
                  min_length: 1,
                  max_length: 24
                ),
              cuts <- list_of(integer(1..5), max_length: 5)
            ) do
        whole =
          Table.new!([
            {"k", :category, Enum.map(rows, & &1["k"])},
            {"v", :number, Enum.map(rows, & &1["v"])}
          ])

        chunked =
          rows
          |> runs(cuts)
          |> Enum.reject(&(&1 == []))
          |> Enum.map(fn run ->
            Table.new!([
              {"k", :category, Enum.map(run, & &1["k"])},
              {"v", :number, Enum.map(run, & &1["v"])}
            ])
          end)
          |> Enum.reduce(fn piece, acc ->
            {:ok, joined} = Table.append(acc, piece)
            joined
          end)

        for name <- ~w(first last min max) do
          grouped = %{"op" => "aggregate", "field" => "v", "fn" => name, "by" => "k"}
          binned = %{"op" => "bin", "field" => "v", "fn" => name, "thresholds" => 3}

          {:ok, expected} = Operations.apply(@registry, [grouped], whole, %{})
          {:ok, got} = Operations.apply(@registry, [grouped], chunked, %{})
          assert Table.rows!(got) == Table.rows!(expected)

          for row <- Table.rows!(expected) do
            readings = for %{"k" => k, "v" => v} <- rows, k == row["k"], do: v
            assert row[name] === agg(name, readings)
          end

          {:ok, bins} = Operations.apply(@registry, [binned], whole, %{})
          {:ok, chunked_bins} = Operations.apply(@registry, [binned], chunked, %{})
          assert Table.rows!(chunked_bins) == Table.rows!(bins)

          for row <- Table.rows!(bins), do: assert(row["count"] === agg(name, row["values"]))
        end
      end
    end
  end

  describe "box (spec/04 §5)" do
    @tag verifies: "operations-statistics-box"
    test "the quartiles, the whiskers' ends and the outliers in order" do
      assert agg("box", [1, 2, 3, 4, 5, 6, 7, 8, 100, -50]) ==
               %{q1: 2.25, median: 4.5, q3: 6.75, low: 1, high: 8, outliers: [100, -50]}

      # A wider whisker takes the outliers in; nils are dropped.
      assert agg("box", [1, nil, 2, 3, 4, 5, 6, 7, 8, 100, -50], %{whisker: 30}) ==
               %{q1: 2.25, median: 4.5, q3: 6.75, low: -50, high: 100, outliers: []}

      assert agg("box", [7]) == %{q1: 7, median: 7, q3: 7, low: 7, high: 7, outliers: []}
      assert agg("box", []) == nil
      assert agg("box", [nil]) == nil

      # A whisker small enough leaves no reading within the fences.
      assert agg("box", [0, 10], %{"whisker" => 0.01}) ==
               %{q1: 2.5, median: 5.0, q3: 7.5, low: nil, high: nil, outliers: [0, 10]}

      assert Box.output(:number, %{}) == :term
      assert Box.keeps_unit?()
      assert Box.reads() == :number
      refute function_exported?(Box, :step, 3)
      refute function_exported?(Box, :merge, 3)
    end

    @tag verifies: "operations-statistics-box"
    test "a malformed whisker or reading is a fault, never a raise" do
      for whisker <- [0, -1, "1.5", nil, :wide, [1], %{}, {1}] do
        assert Operations.aggregate(@registry, "box", [1, 2, 3], %{whisker: whisker}) ==
                 {:error, [{["whisker"], {:type, :positive}}]}

        assert {:error, [{[0, "whisker"], {:type, :positive}}]} =
                 Operations.apply(
                   @registry,
                   [%{op: "aggregate", field: :v, fn: "box", whisker: whisker}],
                   [%{v: 1}]
                 )
      end

      assert Operations.aggregate(@registry, "box", [1, "2"], %{}) ==
               {:error, [{["values"], {:reads, :number}}]}

      assert Operations.aggregate(@registry, "box", [1], %{p: 0.5}) ==
               {:error, [{["p"], {:invalid_for, "box"}}]}

      assert Operations.format_error({["whisker"], {:type, :positive}}) =~ "whisker"
    end

    @tag verifies: "operations-statistics-box"
    test "a reach past a float's range bounds no reading; a quartile past it is :overflow" do
      assert agg("box", [1, 2, 3], %{whisker: 1.0e308}).outliers == []

      # The IQR past the range is read by halves: a quarter of it is still a bound.
      huge = [-1.0e308, 1.0e308, 0.0, 0.0]

      assert agg("box", huge, %{whisker: 0.25}) ==
               %{
                 q1: -2.5e307,
                 median: 0.0,
                 q3: 2.5e307,
                 low: 0.0,
                 high: 0.0,
                 outliers: [-1.0e308, 1.0e308]
               }

      assert Operations.aggregate(@registry, "box", [-1.0e308, 1.0e308], %{}) ==
               {:error, [{["values"], :overflow}]}
    end

    @tag verifies: "operations-statistics-box"
    property "box agrees with quantile, and its outliers are exactly the readings beyond the whiskers" do
      check all(
              values <-
                list_of(one_of([integer(-1000..1000), float(min: -1.0e4, max: 1.0e4)]),
                  min_length: 1,
                  max_length: 40
                ),
              whisker <- one_of([constant(1.5), float(min: 0.01, max: 4.0), integer(1..3)])
            ) do
        box = agg("box", values, %{whisker: whisker})

        assert box.q1 === agg("quantile", values, %{p: 0.25})
        assert box.median === agg("quantile", values, %{p: 0.5})
        assert box.q3 === agg("quantile", values, %{p: 0.75})

        reach = (box.q3 - box.q1) * whisker
        {below, above} = {box.q1 - reach, box.q3 + reach}
        within = Enum.filter(values, &(&1 >= below and &1 <= above))

        assert box.outliers == Enum.reject(values, &(&1 >= below and &1 <= above))
        assert box.low == if(within == [], do: nil, else: Enum.min(within))
        assert box.high == if(within == [], do: nil, else: Enum.max(within))
        assert box == Box.reduce(values, %{"whisker" => whisker})
        assert Quantile.at(Aggregates.sorted("box", values), 0.5) === box.median
      end
    end

    @tag verifies: "operations-statistics-box"
    property "never raises: generated whiskers and readings answer a value or faults in words" do
      check all(
              values <- list_of(one_of([reading(), constant(nil)]), max_length: 8),
              options <-
                one_of([
                  constant(%{}),
                  map(one_of([reading(), constant(nil), float(), integer()]), &%{whisker: &1}),
                  map(term(), &%{"whisker" => &1}),
                  map(term(), &%{whisker: 1, extra: &1})
                ]),
              name <- member_of(~w(box first last))
            ) do
        for answer <- [
              Operations.aggregate(@registry, name, values, options),
              Ops.aggregate(values, name, options)
            ] do
          case answer do
            {:ok, _value} ->
              :ok

            {:error, [_ | _] = faults} ->
              for fault <- faults, do: assert(is_binary(Operations.format_error(fault)))
          end
        end

        node = Map.merge(options, %{op: "aggregate", field: :v, fn: name})

        case Operations.apply(@registry, [node], Enum.map(values, &%{v: &1})) do
          {:ok, %Table{}} ->
            :ok

          {:error, [_ | _] = faults} ->
            for fault <- faults, do: assert(is_binary(Operations.format_error(fault)))
        end
      end
    end
  end

  describe "in a stored function (spec/04 §6)" do
    @tag verifies: "operations-sandbox-calls"
    test "first, last and box are reachable through Ops by literal name" do
      source = ~S"""
      fn rows ->
        cpu = Enum.map(rows, & &1.cpu)

        %{
          open: Macaw.Data.Ops.aggregate!(cpu, "first"),
          close: Macaw.Data.Ops.aggregate!(cpu, "last"),
          box: Macaw.Data.Ops.aggregate!(cpu, "box", %{whisker: 1}),
          bad: Macaw.Data.Ops.aggregate(cpu, "box", %{whisker: -1})
        }
      end
      """

      rows = for cpu <- [30, 90, 50, 10, 400], do: %{cpu: cpu}
      {:ok, compiled} = Sandbox.compile(source, [])
      assert {:ok, answer} = Sandbox.run(compiled, [rows])

      assert answer["open"] == 30
      assert answer["close"] == 400
      box = answer["box"]
      assert Map.new(box, fn {k, v} -> {to_string(k), v} end)["outliers"] == [400]
      # The reasons spelled as the function's literals are (spec/04 §6.1).
      assert answer["bad"] == {:error, [{["whisker"], {"type", "positive"}}]}
    end
  end
end
