defmodule Macaw.Data.TableTest do
  @moduledoc "`Macaw.Data.Table` (spec/01 §1.1): columnar typed data, and every source shape read at its edge."
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.Table
  alias Macaw.Data.Test.{Gen, Work}

  import Macaw.Data.Test.Storage, only: [storage: 2]

  doctest Table

  # Rows to a column map: the inverse `rows/1` is tested against.
  defp columns(rows) do
    names = rows |> Enum.flat_map(&Map.keys/1) |> Enum.uniq()
    Map.new(names, fn name -> {name, Enum.map(rows, &Map.fetch!(&1, name))} end)
  end

  defp row_gen do
    gen all(t <- integer(), v <- float(), s <- string(:alphanumeric)) do
      %{t: t, v: v, s: s}
    end
  end

  describe "rows/1 over lists" do
    @tag verifies: "table-sources"
    property "a list of rows is itself, zero-copy" do
      check all(rows <- list_of(row_gen())) do
        assert Table.rows!(rows) === rows
      end
    end

    @tag verifies: "table-sources"
    property "rows(columns(rows)) == rows for a column map and a keyword list" do
      check all(rows <- list_of(row_gen(), min_length: 1)) do
        assert Table.rows!(columns(rows)) == rows
        assert Table.rows!(Map.to_list(columns(rows))) == rows
      end
    end

    @tag verifies: "table-sources"
    test "tuple rows pass through" do
      assert Table.rows!([{1, 2}, {3, 4}]) === [{1, 2}, {3, 4}]
    end

    @tag verifies: "table-sources"
    test "the empty list, map and keyword list are []" do
      assert Table.rows!([]) == []
      assert Table.rows!(%{}) == []
    end

    @tag verifies: "table-sources"
    test "string column names stay strings" do
      assert Table.rows!(%{"t" => [1, 2], "v" => [3, 4]}) == [
               %{"t" => 1, "v" => 3},
               %{"t" => 2, "v" => 4}
             ]
    end

    @tag verifies: "table-sources"
    test "a keyword list of columns is columns, not rows, as table reads it" do
      assert Table.rows!(t: [1, 2], v: [3, 4]) == [%{t: 1, v: 3}, %{t: 2, v: 4}]
    end

    @tag verifies: "table-sources"
    test "a keyword list of unequal columns is rows" do
      assert Table.rows!([{:a, [1]}, {:b, [1, 2]}]) == [{:a, [1]}, {:b, [1, 2]}]
    end

    @tag verifies: "table-sources"
    test "a map whose values are not equal-length lists is a fault, and rows!/1 raises it" do
      assert {:error, [{[_name], {:length, _n}}]} = Table.rows(%{t: [1, 2], v: [3]})
      assert {:error, faults} = Table.rows(%{t: 1})
      assert {[:t], {:type, :column}} in faults

      error = assert_raise Macaw.Data.Error, fn -> Table.rows!(%{t: [1, 2], v: [3]}) end
      assert {:error, error.reason} == Table.rows(%{t: [1, 2], v: [3]})
      assert Exception.message(error) =~ ~r/^not a source of rows: [tv]: must hold [12] values/
    end
  end

  describe "rows/1 over Nx and Table.Reader" do
    @tag verifies: "table-sources"
    test "a rank-2 tensor yields one tuple per row" do
      assert Table.rows!(Nx.tensor([[1, 10], [2, 20], [3, 30]])) == [{1, 10}, {2, 20}, {3, 30}]
    end

    @tag verifies: "table-sources"
    test "a rank-1 tensor yields its values" do
      assert Table.rows!(Nx.tensor([1.5, 2.5])) == [1.5, 2.5]
    end

    @tag verifies: "table-sources"
    test "a map or keyword list of rank-1 tensors is columns, as one of lists is" do
      rows = Table.rows!(%{t: [1, 2], v: [3.0, 4.0]})
      assert Table.rows!(%{t: Nx.tensor([1, 2]), v: Nx.tensor([3.0, 4.0])}) == rows
      assert Table.rows!(t: Nx.tensor([1, 2]), v: [3.0, 4.0]) == rows
    end

    @tag verifies: "table-sources"
    test "a column tensor of another rank, or of another length, is a fault" do
      assert {:error, faults} = Table.rows(%{t: Nx.tensor([[1, 2]]), v: [3, 4]})
      assert {[:t], {:type, :column}} in faults
      assert {:error, [{[_name], {:length, _n}}]} = Table.rows(%{t: Nx.tensor([1, 2]), v: [3]})
    end

    @tag verifies: "table-sources"
    test "named/2 names a tensor's columns in order, and passes any other source" do
      assert Table.named(Nx.tensor([[1, 10], [2, 20]]), ["t", "v"]) ==
               {:ok, %{"t" => [1, 2], "v" => [10, 20]}}

      assert Table.named(Nx.tensor([1, 2]), [:v]) == {:ok, %{v: [1, 2]}}
      assert Table.named(Nx.tensor([[1, 10]]), [:t]) == {:error, {:width, 1, 2}}
      assert Table.named(Nx.tensor([1, 2]), [:t, :v]) == {:error, {:width, 2, 1}}
      assert Table.named(Nx.tensor([[[1]]]), [:t]) == {:error, {:rank, 3}}
      assert Table.named(Nx.tensor(1), [:t]) == {:error, {:rank, 0}}
      rows = [%{t: 1}]
      assert Table.named(rows, [:t]) == {:ok, rows}

      # Whether a source has no names to read by: a tensor and tuple rows, never columns.
      assert Table.unnamed?(Nx.tensor([[1, 10]]))
      assert Table.unnamed?([{1, 10}])
      refute Table.unnamed?(t: [1, 2])
      refute Table.unnamed?(rows)
      refute Table.unnamed?(%{t: [1]})
    end

    @tag verifies: "table-sources"
    test "a struct with no Table.Reader impl is a fault, never the protocol's error" do
      assert Table.rows(~D[2024-01-01]) == {:error, [{[], {:type, :source}}]}
    end

    @tag verifies: "table-sources"
    test "any other rank is a fault" do
      assert Table.rows(Nx.tensor([[[1]]])) == {:error, [{[], {:rank, 3}}]}

      assert_raise Macaw.Data.Error,
                   ~r/^not a source of rows: source: is a tensor of rank 3/,
                   fn ->
                     Table.rows!(Nx.tensor([[[1]]]))
                   end
    end
  end

  describe "get/2 and accessor/1" do
    @tag verifies: "table-row-helpers"
    test "an atom name reads an atom key, then the string spelling" do
      assert Table.get(%{v: 1}, :v) == 1
      assert Table.get(%{"v" => 2}, :v) == 2
      assert Table.get(%{:v => 1, "v" => 2}, :v) == 1
      assert Table.get(%{w: 1}, :v) == nil
    end

    @tag verifies: "table-row-helpers"
    test "a string name reads a string key, then the atom spelling" do
      assert Table.get(%{"v" => 2}, "v") == 2
      assert Table.get(%{v: 1}, "v") == 1
      assert Table.get(%{:v => 1, "v" => 2}, "v") == 2
      assert Table.get(%{w: 1}, "v") == nil
    end

    @tag verifies: "table-row-helpers"
    test "a nil value is a value, not a miss" do
      assert Table.get(%{:v => nil, "v" => 2}, :v) == nil
    end

    @tag verifies: "table-row-helpers"
    test "accessor/1 wraps a name and passes a function through" do
      fun = fn d -> d.v * 2 end
      assert Table.accessor(fun) == fun
      assert Table.accessor(:v).(%{"v" => 3}) == 3
      assert Table.accessor("v").(%{v: 4}) == 4
    end

    @tag verifies: "table-row-helpers"
    test "a tuple row has no names" do
      assert_raise BadMapError, fn -> Table.get({1, 2}, :v) end
    end

    # A row of atom and string keys, both spellings of a name now and then, and any name.
    defp spelled(atoms), do: one_of([member_of(atoms), map(member_of(atoms), &Atom.to_string/1)])

    @tag verifies: "table-row-helpers"
    property "get/2 answers as key/2's key fetched, for any row and name (#294)" do
      # A row's keys may be any atom, `nil` and `true` among them (macaw_data#307), and the
      # names any word, either spelling, and `nil`.
      words = [:cpu, :mem, :host]
      keys = spelled(words ++ [nil, true])

      check all(
              row <- Gen.map_of(keys, one_of([integer(), constant(nil)]), max_length: 6),
              names <-
                list_of(
                  one_of([spelled(words ++ [nil, true]), constant("nope"), constant(:nope)]),
                  max_length: 4
                )
            ) do
        for name <- names do
          expected =
            case Table.key(row, name) do
              nil -> nil
              key -> Map.fetch!(row, key)
            end

          assert Table.get(row, name) == expected
        end
      end
    end

    # The key that spells `name` in `row`, read from the row alone: `nil` is no name, and a
    # row's `nil` key no name's (macaw_data#307).
    defp spelling(_row, nil), do: nil
    defp spelling(row, name) when is_map_key(row, name), do: name

    defp spelling(row, name) when is_atom(name),
      do: if(is_map_key(row, Atom.to_string(name)), do: Atom.to_string(name))

    defp spelling(row, name),
      do: Enum.find(Map.keys(row), &(is_atom(&1) and &1 != nil and Atom.to_string(&1) == name))

    # Each name's key, read in a fresh process, so no key is remembered.
    defp fresh_keys(row, names),
      do: Task.await(Task.async(fn -> Enum.map(names, &Table.key(row, &1)) end))

    @tag verifies: "table-row-helpers"
    property "key/2 answers the key that spells the name, fresh or after other reads (#307)" do
      words = [:cpu, :mem, :host]
      atoms = words ++ [nil, true]
      keys = spelled(atoms)
      names = one_of([spelled(atoms), constant("nope"), constant(:nope)])
      a_row = Gen.map_of(keys, integer(), max_length: 6)

      check all(
              row <- a_row,
              names <- list_of(names, max_length: 6),
              before <- list_of(a_row, max_length: 4)
            ) do
        expected = Enum.map(names, &spelling(row, &1))
        assert fresh_keys(row, names) == expected

        # The memo warmed by other rows first: every name read over each of them.
        for other <- before, name <- names, do: Table.key(other, name)
        assert Enum.map(names, &Table.key(row, &1)) == expected
      end
    end

    @tag verifies: "table-row-helpers"
    test "nil is no name: a row's nil key is held, and no name reads it (#307)" do
      row = %{nil => 44, :cpu => -39}

      assert fresh_keys(row, ["cpu", nil, "nil", :cpu]) == [:cpu, nil, nil, :cpu]
      assert Table.get(row, "cpu") == -39
      assert Table.get(row, nil) == nil
      assert Table.get(row, "nil") == nil
      assert Table.key(%{"nil" => 1}, nil) == nil
      assert Table.get(%{"nil" => 1}, nil) == nil
      assert Table.key(%{"nil" => 1}, "nil") == "nil"
    end

    defp sum([], _name, acc), do: acc
    defp sum([row | rows], name, acc), do: sum(rows, name, acc + Table.get(row, name))

    # The read a frame loop makes (#294): a present key one match, the other spelling one
    # miss more. Measured at 3 a read (6 before), 7 (9) and 9 (11), the loop's own counted.
    @tag verifies: "table-row-helpers"
    test "a present key costs one match; the other spelling only a miss more, under pinned bounds" do
      atoms = for i <- 1..10_000, do: %{cpu: i, mem: i, host: "h"}
      strings = for i <- 1..10_000, do: %{"cpu" => i, "mem" => i, "host" => "h"}

      for {rows, name, bound} <- [
            {atoms, :cpu, 35_000},
            {strings, "cpu", 35_000},
            {atoms, "cpu", 80_000},
            {strings, :cpu, 100_000}
          ] do
        {work, total} = Work.reductions(fn -> sum(rows, name, 0) end)
        assert total == div(10_000 * 10_001, 2)
        assert work <= bound, "#{inspect(name)} over #{map_size(hd(rows))}-key rows: #{work}"
      end
    end
  end

  describe "column_types/1" do
    @tag verifies: "table-inference"
    test "types a column by its whole, leaves a mixed or empty one out" do
      rows = [
        %{
          t: ~U[2024-01-01 00:00:00Z],
          d: "2024-01-01",
          n: 1,
          f: 1.5,
          s: "a",
          k: :x,
          b: true,
          m: 1,
          e: nil
        },
        %{
          t: ~U[2024-01-02 00:00:00Z],
          d: "2024-01-02",
          n: 2,
          f: nil,
          s: "b",
          k: :y,
          b: false,
          m: "x",
          e: nil
        }
      ]

      assert Table.column_types(rows) ==
               {:ok,
                %{
                  t: :time,
                  d: :time,
                  n: :number,
                  f: :number,
                  s: :text,
                  k: :category,
                  b: :category
                }}
    end

    @tag verifies: "table-inference"
    test "a column that stops being temporal is text, a column map and a tuple table" do
      assert Table.column_types([%{d: "2024-01-01"}, %{d: "later"}]) == {:ok, %{d: :text}}
      assert Table.column_types(%{t: [1, 2], s: ["a", "b"]}) == {:ok, %{t: :number, s: :text}}
      assert Table.column_types([{1, 2}, {3, 4}]) == {:ok, %{}}
      assert Table.column_types([]) == {:ok, %{}}
    end

    @tag verifies: "table-inference"
    test "a column of color terms is :color; a column of CSS text is :text" do
      red = Macaw.Layers.Color.parse!("#c62828")

      rows = [
        %{c: {:color, "good"}, l: red, x: "#c62828", n: "red", m: red},
        %{c: {:alpha, {:color, :bad}, 0.5}, l: nil, x: "#2e7d32", n: "green", m: "#fff"},
        %{c: nil, l: red, x: nil, n: "blue", m: nil}
      ]

      assert Table.column_types(rows) == {:ok, %{c: :color, l: :color, x: :text, n: :text}}

      # Packing infers it too, where no type is given.
      assert {:ok, table} = Table.from(rows)
      assert Table.column_type(table, :c) == :color
      assert Table.column_type(table, :x) == :text
      assert Table.column_type(table, :m) == :term
    end

    @tag verifies: "table-inference"
    test "a column of number pairs is :point, any range; a list pair or a mixed column is left out" do
      rows = [
        %{p: {12.5, 41.9}, xy: {1, 2.5}, l: [1, 2], m: {1, 2}, o: {-0.1, 51.5}},
        %{p: nil, xy: {-0.0, 1.0e300}, l: [3, 4], m: {1, :b}, o: nil},
        %{p: {-0.1, 51.5}, xy: {3, 4}, l: nil, m: nil, o: {1, 2, 3}}
      ]

      assert Table.column_types(rows) == {:ok, %{p: :point, xy: :point}}

      # Packing infers it too, and the rows come back as they were given (macaw_data#298).
      assert {:ok, table} = Table.from(rows)
      assert Table.column_type(table, :p) == :point
      assert Table.column_type(table, :xy) == :point
      assert Table.column_type(table, :m) == :term
      assert Table.rows!(table) == rows
    end
  end

  describe "column_types/1 and time_columns/1 of a source rows/1 refuses (#161)" do
    # Each opaque to the type checker, which would prove the refused calls' twins raise.
    defp opaque(term), do: :erlang.binary_to_term(:erlang.term_to_binary(term))

    @tag verifies: "table-inference-source"
    test "a source source/1 refuses is its faults, and the twins raise exactly those" do
      for source <- [
            %{a: [1, 2], b: [1]},
            %{a: [1, 2], b: :x},
            Nx.iota({2, 2, 2}),
            [%{t: 1}, 2],
            URI.parse("http://x"),
            :not_a_source
          ] do
        source = opaque(source)
        {:error, faults} = Table.source(source)

        assert Table.column_types(source) == {:error, faults}
        assert Table.time_columns(source) == {:error, faults}

        for bang <- [&Table.column_types!/1, &Table.time_columns!/1] do
          error = assert_raise Macaw.Data.Error, fn -> bang.(source) end
          assert error.reason == faults
          assert error.message =~ ~r/^not a source of rows: /
        end
      end
    end

    @tag verifies: "table-inference-source"
    test "a valid source is {:ok, value}, a table its declared types, and the twins the value" do
      rows = [%{t: ~D[2024-01-01], v: 1}, %{t: ~D[2024-01-02], v: 2.5}]
      {:ok, table} = Table.from(rows)

      assert Table.column_types(rows) == {:ok, %{t: :time, v: :number}}
      assert Table.time_columns(rows) == {:ok, [:t]}
      assert Table.column_types(table) == {:ok, %{t: :time, v: :number}}
      assert Table.time_columns(table) == {:ok, [:t]}
      assert Table.column_types!(rows) == %{t: :time, v: :number}
      assert Table.time_columns!(table) == [:t]
      assert Table.column_types(Nx.tensor([1, 2])) == {:ok, %{}}
    end
  end

  describe "time_columns/1 and temporal?/1" do
    @tag verifies: "table-inference"
    test "each temporal type is detected, over the whole column" do
      source = %{
        dt: [~U[2024-01-01 00:00:00Z], ~U[2024-01-02 00:00:00Z]],
        d: [~D[2024-01-01], ~D[2024-01-02]],
        ndt: [~N[2024-01-01 00:00:00], ~N[2024-01-02 00:00:00]],
        iso: ["2024-01-01T00:00:00Z", "2024-01-02"],
        v: [1, 2],
        mixed: [~D[2024-01-01], 2],
        strings: ["2024-01-01", "tomorrow"]
      }

      assert Table.time_columns(source) == {:ok, [:d, :dt, :iso, :ndt]}
    end

    @tag verifies: "table-inference"
    test "nil is a gap, not a value; an all-nil column is not temporal" do
      assert Table.time_columns(%{t: [nil, ~D[2024-01-01]], u: [nil, nil]}) == {:ok, [:t]}
    end

    @tag verifies: "table-inference"
    test "a first-row check would pass what the whole column fails" do
      assert Table.time_columns([%{t: ~D[2024-01-01]}, %{t: "later"}]) == {:ok, []}
    end

    @tag verifies: "table-inference"
    test "names are the union of every row's keys, sorted; a row missing a key is a gap" do
      rows = [%{b: ~D[2024-01-01]}, %{a: ~D[2024-01-02], b: ~D[2024-01-02]}]
      assert Table.time_columns(rows) == {:ok, [:a, :b]}
    end

    @tag verifies: "table-inference"
    test "tuple rows have no columns" do
      assert Table.time_columns([{~D[2024-01-01], 1}]) == {:ok, []}
    end

    @tag verifies: "table-inference"
    test "temporal?/1 accepts the three structs and ISO 8601 strings only" do
      assert Table.temporal?(~U[2024-01-01 00:00:00Z])
      assert Table.temporal?(~D[2024-01-01])
      assert Table.temporal?(~N[2024-01-01 00:00:00])
      assert Table.temporal?("2024-01-01T00:00:00+01:00")
      assert Table.temporal?("2024-01-01T00:00:00")
      assert Table.temporal?("2024-01-01")
      refute Table.temporal?("2024")
      refute Table.temporal?("01/02/2024")
      refute Table.temporal?(1_704_067_200)
      refute Table.temporal?(nil)
    end
  end

  describe "a table is columnar" do
    @tag verifies: "data-errors-readers"
    test "new/2 answers row maps, or any element that is no column, at its index" do
      assert Table.new([%{t: 1, v: 2}, %{t: 2, v: 3}]) ==
               {:error, [{[0], {:type, :column_spec}}, {[1], {:type, :column_spec}}]}

      assert Table.new([{"v", :number, [1]}, %{v: 1}, :x, {"w", :number}]) ==
               {:error,
                [
                  {[1], {:type, :column_spec}},
                  {[2], {:type, :column_spec}},
                  {[3], {:type, :column_spec}}
                ]}

      # A name given twice is still found past an element that is no column.
      assert Table.new([:x, {"v", :number, [1]}, {"v", :number, [2]}]) ==
               {:error, [{[0], {:type, :column_spec}}, {["v"], :duplicate}]}

      assert_raise Macaw.Data.Error,
                   ~r/^not a table: \[0\]: must be a column: \{name, type, values\}/,
                   fn ->
                     Table.new!([%{t: 1}])
                   end
    end

    @tag verifies: "table-new"
    test "new/1 builds named typed columns, and refuses every fault at once" do
      table =
        Table.new!([
          {"t", :time, [~U[2024-01-01 00:00:00Z], nil]},
          {"v", :number, [1, 2]},
          {"k", :category, [:a, :b]},
          {"p", :point, [{-73.98, 40.75}, nil]}
        ])

      assert Table.names(table) == ["t", "v", "k", "p"]
      assert Table.size(table) == 2
      assert Table.column_type(table, "v") == :number
      assert Table.column_type(table, "nope") == nil
      # A category reads back as the string that spells it (macaw_data#16).
      assert Table.column(table, "k") == ["a", "b"]
      assert Table.column(table, "nope") == nil
      assert Table.types() == [:number, :time, :category, :text, :color, :point, :term]

      assert Table.new([
               {"v", :number, [1, "x"]},
               {"t", :time, ["2024-01-01"]},
               {"w", :number, [1, 2, 3]},
               {"v", :text, ["a", "b"]},
               {"z", :money, [1, 2]},
               {"p", :point, [{1, 2}, {:a, 2}]},
               {"c", :color, ["#fff", {:color, "good"}]}
             ]) ==
               {:error,
                [
                  {["c", 0], {:type, :color}},
                  {["p", 1], {:type, :point}},
                  {["t"], {:length, 2}},
                  {["v"], :duplicate},
                  {["v", 1], {:type, :number}},
                  {["w"], {:length, 2}},
                  {["z"], {:enum, Table.types()}}
                ]}

      assert_raise Macaw.Data.Error, ~r/not a table/, fn ->
        Table.new!([{"v", :number, ["x"]}])
      end

      assert {:ok, %Table{size: 0, names: []}} = Table.new([])
    end

    # A time column converts by the date's fields, not DateTime's own functions
    # (macaw#185): over the whole range DateTime takes, before year 0 and after, it
    # reads back what DateTime would.
    @tag verifies: "table-packed"
    property "a time column reads back each time as DateTime converts it, from year -9999 to 9999" do
      min = DateTime.to_unix(~U[-9999-01-01 00:00:00.000000Z], :microsecond)
      max = DateTime.to_unix(~U[9999-12-31 23:59:59.999999Z], :microsecond)
      edges = [min, max, 0, -1, -62_167_219_200_000_000, -62_167_219_200_000_001]

      check all(
              us <- list_of(one_of([integer(min..max), member_of(edges)]), max_length: 40),
              gap <- boolean()
            ) do
        times = Enum.map(us, &DateTime.from_unix!(&1, :microsecond))
        values = if gap, do: [nil | times], else: times
        {:ok, table} = Table.new([{:t, :time, values}])
        assert Table.column(table, :t) == values
      end
    end

    @tag verifies: "table-packed"
    test "numbers and times are packed binaries with a validity bitmap; a gap stays a gap" do
      table =
        Table.new!([
          {:i, :number, [1, nil, -3]},
          {:f, :number, [1.5, nil, 2]},
          {:t, :time, [~U[2024-01-01 00:00:00.000001Z], nil, ~U[1969-12-31 23:59:59Z]]}
        ])

      # The bitmap is least-significant-bit first: values 0 and 2 present, 0b101.
      assert {:int64, bin, valid} = storage(table, :i)
      assert byte_size(bin) == 24 and valid == <<0b101>>
      assert {:integral, _, <<0b101>>, <<0b100>>} = storage(table, :f)
      assert {:utc, _, <<0b101>>, _precision} = storage(table, :t)

      # Each value reads back as given, integer or float; never 0 for a gap.
      assert Table.column(table, :i) === [1, nil, -3]
      assert Table.column(table, :f) === [1.5, nil, 2]

      assert Table.column(table, :t) == [
               ~U[2024-01-01 00:00:00.000001Z],
               nil,
               ~U[1969-12-31 23:59:59Z]
             ]
    end

    @tag verifies: "table-off-heap"
    test "a table's cost to its process is words a chunk, never words a row" do
      # Whole chunks, so each table's cost is its chunks' and nothing else's.
      rows = Table.chunk_rows()

      build = fn chunks ->
        Table.new!([{"v", :number, Enum.map(1..(chunks * rows), &(&1 * 1.0))}])
      end

      words = &:erts_debug.size/1
      small = build.(12)
      large = build.(123)

      # One chunk more costs the same words, whatever the table's length.
      per_chunk = words.(build.(2)) - words.(build.(1))
      assert Table.size(large) >= 1_000_000
      assert words.(large) - words.(small) == (123 - 12) * per_chunk
      assert per_chunk < rows / 50

      for {chunk, 0, ^rows} <- Table.chunks(large) do
        assert {:float64, bin, _} = chunk.columns["v"]
        assert byte_size(bin) == 8 * rows
        # Over 64 bytes, a binary is reference-counted, off the process heap.
        assert :binary.referenced_byte_size(bin) == 8 * rows
      end
    end

    @tag verifies: "table-edge"
    test "from/2 reads every source shape, inferring types or taking them" do
      rows = [
        %{t: ~U[2024-01-01 00:00:00Z], v: 1, k: :a, s: "x"},
        %{t: "2024-01-02", v: nil, k: :b, s: "y"},
        %{t: ~N[2024-01-03 12:00:00], v: 3, k: nil, s: "z"}
      ]

      {:ok, table} = Table.from(rows)
      assert Table.names(table) == [:k, :s, :t, :v]

      assert Map.new(Table.names(table), &{&1, Table.column_type(table, &1)}) ==
               %{t: :time, v: :number, k: :category, s: :text}

      # Each time at its own precision, as packing keeps it (macaw_data#16).
      assert Table.column(table, :t) == [
               ~U[2024-01-01 00:00:00Z],
               ~U[2024-01-02 00:00:00Z],
               ~U[2024-01-03 12:00:00Z]
             ]

      # A category reads back as the string that spells it (macaw_data#16).
      assert Table.column(table, :k) == ["a", "b", nil]

      {:ok, typed} = Table.from(rows, types: %{s: :term, k: :term})
      assert Table.column_type(typed, :s) == :term
      assert Table.column_type(typed, :k) == :term
      assert Table.column(typed, :k) == [:a, :b, nil]

      # A string is never a color.
      assert {:error, [{[:s, 0], {:type, :color}} | _]} = Table.from(rows, types: %{s: :color})

      # A mixed column is a term column; a table passes through.
      {:ok, mixed} = Table.from([%{m: 1}, %{m: "x"}])
      assert Table.column_type(mixed, :m) == :term
      assert Table.from(table) == {:ok, table}

      # Columns, a Table.Reader source, and a refusal by type.
      assert {:ok, %Table{size: 2}} = Table.from(%{a: [1, 2], b: ["x", "y"]})

      reader = %Macaw.Data.Test.Reader{columns: ["a"], rows: [[1], [2]]}
      assert {:ok, read} = Table.from(reader)
      assert Table.column(read, "a") == [1, 2]

      assert Table.from([%{t: "not a time"}], types: %{t: :time}) ==
               {:error, [{[:t, 0], {:type, :time}}]}
    end

    @tag verifies: "table-edge-source"
    test "a source of no shape from/2 reads is every fault, answered and never raised" do
      for ok <- [
            [],
            [%{a: 1}],
            [{1, 2}],
            [a: [1, 2], b: [3, 4]],
            %{},
            %{a: [1], b: [2]},
            Table.new!([])
          ] do
        assert Table.source(ok) == :ok
      end

      assert Table.source([%{a: 1}, {1, 2}]) == {:error, [{[], {:type, :rows}}]}
      assert Table.source([1, 2]) == {:error, [{[], {:type, :rows}}]}
      assert Table.source(%{"a" => [1, 2], "b" => :x}) == {:error, [{["b"], {:type, :column}}]}
      assert Table.source(%{"a" => [1, 2], "b" => [3]}) == {:error, [{["b"], {:length, 2}}]}
      assert Table.source(Nx.iota({2, 2, 2})) == {:error, [{[], {:rank, 3}}]}
      assert Table.source(:rows) == {:error, [{[], {:type, :source}}]}
      assert Table.source(%URI{}) == {:error, [{[], {:type, :source}}]}

      assert Table.from(%{"a" => [1, 2], "b" => [3]}) == {:error, [{["b"], {:length, 2}}]}
      assert Table.from(Nx.iota({2, 2, 2})) == {:error, [{[], {:rank, 3}}]}
      assert Table.from([%{a: 1}, 2]) == {:error, [{[], {:type, :rows}}]}
      assert Table.from(42) == {:error, [{[], {:type, :source}}]}
    end

    @tag verifies: "table-edge"
    test "a Table.Reader source yields its rows, keyed as the reader names its columns" do
      reader = %Macaw.Data.Test.Reader{columns: ["t", "v"], rows: [[1, 10.0], [2, 20.0]]}
      assert Table.rows!(reader) == [%{"t" => 1, "v" => 10.0}, %{"t" => 2, "v" => 20.0}]
    end

    @tag verifies: "table-round-trip"
    property "rows to a table and back are the rows, and every column has the table's length" do
      check all(
              rows <-
                list_of(
                  fixed_map(%{
                    n: one_of([integer(), constant(nil)]),
                    f: one_of([float(), constant(nil)]),
                    s: one_of([string(:alphanumeric), constant(nil)]),
                    t:
                      one_of([
                        map(
                          integer(-1_000_000_000_000..4_000_000_000_000),
                          &DateTime.from_unix!(&1, :microsecond)
                        ),
                        constant(nil)
                      ])
                  }),
                  max_length: 30
                )
            ) do
        {:ok, table} = Table.from(rows, types: %{n: :number, f: :number, s: :text, t: :time})
        assert Table.rows!(table) == rows

        for name <- Table.names(table),
            do: assert(length(Table.column(table, name)) == Table.size(table))
      end
    end

    @tag verifies: "table-slice"
    property "slice/3 is the rows from start, count of them, as a table, however it is chunked" do
      check all(
              values <- list_of(one_of([integer(), constant(nil)]), max_length: 40),
              cuts <- list_of(integer(0..40), max_length: 6),
              start <- integer(0..45),
              count <- integer(0..45)
            ) do
        # The same values, appended at generated cuts.
        table =
          [0 | cuts]
          |> Enum.filter(&(&1 <= length(values)))
          |> Enum.concat([length(values)])
          |> Enum.sort()
          |> Enum.chunk_every(2, 1, :discard)
          |> Enum.map(fn [from, to] ->
            piece = Enum.slice(values, from, to - from)
            Table.new!([{"v", :number, piece}, {"s", :term, piece}])
          end)
          |> Enum.reduce(fn piece, acc -> elem(Table.append(acc, piece), 1) end)

        sliced = Table.slice(table, start, count)
        assert Table.rows!(sliced) == Enum.slice(Table.rows!(table), start, count)
        assert Table.size(sliced) == length(Enum.slice(values, start, count))
      end
    end

    @tag verifies: "table-slice"
    test "row/2 is one row, nil past the end, and a slice shares its parent's chunks" do
      table = Table.new!([{"v", :number, Enum.map(1..100, &(&1 * 1.0))}])
      assert Table.row(table, 0) == %{"v" => 1.0}
      assert Table.row(table, 100) == nil

      [{chunk, 0, 100}] = Table.chunks(table)
      assert [{^chunk, 10, 20}] = Table.chunks(Table.slice(table, 10, 20))

      {:float64, bin, _} = storage(Table.slice(table, 10, 20), "v")
      assert byte_size(bin) == 160
      assert :binary.referenced_byte_size(bin) == 800
    end
  end
end
