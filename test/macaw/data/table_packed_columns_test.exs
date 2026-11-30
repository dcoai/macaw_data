defmodule Macaw.Data.TablePackedColumnsTest do
  @moduledoc """
  The packed-column readers (spec/01 §1.1.6, macaw_data#317, #318): `Table.packed/2` is
  each chunk's own encoding, `window/4` a run of it whose every buffer shares its chunk's
  bytes, and `fold_column/4`, `extent/2` and `count_valid/2` read the buffers to the
  answers `column/2`'s values give, over generated tables of every form, with gaps,
  several chunks, views cut inside them, a chunk with a delta and a cold one.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Bitwise

  alias Macaw.Data.Error
  alias Macaw.Data.Source.Order
  alias Macaw.Data.Table
  alias Macaw.Data.Table.{Chunk, Column, Delta}
  alias Macaw.Data.Test.Gen

  # A zone the column keeps whole, consistent with its offset, with no time-zone database.
  defp zoned(%DateTime{} = utc) do
    %{
      DateTime.add(utc, 3600, :second)
      | time_zone: "Etc/GMT-1",
        zone_abbr: "+01",
        utc_offset: 3600,
        std_offset: 0
    }
  end

  defp utc(s), do: DateTime.from_unix!(s)
  defp precise(s, us, p), do: DateTime.from_unix!(s * 1_000_000 + us, :microsecond) |> at(p)
  defp at(%DateTime{microsecond: {us, _}} = t, p), do: %{t | microsecond: {us, p}}

  # Each packed form a kind of value draws, by the type that holds it.
  @kinds %{
    number: [:int64, :float64, :integral, :union, :wide],
    time: [:utc, :precise, :zoned, :naive, :date, :mixed],
    text: [:text, :binary, :any],
    category: [:category, :booleans, :bool],
    point: [:point],
    term: [:term, :terms]
  }

  @terms [{:color, :red}, {:color, :blue}, {:ramp, :viridis, 0.5}, {:series, 3}]

  defp one(kind) do
    case kind do
      :int64 ->
        integer(-1_000..1_000)

      :float64 ->
        Gen.float(min: -1.0e6, max: 1.0e6)

      :integral ->
        one_of([integer(-1_000..1_000), Gen.float(min: -1.0e3, max: 1.0e3)])

      :union ->
        one_of([integer(-1_000..1_000), constant(1 <<< 60), constant(0.5)])

      :wide ->
        one_of([integer(-1_000..1_000), constant(1 <<< 70)])

      :utc ->
        map(integer(0..2_000_000_000), &utc/1)

      :precise ->
        map(tuple({integer(0..1_000), integer(0..6)}), fn {s, p} -> precise(s, 7, p) end)

      :zoned ->
        map(integer(0..2_000_000_000), &zoned(utc(&1)))

      :naive ->
        map(integer(0..2_000_000_000), &DateTime.to_naive(utc(&1)))

      :date ->
        map(integer(-1_000..30_000), &Date.add(~D[1970-01-01], &1))

      :mixed ->
        one_of([map(integer(0..1_000), &utc/1), constant(~D[1970-01-02])])

      :text ->
        string(:alphanumeric, max_length: 6)

      :binary ->
        one_of([string(:alphanumeric, max_length: 4), constant(<<255, 0>>)])

      :any ->
        one_of([string(:alphanumeric, max_length: 4), integer()])

      :category ->
        member_of(["a", "b", :c, "d"])

      :booleans ->
        one_of([member_of(~w(a b)), boolean()])

      :bool ->
        boolean()

      :point ->
        tuple({integer(-50..50), one_of([integer(-9..9), Gen.float(min: -1.0, max: 1.0)])})

      :terms ->
        member_of(@terms)

      :term ->
        one_of([integer(), atom(:alphanumeric), tuple({integer(), constant(:x)})])
    end
  end

  defp piece(kind) do
    value = frequency([{4, one(kind)}, {1, constant(nil)}])
    list_of(value, min_length: 1, max_length: 40)
  end

  # A table of one column of `type`, several chunks of kinds the type holds, read through
  # views cut inside them, now and then a chunk with a delta or a cold base among them.
  defp table do
    bind(member_of(Map.keys(@kinds)), fn type ->
      chunks = list_of(bind(member_of(@kinds[type]), &piece/1), min_length: 1, max_length: 4)

      bind(tuple({chunks, member_of([:plain, :delta, :cold])}), fn {pieces, how} ->
        constant(build(type, pieces, how))
      end)
    end)
  end

  defp build(type, pieces, how) do
    header = [{"c", type}, {"k", :number}]

    chunks =
      pieces
      |> Enum.with_index()
      |> Enum.map(fn {values, j} ->
        rows = values |> Enum.with_index() |> Enum.map(fn {v, i} -> %{"c" => v, "k" => i} end)
        {:ok, chunk} = Chunk.of_rows(header, rows, {:chunk, j})
        held(chunk, j, how)
      end)

    {:ok, table} = Table.from_chunks(header, chunks)
    table
  end

  # The first chunk with a delta (its first row deleted) or a cold base, as asked.
  defp held(chunk, 0, :delta) when chunk.size > 1,
    do: Chunk.with_delta(chunk, %Delta{deleted: MapSet.new([0])})

  defp held(chunk, 0, :cold) do
    columns = chunk.columns

    Chunk.cold(Chunk.header(chunk), Chunk.id(chunk), Chunk.digest(chunk), chunk.size, fn ->
      columns
    end)
  end

  defp held(chunk, _j, _how), do: chunk

  # The values a run of pieces reads, each piece folded where it lies.
  defp read(pieces),
    do:
      Enum.flat_map(pieces, fn {e, o, c} ->
        e |> Column.Read.fold(o, c, [], &[&1 | &2]) |> Enum.reverse()
      end)

  # The extent `column/2`'s values give, each the first of its equals.
  defp reference_extent(values, type) do
    present = Enum.reject(values, &is_nil/1)

    case {present, type} do
      {[], _} ->
        nil

      {_, :point} ->
        {xs, ys} = Enum.unzip(present)
        {{first_min(xs, & &1), first_min(ys, & &1)}, {first_max(xs, & &1), first_max(ys, & &1)}}

      {_, :number} ->
        {first_min(present, & &1), first_max(present, & &1)}

      {_, :time} ->
        {first_min(present, &Order.instant/1), first_max(present, &Order.instant/1)}

      _other ->
        nil
    end
  end

  defp first_min(values, key),
    do: Enum.reduce(values, fn v, held -> if key.(v) < key.(held), do: v, else: held end)

  defp first_max(values, key),
    do: Enum.reduce(values, fn v, held -> if key.(v) > key.(held), do: v, else: held end)

  describe "reading a column where it lies (spec/01 §1.1.6; #318)" do
    @tag verifies: "table-packed-read"
    property "fold_column, packed, window, count_valid and extent read what column/2 reads" do
      check all(
              table <- table(),
              cut <- tuple({integer(0..60), integer(0..60)}),
              range <- tuple({integer(0..90), integer(0..90)}),
              max_runs: 300
            ) do
        {skip, take} = cut
        table = Table.slice(table, skip, take)
        values = Table.column(table, "c")
        type = Table.column_type(table, "c")

        assert Table.fold_column(table, "c", [], &[&1 | &2]) |> Enum.reverse() === values
        assert Table.fold_column(table, "c", 0, fn _v, n -> n + 1 end) == length(values)
        assert read(Table.packed(table, "c")) === values

        {first, count} = range
        {:ok, pieces} = Table.window(table, "c", first, count)
        assert read(pieces) === Enum.slice(values, first, count)
        assert Enum.all?(pieces, fn {_e, offset, n} -> offset in 0..7 and n > 0 end)
        assert Table.window!(table, "c", first, count) == pieces

        assert Table.count_valid(table, "c") == Enum.count(values, &(&1 != nil))
        assert Table.extent(table, "c") === reference_extent(values, type)
      end
    end

    @tag verifies: "table-packed-read"
    test "a name the table does not have is nil to every reader, as to column/2" do
      table = Table.new!([{"v", :number, [1, 2]}])

      assert Table.column(table, "nope") == nil
      assert Table.packed(table, "nope") == nil
      assert Table.window(table, "nope", 0, 1) == {:ok, nil}
      assert Table.fold_column(table, "nope", 0, fn _, _ -> flunk("called") end) == nil
      assert Table.extent(table, "nope") == nil
      assert Table.count_valid(table, "nope") == nil
    end

    @tag verifies: "table-packed-read"
    test "a range that is no pair of non-negative integers is a fault, every one at once" do
      table = Table.new!([{"v", :number, [1, 2]}])

      assert Table.window(table, "v", -1, 1) ==
               {:error, [{[:first], {:type, :non_neg_integer}}]}

      assert Table.window(table, "nope", 0, 1.5) ==
               {:error, [{[:count], {:type, :non_neg_integer}}]}

      assert {:error, [_, _] = faults} = Table.window(table, "v", :a, nil)
      error = assert_raise Error, fn -> Table.window!(table, "v", :a, nil) end
      assert error.reason == faults

      # Past the end, the run is cut there, as slice/3 cuts it.
      assert Table.window(table, "v", 5, 3) == {:ok, []}
      assert {:ok, [{_, 1, 1}]} = Table.window(table, "v", 1, 10)
    end

    @tag verifies: "table-packed-read"
    test "extent is nil for a column with no value present and one of another type" do
      table =
        Table.new!([
          {"v", :number, [nil, nil]},
          {"s", :text, ["b", "a"]},
          {"p", :point, [nil, {1, 2}]}
        ])

      assert Table.extent(table, "v") == nil
      assert Table.extent(table, "s") == nil
      assert Table.extent(table, "p") == {{1, 2}, {1, 2}}
      assert Table.count_valid(table, "v") == 0
    end
  end

  describe "the pieces share their chunks' bytes (spec/01 §1.1.6; #318)" do
    # Each binary of a piece's encoding beside the one it was cut from.
    defp binaries(a, b) when is_binary(a) and is_binary(b), do: [{a, b}]

    defp binaries(a, b) when is_tuple(a) and is_tuple(b),
      do:
        Enum.flat_map(Enum.zip(Tuple.to_list(a), Tuple.to_list(b)), fn {x, y} ->
          binaries(x, y)
        end)

    defp binaries(_a, _b), do: []

    @tag verifies: "table-packed-share"
    test "packed/2 is the chunk's own encoding, and every window buffer a sub-binary of it" do
      n = 20_000

      table =
        Table.new!([
          {"i", :number, Enum.map(1..n, &if(rem(&1, 5) == 0, do: nil, else: &1))},
          {"f", :number, Enum.map(1..n, &(&1 * 0.5))},
          {"g", :number, Enum.map(1..n, &if(rem(&1, 2) == 0, do: &1, else: &1 + 0.5))},
          {"t", :time, Enum.map(1..n, &DateTime.add(~U[2026-01-01 00:00:00Z], &1))},
          {"z", :time, Enum.map(1..n, &zoned(DateTime.add(~U[2026-01-01 00:00:00Z], &1)))},
          {"d", :time, Enum.map(1..n, &Date.add(~D[2026-01-01], rem(&1, 300)))},
          {"s", :text, Enum.map(1..n, &"s#{rem(&1, 97)}")},
          {"c", :category, Enum.map(1..n, &Enum.at(["a", "b", true], rem(&1, 3)))},
          {"o", :category, Enum.map(1..n, &(rem(&1, 3) == 0))},
          {"p", :point, Enum.map(1..n, &{&1, &1 * 0.25})},
          {"k", :term, Enum.map(1..n, &Enum.at(@terms, rem(&1, 4)))}
        ])

      for name <- Table.names(table) do
        packed = Table.packed(table, name)

        assert Enum.map(packed, &elem(&1, 0)) ==
                 Enum.map(Table.chunks(table), fn {chunk, _, _} -> chunk.columns[name] end)

        {:ok, window} = Table.window(table, name, 5_003, 9_000)
        assert [_, _] = window
        assert read(window) === Enum.slice(Table.column(table, name), 5_003, 9_000)

        [{_, 0, 8_192} | _] = packed

        for {{part, offset, _count}, {{whole, _, _}, cut}} <-
              Enum.zip(window, [{Enum.at(packed, 0), 5_003}, {Enum.at(packed, 1), 0}]) do
          assert offset == rem(cut, 8)

          for {sub, parent} <- binaries(part, whole), byte_size(parent) > 64 do
            assert :binary.referenced_byte_size(sub) == :binary.referenced_byte_size(parent),
                   "#{name}: a window buffer is no sub-binary of its chunk's"
          end
        end
      end
    end
  end

  describe "the encoding table (spec/01 §1.1.6; #318)" do
    @tag verifies: "table-packed-encodings"
    test "every encoding lies in its buffers as the table says, byte for byte" do
      piece = fn type, values ->
        [{encoding, 0, n}] = Table.packed(Table.new!([{"c", type, values}]), "c")
        assert n == length(values)
        encoding
      end

      f = fn v -> <<v::float-little-64>> end
      i = fn v -> <<v::signed-little-64>> end
      w = fn v -> <<v::signed-little-32>> end

      assert piece.(:number, [1, nil, -3]) == {:int64, i.(1) <> i.(0) <> i.(-3), <<0b101>>}
      assert piece.(:number, [1.5, nil]) == {:float64, f.(1.5) <> f.(0.0), <<0b01>>}

      assert piece.(:number, [1, 2.5, nil]) ==
               {:integral, f.(1.0) <> f.(2.5) <> f.(0.0), <<0b011>>, <<0b001>>}

      assert piece.(:number, [1 <<< 60, 0.5, nil]) ==
               {:union, <<0, 1, 0>>, w.(0) <> w.(0) <> w.(1), {i.(1 <<< 60) <> i.(0), <<0b01>>},
                f.(0.5)}

      assert piece.(:number, [1 <<< 70, nil]) == {:list, [1 <<< 70, nil]}

      assert piece.(:time, [~U[1970-01-01 00:00:01Z], nil]) ==
               {:utc, i.(1_000_000) <> i.(0), <<0b01>>, 0}

      assert piece.(:time, [~U[1970-01-01 00:00:01.5Z], ~U[1970-01-01 00:00:00Z]]) ==
               {:utc, i.(1_500_000) <> i.(0), <<0b11>>, <<1, 0>>}

      z = zoned(~U[1970-01-01 00:00:00Z])
      zone = {"Etc/GMT-1", "+01", 3600, 0}

      assert piece.(:time, [z, nil]) ==
               {:zoned, i.(0) <> i.(0), <<0b01>>, 0, {zone}, w.(0) <> w.(0)}

      assert piece.(:time, [~N[1970-01-01 00:00:02], nil]) ==
               {:naive, i.(2_000_000) <> i.(0), <<0b01>>, 0}

      assert piece.(:time, [~D[1970-01-03], nil]) == {:date, w.(2) <> w.(0), <<0b01>>}

      assert piece.(:time, [~D[1970-01-03], ~U[1970-01-01 00:00:00Z]]) ==
               {:list, [~D[1970-01-03], ~U[1970-01-01 00:00:00Z]]}

      assert piece.(:text, ["ab", nil, "c"]) ==
               {:text, w.(0) <> w.(2) <> w.(2) <> w.(3), "abc", <<0b101>>}

      assert piece.(:text, [<<255>>, "c"]) ==
               {:binary, w.(0) <> w.(1) <> w.(2), <<255, ?c>>, <<0b11>>}

      assert piece.(:text, ["a", 1]) == {:list, ["a", 1]}

      assert piece.(:category, ["b", :a, nil, "b"]) ==
               {:dictionary, w.(0) <> w.(1) <> w.(0) <> w.(0), <<0b1011>>,
                {w.(0) <> w.(1) <> w.(2), "ba"}, nil}

      assert piece.(:category, ["b", true, false]) ==
               {:dictionary, w.(0) <> w.(0) <> w.(0), <<0b111>>, {w.(0) <> w.(1), "b"},
                {<<0b110>>, <<0b010>>}}

      assert piece.(:category, [true, nil, false]) == {:bool, <<0b001>>, <<0b101>>}

      assert piece.(:point, [{1, 2.5}, nil]) ==
               {:point, {:int64, i.(1) <> i.(0), <<0b01>>},
                {:float64, f.(2.5) <> f.(0.0), <<0b01>>}, <<0b01>>}

      assert piece.(:term, [{:color, :red}, nil, {:color, :red}]) ==
               {:terms, w.(0) <> w.(0) <> w.(0), <<0b101>>, {{:color, :red}}}

      assert piece.(:term, [:a, nil]) == {:terms, w.(0) <> w.(0), <<0b01>>, {:a}}
    end
  end
end
