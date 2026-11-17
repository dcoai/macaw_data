defmodule Macaw.Data.Operations.SecondCutTest do
  # The second-cut statistics as columns (spec/04 §4.10, §4.13–§4.18, macaw_data#336,
  # #337): several aggregates in one group step, box written as packed float columns with
  # its outliers as rows, unpack and explode, a time bucket, cumulative's value before a
  # row and a week numbered from its start. Errors are values: every fault is answered,
  # never raised.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Ops, Operations, Table}
  alias Macaw.Data.Derived.Sandbox
  alias Macaw.Data.Operations.{Aggregates, Option, Step}
  alias Macaw.Data.Operations.Transforms.{Aggregate, Bucket, Explode, Outliers, Unpack}
  alias Macaw.Data.Test.Storage

  @registry Operations.registry()

  defp run(node, source), do: @registry |> Operations.apply!([node], source) |> Table.rows!()

  defp checked(node) do
    {:ok, [checked]} = Operations.validate(@registry, [node], %{})
    checked
  end

  defp column(rows, name), do: Enum.map(rows, & &1[name])

  # The step's outputs agree with the columns its run answers.
  defp outputs_agree(node, source) do
    {:ok, input} = Table.from(source)
    result = Operations.apply!(@registry, [node], input)

    assert Operations.outputs(@registry, [node], Operations.columns(input)) ==
             {:ok, Operations.columns(result)}
  end

  defp sandboxed(code, rows) do
    {:ok, compiled} = Sandbox.compile(code)
    Sandbox.run(compiled, [rows])
  end

  defp chunkings(table), do: for(size <- [:one, 1, 3, 7], do: Storage.chunked(table, size))

  # The forms of a column's packed pieces in a table.
  defp forms(table, name),
    do: for({column, _first, _count} <- Table.packed(table, name), do: elem(column, 0))

  @candles [
    %{t: 1, p: 10.0, k: "a"},
    %{t: 2, p: 12.5, k: "b"},
    %{t: 3, p: 9.0, k: "a"},
    %{t: 4, p: nil, k: "a"},
    %{t: 5, p: 11.0, k: "b"},
    %{t: 6, p: 13.0, k: "a"}
  ]

  describe "validation between options (spec/04 §3.1)" do
    @tag verifies: "operations-validate-agreed"
    test "check/1's faults are answered with the node's others, once each option holds its type" do
      fault = fn node -> Operations.validate(@registry, [node], %{}) end

      assert fault.(%{op: "aggregate", fn: "sum"}) == {:error, [{[0, "field"], :required}]}

      assert fault.(%{op: "aggregate", field: "p", fields: ["p"], fn: "sum"}) ==
               {:error, [{[0, "fields"], {:conflicts, "field"}}]}

      assert fault.(%{op: "aggregate", fields: ["p"], fn: ["sum", "max"]}) ==
               {:error, [{[0, "fields"], {:length, 2}}]}

      assert fault.(%{op: "aggregate", field: "p", fn: ["sum", "max"], as: ["s"]}) ==
               {:error, [{[0, "as"], {:length, 2}}]}

      assert fault.(%{op: "aggregate", field: "p", fn: "box", as: "b"}) ==
               {:error, [{[0, "as"], {:type, {:list, :name, 5, 5}}}]}

      assert fault.(%{op: "aggregate", field: "p", fn: "sum", as: ["a", "b"]}) ==
               {:error, [{[0, "as"], {:type, :name}}]}

      assert fault.(%{op: "aggregate", field: "p", fn: ["sum", "max"], as: ["x", "x"]}) ==
               {:error, [{[0, "as"], {:duplicate, "x"}}]}

      assert fault.(%{op: "aggregate", fields: ["p", "t"], fn: "sum"}) ==
               {:error, [{[0, "as"], {:duplicate, "sum"}}]}

      assert fault.(%{op: "bin", field: "p", fn: "box", as: "b"}) ==
               {:error, [{[0, "as"], {:type, {:list, :name, 5, 5}}}]}

      assert fault.(%{op: "bin", field: "p", fn: "sum", as: ["b"]}) ==
               {:error, [{[0, "as"], {:type, :name}}]}

      assert fault.(%{op: "unpack", field: "m", keys: ["a", "b"], types: [:number]}) ==
               {:error, [{[0, "types"], {:length, 2}}]}

      assert fault.(%{op: "cumulative", field: "p", before: "cumulative"}) ==
               {:error, [{[0, "before"], {:duplicate, "cumulative"}}]}

      for every <- [1.0e-7, 1.0e13, 1.0e308] do
        assert fault.(%{op: "bucket", field: "t", every: every}) ==
                 {:error, [{[0, "every"], {:type, :interval}}]}
      end

      # With every other fault, at its own index; never while an option is of the wrong
      # type, whose fault is the one answered.
      assert fault.(%{op: "aggregate", fn: "sum", by: 3}) ==
               {:error, [{[0, "by"], {:type, {:one_of, [:field, {:list, :field}]}}}]}

      assert Operations.validate(
               @registry,
               [%{op: "sort", field: 1}, %{op: "aggregate", fn: ["sum", "nope"]}],
               %{}
             ) ==
               {:error,
                [
                  {[0, "field"], {:type, :field}},
                  {[1, "fn"], {:unknown, :aggregate, "nope"}}
                ]}

      for {reason, words} <- [
            {{:length, 2}, "step 1, as: must name 2, one for each it pairs with"},
            {{:conflicts, "field"}, "step 1, as: cannot be given with field"},
            {{:duplicate, "x"}, ~s(step 1, as: names the column "x" twice)},
            {{:reads, :map}, "step 1, as: reads a value that is not a map"},
            {{:reads, :list}, "step 1, as: reads a value that is not a list"},
            {{:type, :aggregates}, "step 1, as: is the name of an aggregate, or a list of them"}
          ] do
        assert Operations.format_error({[0, "as"], reason}) == words
        assert Ops.format_error({[0, "as"], reason}) == words
      end
    end
  end

  describe "option types (spec/04 §1.3)" do
    @tag verifies: "operations-option-types"
    test "aggregates and an interval are checked to their modules and their seconds" do
      assert Option.check(@registry, :aggregates, "sum") == {:ok, Aggregates.Sum}

      assert Option.check(@registry, :aggregates, ["first", :max]) ==
               {:ok, [Aggregates.First, Aggregates.Max]}

      assert Option.check(@registry, :aggregates, ["sum", "mode"]) ==
               {:error, {:unknown, :aggregate, "mode"}}

      for bad <- [[], 3, [3], ["sum", 3]] do
        assert Option.check(@registry, :aggregates, bad) == {:error, {:type, :aggregates}}
      end

      for {spelled, seconds} <- [
            {90, 90},
            {0.5, 0.5},
            {"30s", 30},
            {"15m", 900},
            {"1h", 3_600},
            {"2d", 172_800},
            {"1w", 604_800},
            {[1, :day], 86_400},
            {[2, "hour"], 7_200}
          ] do
        assert Option.check(@registry, :interval, spelled) == {:ok, seconds}
      end

      for bad <- [0, -1, "1y", "h", "0h", "1.5h", [0, :day], [1, :fortnight], nil] do
        assert Option.check(@registry, :interval, bad) == {:error, {:type, :interval}}
      end
    end
  end

  describe "several aggregates in one step (spec/04 §4.10)" do
    @tag verifies: "operations-group-many"
    test "one row a group holds each aggregate under its name, each as it is alone" do
      node = %{
        op: "aggregate",
        field: "p",
        fn: ~w(first max min last),
        as: ~w(open high low close),
        by: "k"
      }

      assert run(node, @candles) == [
               %{"k" => "a", "open" => 10.0, "high" => 13.0, "low" => 9.0, "close" => 13.0},
               %{"k" => "b", "open" => 12.5, "high" => 12.5, "low" => 11.0, "close" => 11.0}
             ]

      # Each aggregate of its own field, under its own name by default.
      rows = run(%{op: "aggregate", fields: ["p", "t"], fn: ["mean", "median"]}, @candles)
      assert rows == [%{"mean" => 11.1, "median" => 3.5}]

      # One aggregate over each field, named apart.
      rows = run(%{op: "aggregate", fields: ["p", "t"], fn: "sum", as: ["sp", "st"]}, @candles)
      assert rows == [%{"sp" => 55.5, "st" => 21}]

      # Equal to each run alone.
      for {fun, as} <- [{"first", "open"}, {"max", "high"}, {"min", "low"}, {"last", "close"}] do
        alone = run(%{op: "aggregate", field: "p", fn: fun, by: "k"}, @candles)
        assert column(alone, fun) == column(run(node, @candles), as)
      end

      # A quantile's p is the node's, and a pair field reads points.
      rows = run(%{op: "aggregate", field: "t", fn: ["quantile", "count"], p: 0.5}, @candles)
      assert rows == [%{"quantile" => 3.5, "count" => 6}]

      rows = run(%{op: "aggregate", fields: [["t", "t"], "t"], fn: ["slope", "max"]}, @candles)
      assert rows == [%{"slope" => 1.0, "max" => 6}]
    end

    @tag verifies: "operations-group-many"
    test "a combine when every aggregate combines, global else; outputs, Ops and faults" do
      assert Aggregate.class(checked(%{op: "aggregate", field: "p", fn: ~w(first max)})) ==
               :combine

      assert Aggregate.class(checked(%{op: "aggregate", field: "p", fn: ~w(max median)})) ==
               :global

      for node <- [
            %{op: "aggregate", field: "p", fn: ~w(first max min last), by: "k"},
            %{op: "aggregate", fields: ["p", "t"], fn: ~w(sum box), by: "k"},
            %{op: "aggregate", field: "p", fn: ["deviation", "max"]}
          ] do
        outputs_agree(node, @candles)
      end

      assert sandboxed(
               ~S|fn rows -> Macaw.Data.Ops.transform!(rows, "aggregate", %{field: "p", fn: ["min", "max"], as: ["lo", "hi"]}) end|,
               @candles
             ) == {:ok, [%{"lo" => 9.0, "hi" => 13.0}]}

      # An aggregate's fault is at its field: at fields for one of them.
      words = [%{p: 1, w: "x"}]

      assert Ops.transform(words, "aggregate", %{fields: ["p", "w"], fn: ["sum", "mean"]}) ==
               {:error, [{[0, "fields"], {:reads, :number}}]}

      assert Ops.transform(words, "aggregate", %{field: "w", fn: ["count", "mean"]}) ==
               {:error, [{[0, "field"], {:reads, :number}}]}

      huge = [%{p: 1.0e308}, %{p: 1.0e308}]

      assert Ops.transform(huge, "aggregate", %{field: "p", fn: ["max", "sum"]}) ==
               {:error, [{[0, "field"], :overflow}]}
    end

    @tag verifies: "operations-group-many"
    property "every chunking and every grouping of the partials gives equal? results" do
      check all(
              values <-
                list_of(one_of([integer(-50..50), float(min: -1.0e3, max: 1.0e3), constant(nil)]),
                  min_length: 1,
                  max_length: 30
                ),
              keys <- list_of(member_of(["a", "b", "c", nil]), length: length(values)),
              fns <- member_of([~w(first max min last), ~w(count sum mean), ~w(sum median)]),
              by <- member_of([nil, "k"]),
              max_runs: 40
            ) do
        table = Table.new!([{"v", :number, values}, {"k", :category, keys}])
        node = %{op: "aggregate", field: "v", fn: fns}
        node = if by, do: Map.put(node, :by, by), else: node
        whole = Operations.apply!(@registry, [node], Storage.chunked(table, :one))

        for chunked <- chunkings(table) do
          assert Table.equal?(Operations.apply!(@registry, [node], chunked), whole)
        end

        # Every grouping of a combine's partials merges to the same table.
        checked = checked(node)

        if Aggregate.class(checked) == :combine do
          chunked = Storage.chunked(table, 3)
          parts = Step.parts!(Aggregate, checked, chunked, %{})
          partials = Enum.map(parts, &Step.chunk(Aggregate, checked, &1))
          keys = Enum.map(parts, & &1.key)

          right =
            case Enum.reverse(partials) do
              [last | rest] -> Enum.reduce(rest, last, &Aggregate.combine(checked, &1, &2))
            end

          left = Step.merge(Aggregate, checked, partials, chunked, keys)

          assert Table.equal?(
                   left,
                   Aggregate.finish(checked, right, merge_at(checked, chunked, keys))
                 )

          assert Table.rows!(left) == Table.rows!(whole)
        end

        # Each aggregate is its own run's.
        for fun <- fns do
          alone = Operations.apply!(@registry, [%{node | fn: fun}], table)

          assert Table.column(alone, fun) === Table.column(whole, fun)
        end
      end
    end

    defp merge_at(checked, input, keys) do
      identity = Macaw.Data.Table.Digest.term(%{"module" => Aggregate, "node" => checked})
      %{input: input, key: {identity, keys}, context: %{}}
    end
  end

  describe "box as columns (spec/04 §4.10, §4.15)" do
    @tag verifies: "operations-group-box-columns"
    test "aggregate and bin write box's five numbers as packed float64 columns" do
      rows =
        for i <- 1..20,
            do: %{k: if(rem(i, 2) == 0, do: "a", else: "b"), v: if(i == 19, do: 100, else: i)}

      {:ok, input} = Table.from(rows)

      out =
        Operations.apply!(@registry, [%{op: "aggregate", field: "v", fn: "box", by: "k"}], input)

      assert Table.names(out) == ["k", "q1", "median", "q3", "low", "high"]

      for name <- ~w(q1 median q3 low high) do
        assert Table.column_type(out, name) == :number
        assert forms(out, name) == [:float64]
      end

      for {k, readings} <- [
            {"b", for(i <- 1..20//2, do: if(i == 19, do: 100, else: i))},
            {"a", Enum.to_list(2..20//2)}
          ] do
        box = Aggregates.Box.reduce(readings, %{"whisker" => 1.5})
        [row] = Enum.filter(Table.rows!(out), &(&1["k"] == k))

        for name <- [:q1, :median, :q3, :low, :high],
            do: assert(row[Atom.to_string(name)] === Map.fetch!(box, name) / 1)
      end

      # Under as's five names, and from bin.
      named = run(%{op: "aggregate", field: "v", fn: "box", as: ~w(a b c d e)}, rows)
      assert Map.keys(hd(named)) |> Enum.sort() == ~w(a b c d e)

      binned =
        Operations.apply!(@registry, [%{op: "bin", field: "v", fn: "box", thresholds: 2}], input)

      assert Table.names(binned) == ~w(x0 x1 y0 q1 median q3 low high values)
      assert forms(binned, "q1") == [:float64]

      # nil where it is nil: no reading within a whisker small enough, no readings at all.
      assert [%{"low" => nil, "high" => nil}] =
               run(%{op: "aggregate", field: "v", fn: "box", whisker: 1.0e-9}, [
                 %{v: 0},
                 %{v: 10}
               ])

      assert [%{"k" => "x", "q1" => nil}] =
               run(%{op: "aggregate", field: "v", fn: "box", by: "k"}, [%{k: "x", v: nil}])

      # A number past a float's range has no float column: a fault at the field.
      assert Ops.transform([%{v: 10 ** 400}], "aggregate", %{field: "v", fn: "box"}) ==
               {:error, [{[0, "field"], :overflow}]}
    end

    @tag verifies: "operations-group-box-columns"
    property "each column is box's value under every chunking, and outliers are its outliers" do
      check all(
              values <-
                list_of(
                  one_of([integer(-100..100), float(min: -1.0e3, max: 1.0e3), constant(nil)]),
                  min_length: 1,
                  max_length: 30
                ),
              keys <- list_of(member_of(["a", "b"]), length: length(values)),
              whisker <- member_of([0.5, 1.5, 3]),
              max_runs: 40
            ) do
        table =
          Table.new!([
            {"v", :number, values},
            {"k", :category, keys},
            {"i", :number, Enum.to_list(1..length(values))}
          ])

        node = %{op: "aggregate", field: "v", fn: "box", by: "k", whisker: whisker}
        whole = Operations.apply!(@registry, [node], Storage.chunked(table, :one))
        outliers = %{op: "outliers", field: "v", by: "k", whisker: whisker}
        kept = Operations.apply!(@registry, [outliers], Storage.chunked(table, :one))

        for chunked <- chunkings(table) do
          assert Table.equal?(Operations.apply!(@registry, [node], chunked), whole)
          assert Table.equal?(Operations.apply!(@registry, [outliers], chunked), kept)
        end

        rows = Table.rows!(table)

        for row <- Table.rows!(whole) do
          readings = for r <- rows, r["k"] == row["k"], r["v"] != nil, do: r["v"]
          box = Aggregates.Box.reduce(readings, %{"whisker" => whisker})

          for name <- [:q1, :median, :q3, :low, :high] do
            expected = box && Map.fetch!(box, name)
            assert row[Atom.to_string(name)] === (expected && expected / 1)
          end
        end

        expected =
          for k <- ["a", "b"],
              readings = for(r <- rows, r["k"] == k, r["v"] != nil, do: r["v"]),
              box = Aggregates.Box.reduce(readings, %{"whisker" => whisker}),
              box != nil,
              outlier <- box.outliers,
              do: {k, outlier}

        found = for r <- Table.rows!(kept), do: {r["k"], r["v"]}
        assert Enum.sort(found) == Enum.sort(expected)

        assert Enum.map(Table.rows!(kept), & &1["i"]) ==
                 Enum.sort(Enum.map(Table.rows!(kept), & &1["i"]))
      end
    end
  end

  describe "outliers (spec/04 §4.15)" do
    @tag verifies: "operations-outliers-rows"
    test "the rows beyond their group's fences, every column, in input order" do
      rows =
        for i <- 1..20,
            do: %{
              id: i,
              k: if(rem(i, 2) == 0, do: "a", else: "b"),
              v: if(i in [3, 19], do: 100 * i, else: i)
            }

      assert run(%{op: "outliers", field: "v", by: "k"}, rows) == [
               %{id: 3, k: "b", v: 300},
               %{id: 19, k: "b", v: 1900}
             ]

      # A wide whisker keeps none; no by fences every row together; a nil is no outlier.
      assert run(%{op: "outliers", field: "v", whisker: 1000}, rows) == []

      assert [%{id: 3}, %{id: 19}] =
               run(%{op: "outliers", field: "v"}, rows ++ [%{id: 21, k: "a", v: nil}])

      assert run(%{op: "outliers", field: "v"}, []) == []

      assert Outliers.class(checked(%{op: "outliers", field: "v"})) == :global
      outputs_agree(%{op: "outliers", field: "v", by: "k"}, rows)

      assert sandboxed(
               ~S|fn rows -> Macaw.Data.Ops.transform!(rows, "outliers", %{field: "v"}) end|,
               rows
             ) == {:ok, [%{id: 3, k: "b", v: 300}, %{id: 19, k: "b", v: 1900}]}

      assert Ops.transform([%{v: "x"}], "outliers", %{field: "v"}) ==
               {:error, [{[0, "field"], {:reads, :number}}]}

      assert Ops.transform([%{v: 10 ** 400}, %{v: -(10 ** 400)}], "outliers", %{field: "v"}) ==
               {:error, [{[0, "field"], :overflow}]}

      assert {:error, [{[0, "whisker"], {:type, :positive}}]} =
               Ops.transform(rows, "outliers", %{field: "v", whisker: 0})
    end
  end

  describe "unpack (spec/04 §4.16)" do
    @maps [
      %{n: 1, m: %{"x" => "a", q1: 1}},
      %{n: 2, m: nil},
      %{n: 3, m: %{"q1" => 3.5}}
    ]

    @tag verifies: "operations-unpack-columns"
    test "one column a key, by either spelling, nil where none, of its type" do
      assert run(%{op: "unpack", field: "m", keys: ["q1", :x]}, @maps) == [
               %{:n => 1, :m => %{"x" => "a", q1: 1}, "q1" => 1, :x => "a"},
               %{:n => 2, :m => nil, "q1" => nil, :x => nil},
               %{:n => 3, :m => %{"q1" => 3.5}, "q1" => 3.5, :x => nil}
             ]

      node = %{
        op: "unpack",
        field: "m",
        keys: ["q1", "x"],
        as: ["lo", "label"],
        types: [:number, :category]
      }

      {:ok, input} = Table.from(@maps)
      out = Operations.apply!(@registry, [node], input)
      assert Table.column(out, "lo") == [1, nil, 3.5]
      assert Table.column_type(out, "lo") == :number
      assert Table.column_type(out, "label") == :category
      outputs_agree(node, @maps)

      assert Unpack.class(checked(node)) == :row

      for chunked <- chunkings(input),
          do: assert(Table.equal?(Operations.apply!(@registry, [node], chunked), out))

      assert sandboxed(
               ~S|fn rows -> Macaw.Data.Ops.transform!(rows, "unpack", %{field: "m", keys: ["q1"]}) end|,
               [%{m: %{q1: 2}}]
             ) == {:ok, [%{:m => %{q1: 2}, "q1" => 2}]}
    end

    @tag verifies: "operations-unpack-columns"
    test "a reading that is no map and a value not of its type are faults" do
      for no_map <- [3, "m", [1], ~U[2026-01-01 00:00:00Z]] do
        assert Ops.transform([%{m: no_map}], "unpack", %{field: "m", keys: ["a"]}) ==
                 {:error, [{[0, "field"], {:reads, :map}}]}
      end

      assert Ops.transform([%{m: %{a: "x"}}], "unpack", %{
               field: "m",
               keys: ["a"],
               types: [:number]
             }) ==
               {:error, [{[0, "types"], {:reads, :number}}]}

      assert Ops.transform([%{m: %{a: 3}}], "unpack", %{field: "m", keys: ["a"], types: [:time]}) ==
               {:error, [{[0, "types"], {:reads, :instant}}]}

      assert {:error, [{[0, "keys"], {:type, _}}]} =
               Ops.transform(@maps, "unpack", %{field: "m", keys: []})
    end
  end

  describe "explode (spec/04 §4.17)" do
    @lists [%{n: 1, l: [1, 2]}, %{n: 2, l: []}, %{n: 3, l: nil}, %{n: 4, l: [3, nil]}]

    @tag verifies: "operations-explode-rows"
    test "one row an element, in row then list order, carrying the other columns" do
      assert run(%{op: "explode", field: "l"}, @lists) == [
               %{:n => 1, "l" => 1},
               %{:n => 1, "l" => 2},
               %{:n => 4, "l" => 3},
               %{:n => 4, "l" => nil}
             ]

      node = %{op: "explode", field: "l", as: "e", type: :number}
      {:ok, input} = Table.from(@lists)
      out = Operations.apply!(@registry, [node], input)
      assert Table.column(out, "e") == [1, 2, 3, nil]
      assert Table.column(out, :n) == [1, 1, 4, 4]
      assert Table.column(out, :l) == [[1, 2], [1, 2], [3, nil], [3, nil]]
      assert Table.column_type(out, "e") == :number
      outputs_agree(node, @lists)
      assert Explode.class(checked(node)) == :row

      for chunked <- chunkings(input),
          do: assert(Table.equal?(Operations.apply!(@registry, [node], chunked), out))

      assert sandboxed(
               ~S|fn rows -> Macaw.Data.Ops.transform!(rows, "explode", %{field: "l"}) end|,
               [%{l: ["a", "b"]}]
             ) == {:ok, [%{"l" => "a"}, %{"l" => "b"}]}
    end

    @tag verifies: "operations-explode-rows"
    test "a reading that is no list and an element not of its type are faults" do
      for no_list <- [3, "l", %{a: 1}] do
        assert Ops.transform([%{l: no_list}], "explode", %{field: "l"}) ==
                 {:error, [{[0, "field"], {:reads, :list}}]}
      end

      assert Ops.transform([%{l: [1, "x"]}], "explode", %{field: "l", type: :number}) ==
               {:error, [{[0, "type"], {:reads, :number}}]}
    end
  end

  describe "bucket (spec/04 §4.18)" do
    @tag verifies: "operations-bucket-starts"
    test "each reading's bucket start from the epoch; a candle by it" do
      rows = [
        %{t: ~U[2026-01-01 10:17:03Z], p: 1},
        %{t: ~U[2026-01-01 10:59:59.5Z], p: 3},
        %{t: nil, p: 2},
        %{t: ~D[2026-01-02], p: 4},
        %{t: ~N[2026-01-01 11:00:00], p: 5}
      ]

      assert column(run(%{op: "bucket", field: "t", every: "1h"}, rows), "bucket") == [
               ~U[2026-01-01 10:00:00Z],
               ~U[2026-01-01 10:00:00Z],
               nil,
               ~U[2026-01-02 00:00:00Z],
               ~U[2026-01-01 11:00:00Z]
             ]

      assert column(run(%{op: "bucket", field: "t", every: 0.25, as: "q"}, rows), "q") |> hd() ==
               ~U[2026-01-01 10:17:03.000000Z]

      assert column(run(%{op: "bucket", field: "t", every: [1, :day]}, rows), "bucket") |> hd() ==
               ~U[2026-01-01 00:00:00Z]

      # Before the epoch, the bucket holding the instant, never the one after it.
      assert [%{"bucket" => ~U[1969-12-31 23:00:00Z]}] =
               run(%{op: "bucket", field: "t", every: "1h"}, [%{t: ~U[1969-12-31 23:59:59Z]}])

      candle = [
        %{op: "bucket", field: "t", every: "1h"},
        %{
          op: "aggregate",
          field: "p",
          fn: ~w(first max min last),
          as: ~w(open high low close),
          by: "bucket"
        }
      ]

      assert Table.rows!(Operations.apply!(@registry, candle, rows)) == [
               %{
                 "bucket" => ~U[2026-01-01 10:00:00Z],
                 "open" => 1,
                 "high" => 3,
                 "low" => 1,
                 "close" => 3
               },
               %{"bucket" => nil, "open" => 2, "high" => 2, "low" => 2, "close" => 2},
               %{
                 "bucket" => ~U[2026-01-02 00:00:00Z],
                 "open" => 4,
                 "high" => 4,
                 "low" => 4,
                 "close" => 4
               },
               %{
                 "bucket" => ~U[2026-01-01 11:00:00Z],
                 "open" => 5,
                 "high" => 5,
                 "low" => 5,
                 "close" => 5
               }
             ]

      outputs_agree(%{op: "bucket", field: "t", every: "15m"}, rows)
      assert Bucket.class(checked(%{op: "bucket", field: "t", every: 60})) == :row

      assert sandboxed(
               ~S|fn rows -> Macaw.Data.Ops.transform!(rows, "bucket", %{field: "t", every: "1d"}) end|,
               [%{t: ~U[2026-05-04 10:00:00Z]}]
             ) == {:ok, [%{:t => ~U[2026-05-04 10:00:00Z], "bucket" => ~U[2026-05-04 00:00:00Z]}]}

      for no_time <- [5, "soon", :ok] do
        assert Ops.transform([%{t: no_time}], "bucket", %{field: "t", every: 60}) ==
                 {:error, [{[0, "field"], {:reads, :instant}}]}
      end

      assert {:error, [{[0, "every"], {:type, :interval}}]} =
               Ops.transform(rows, "bucket", %{field: "t", every: "1y"})

      assert {:error, [{[0, "every"], :required}]} = Ops.transform(rows, "bucket", %{field: "t"})
    end

    @tag verifies: "operations-bucket-starts"
    property "the greatest multiple of every not after each instant, under every chunking" do
      check all(
              seconds <-
                list_of(one_of([integer(-1_000_000_000..2_000_000_000), constant(nil)]),
                  min_length: 1,
                  max_length: 25
                ),
              micros <- integer(0..999_999),
              kind <- member_of([:utc, :zoned, :naive, :date]),
              every <- member_of([1, 0.5, 60, "15m", "1h", "1d", "1w", [3, :hour], 7_777]),
              max_runs: 60
            ) do
        times = Enum.map(seconds, &(&1 && time(&1 * 1_000_000 + micros, kind)))
        table = Table.new!([{"t", :time, times}])
        node = %{op: "bucket", field: "t", every: every}
        whole = Operations.apply!(@registry, [node], Storage.chunked(table, :one))
        {:ok, span} = Option.check(@registry, :interval, every)
        span = round(span * 1_000_000)

        for {start, time} <- Enum.zip(Table.column(whole, "bucket"), times) do
          case time do
            nil ->
              assert start == nil

            time ->
              at = Macaw.Data.Source.Order.instant(time)
              us = DateTime.to_unix(start, :microsecond)
              assert rem(us, span) == 0 and us <= at and at < us + span
          end
        end

        for chunked <- chunkings(table) do
          out = Operations.apply!(@registry, [node], chunked)
          assert Table.equal?(out, whole)
          assert Enum.uniq(forms(out, "bucket")) == [:utc]
        end
      end
    end

    defp time(us, :utc), do: DateTime.from_unix!(us, :microsecond)
    # The instant in a zone an hour east of UTC: its wall clock an hour on.
    defp time(us, :zoned) do
      utc = time(us, :utc)
      %{DateTime.add(utc, 3600) | utc_offset: 3600, time_zone: "Etc/GMT-1", zone_abbr: "+01"}
    end

    defp time(us, :naive), do: us |> time(:utc) |> DateTime.to_naive()
    defp time(us, :date), do: us |> time(:utc) |> DateTime.to_date()
  end

  describe "cumulative's before (spec/04 §4.13)" do
    @tag verifies: "operations-cumulative-before"
    test "the statistic strictly before each row, the empty value at a run's start" do
      rows = [
        %{v: 1, k: "a", o: 3},
        %{v: 2, k: "a", o: 1},
        %{v: nil, k: "b", o: 2},
        %{v: 4, k: "b", o: 0}
      ]

      out = run(%{op: "cumulative", field: "v", before: "b"}, rows)
      assert column(out, "b") == [0, 1, 3, 3]
      assert column(out, "cumulative") == [1, 3, 3, 7]

      assert column(run(%{op: "cumulative", field: "v", fn: :min, before: "b"}, rows), "b") ==
               [nil, 1, 1, 1]

      by = run(%{op: "cumulative", field: "v", by: "k", before: "b"}, rows)
      assert column(by, "b") == [0, 1, 0, 0]

      ordered = run(%{op: "cumulative", field: "v", order: "o", before: "b"}, rows)
      assert column(ordered, "b") == [0, 4, 6, 6]
      assert column(ordered, "cumulative") == [4, 6, 6, 7]

      outputs_agree(%{op: "cumulative", field: "v", fn: :max, before: "b"}, rows)

      assert sandboxed(
               ~S|fn rows -> Macaw.Data.Ops.transform!(rows, "cumulative", %{field: "v", before: "start", as: "end"}) end|,
               [%{v: 2}, %{v: 3}]
             ) ==
               {:ok, [%{:v => 2, "start" => 0, "end" => 2}, %{:v => 3, "start" => 2, "end" => 5}]}

      assert Ops.transform(rows, "cumulative", %{field: "v", before: :cumulative}) ==
               {:error, [{[0, "before"], {:duplicate, :cumulative}}]}
    end

    @tag verifies: "operations-cumulative-before"
    property "before is the previous row's value within a run, to the bit, under every chunking" do
      check all(
              values <-
                list_of(
                  one_of([float(min: -1.0e12, max: 1.0e12), integer(-1000..1000), constant(nil)]),
                  min_length: 1,
                  max_length: 30
                ),
              fun <- member_of(~w(sum count min max mean)),
              shape <- member_of([:rows, :order, :by]),
              max_runs: 60
            ) do
        n = length(values)
        orders = for i <- 0..(n - 1), do: rem(i * 7, 11)
        keys = for i <- 0..(n - 1), do: if(rem(i, 4) < 2, do: "a", else: "b")

        table =
          Table.new!([{"v", :number, values}, {"o", :number, orders}, {"k", :category, keys}])

        node =
          case shape do
            :rows -> %{op: "cumulative", field: "v", fn: fun, before: "b"}
            :order -> %{op: "cumulative", field: "v", fn: fun, before: "b", order: "o"}
            :by -> %{op: "cumulative", field: "v", fn: fun, before: "b", by: "k"}
          end

        whole = Operations.apply!(@registry, [node], Storage.chunked(table, :one))
        {:ok, empty} = Operations.aggregate(@registry, fun, [], %{})
        rows = Table.rows!(whole)

        rows
        |> Enum.with_index()
        |> Enum.each(fn {row, i} ->
          previous = if i > 0, do: Enum.at(rows, i - 1)
          start? = previous == nil or (shape == :by and previous["k"] != row["k"])
          assert row["b"] === if(start?, do: empty, else: previous["cumulative"])
        end)

        for chunked <- chunkings(table) do
          assert Table.rows!(Operations.apply!(@registry, [node], chunked)) === rows
        end
      end
    end
  end

  describe "time_parts' week (spec/04 §4.14)" do
    @weekdays ~w(monday tuesday wednesday thursday friday saturday sunday)a

    @tag verifies: "operations-time-parts-week"
    test "week counts from week_start, January 1 in week 1, and weekday 1 is week_start" do
      days =
        for d <- ["2026-01-01", "2026-01-03", "2026-01-04", "2026-01-05", "2026-12-31"],
            do: %{d: Date.from_iso8601!(d)}

      sunday =
        run(
          %{
            op: "time_parts",
            field: "d",
            parts: [:week, :weekday, :iso_week],
            week_start: :sunday
          },
          days
        )

      assert column(sunday, "week") == [1, 1, 2, 2, 53]
      assert column(sunday, "weekday") == [5, 7, 1, 2, 5]
      assert column(sunday, "iso_week") == [1, 1, 1, 2, 53]

      monday = run(%{op: "time_parts", field: "d", parts: [:week, :weekday]}, days)
      assert column(monday, "week") == [1, 1, 1, 2, 53]
      assert column(monday, "weekday") == [4, 6, 7, 1, 4]

      assert {:error, [{[0, "week_start"], {:type, _}}]} =
               Ops.transform(days, "time_parts", %{
                 field: "d",
                 parts: [:week],
                 week_start: :someday
               })
    end

    @tag verifies: "operations-time-parts-week"
    property "a new week begins exactly on each week_start day, and weekday counts from it" do
      check all(
              year <- integer(1900..2100),
              start <- member_of(@weekdays),
              max_runs: 40
            ) do
        days = Date.range(Date.new!(year, 1, 1), Date.new!(year, 12, 31))
        rows = Enum.map(days, &%{d: &1})

        out =
          run(
            %{
              op: "time_parts",
              field: "d",
              parts: [:week, :weekday, :iso_week],
              week_start: start
            },
            rows
          )

        first = Enum.find_index(@weekdays, &(&1 == start)) + 1

        assert hd(out)["week"] == 1

        out
        |> Enum.zip(days)
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.each(fn [{a, _}, {b, day}] ->
          new_week? = Date.day_of_week(day) == first
          assert b["week"] == a["week"] + if(new_week?, do: 1, else: 0)
          assert b["week"] <= 54
          assert b["weekday"] == if(new_week?, do: 1, else: a["weekday"] + 1)
        end)

        for {row, day} <- Enum.zip(out, days) do
          assert row["weekday"] == rem(Date.day_of_week(day) - first + 7, 7) + 1
          assert row["iso_week"] == elem(:calendar.iso_week_number(Date.to_erl(day)), 1)

          if start == :monday, do: assert(row["weekday"] == Date.day_of_week(day))
        end
      end
    end
  end
end
