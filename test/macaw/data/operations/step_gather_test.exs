defmodule Macaw.Data.Operations.StepGatherTest do
  @moduledoc """
  `Step.gather/5` repacks a global step's rows from the input's buffers, never decoding
  them (spec/04 §1.4.1, macaw_data#326), and its table is the one reading every value back
  and packing it again gave: chunk for chunk the same ids, versions, sizes and headers, and
  the same values, each `===` to the one read. Over generated tables of every packed form,
  chunks of one form and of several, views cut inside them, a chunk with a delta or a cold
  base, and picks in runs, scattered, reversed, repeated and none.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Bitwise

  alias Macaw.Data.Operations.Step
  alias Macaw.Data.Table
  alias Macaw.Data.Table.{Chunk, Delta}
  alias Macaw.Data.Test.Gen

  defp zoned(%DateTime{} = utc, hours) do
    %{
      DateTime.add(utc, hours * 3600, :second)
      | time_zone: "Etc/GMT-#{hours}",
        zone_abbr: "+0#{hours}",
        utc_offset: hours * 3600,
        std_offset: 0
    }
  end

  defp utc(s), do: DateTime.from_unix!(s)

  defp precise(s, p),
    do: DateTime.from_unix!(s * 1_000_000 + 7, :microsecond) |> then(&%{&1 | microsecond: {7, p}})

  # Each packed form a kind of value draws, by the type that holds it.
  @kinds %{
    number: [:int64, :float64, :integral, :union, :wide],
    time: [:utc, :precise, :zoned, :naive, :date, :mixed],
    text: [:text, :binary, :any],
    category: [:category, :other_category, :booleans, :bool],
    point: [:point, :float_point],
    color: [:color],
    term: [:term]
  }

  @colors [{:color, :red}, {:color, :blue}, {:ramp, :viridis, 0.5}, {:series, 3}]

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
        map(tuple({integer(0..1_000), integer(0..6)}), fn {s, p} -> precise(s, p) end)

      :zoned ->
        map(tuple({integer(0..2_000_000), integer(1..3)}), fn {s, h} -> zoned(utc(s), h) end)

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

      :other_category ->
        member_of(["d", "e", "a"])

      :booleans ->
        one_of([member_of(~w(a b)), boolean()])

      :bool ->
        boolean()

      :point ->
        tuple({integer(-50..50), integer(-9..9)})

      :float_point ->
        tuple({integer(-50..50), Gen.float(min: -1.0, max: 1.0)})

      :color ->
        member_of(@colors)

      :term ->
        one_of([integer(), atom(:alphanumeric), tuple({integer(), constant(:x)})])
    end
  end

  defp piece(kind) do
    value = frequency([{4, one(kind)}, {1, constant(nil)}])
    list_of(value, min_length: 1, max_length: 30)
  end

  # A table of one column of `type` beside a number column, several chunks: of one kind
  # the type holds, so its forms join, or of several; now and then a chunk with a delta or
  # a cold base among them; read through a view cut inside them.
  defp table do
    bind(member_of(Map.keys(@kinds)), fn type ->
      kinds =
        one_of([
          bind(member_of(@kinds[type]), &constant([&1])),
          constant(@kinds[type])
        ])

      bind(kinds, fn kinds ->
        chunks = list_of(bind(member_of(kinds), &piece/1), min_length: 1, max_length: 4)

        bind(tuple({chunks, member_of([:plain, :delta, :cold]), integer(0..8), integer(0..8)}), fn
          {pieces, how, from, less} -> constant(build(type, pieces, how, from, less))
        end)
      end)
    end)
  end

  defp build(type, pieces, how, from, less) do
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
    n = Table.size(table)
    from = min(from, n)
    Table.slice(table, from, max(n - from - less, 0))
  end

  defp held(chunk, 0, :delta) when chunk.size > 1,
    do: Chunk.with_delta(chunk, %Delta{deleted: MapSet.new([0])})

  defp held(chunk, 0, :cold) do
    columns = chunk.columns

    Chunk.cold(Chunk.header(chunk), Chunk.id(chunk), Chunk.digest(chunk), chunk.size, fn ->
      columns
    end)
  end

  defp held(chunk, _j, _how), do: chunk

  # Picks over views of `sizes` rows: every row in order, a run of it, every other row,
  # reversed, a random draw with repeats, or none.
  defp picks(sizes) do
    all = for {n, v} <- Enum.with_index(sizes), i <- 0..(n - 1)//1, do: {v, i}

    case all do
      [] ->
        constant([])

      _ ->
        one_of([
          constant(all),
          bind(tuple({integer(0..length(all)), integer(0..length(all))}), fn {a, n} ->
            constant(Enum.slice(all, a, n))
          end),
          constant(Enum.take_every(all, 2)),
          constant(Enum.reverse(all)),
          list_of(member_of(all), max_length: 40),
          constant([])
        ])
    end
  end

  # What `Step.gather/5` answered before macaw_data#326: every value read back and packed.
  defp reference(input, picks, columns, added, key) do
    read =
      input
      |> Table.chunks()
      |> Enum.map(fn {chunk, first, count} ->
        List.to_tuple(Chunk.values(chunk, "c", first, count))
      end)
      |> List.to_tuple()

    k =
      input
      |> Table.chunks()
      |> Enum.map(fn {chunk, first, count} ->
        List.to_tuple(Chunk.values(chunk, "k", first, count))
      end)
      |> List.to_tuple()

    values = %{"c" => read, "k" => k}

    columns =
      for {name, type} <- columns do
        case added do
          %{^name => given} -> {name, type, given}
          _ -> {name, type, Enum.map(picks, fn {v, i} -> elem(elem(values[name], v), i) end)}
        end
      end

    Step.output(input, key, columns)
  end

  defp named(table),
    do:
      for(
        {chunk, first, count} <- Table.chunks(table),
        do: {Chunk.id(chunk), Chunk.version(chunk), first, count, Chunk.header(chunk)}
      )

  describe "gathering across chunks from their buffers (spec/04 §1.4.1; #326)" do
    @tag verifies: "operations-step-gather-buffers"
    property "the table is the one reading every value back and packing it gave, chunk for chunk" do
      check all(
              input <- table(),
              picks <- picks(for({_c, _f, n} <- Table.chunks(input), do: n)),
              shape <- member_of([:both, :reordered, :added]),
              max_runs: 400
            ) do
        type = Table.column_type(input, "c")

        {columns, added} =
          case shape do
            :both -> {[{"c", type}, {"k", :number}], %{}}
            :reordered -> {[{"k", :number}, {"c", type}], %{}}
            :added -> {[{"c", type}, {"n", :number}], %{"n" => Enum.map(picks, &elem(&1, 1))}}
          end

        out = Step.gather(input, picks, columns, added, :key)
        expected = reference(input, picks, columns, added, :key)

        assert named(out) == named(expected)
        assert Table.equal?(out, expected)

        for {name, _type} <- columns,
            do: assert(Table.column(out, name) === Table.column(expected, name))
      end
    end

    @tag verifies: "operations-step-gather-buffers"
    test "a dictionary's codes move into one dictionary of every chunk's strings" do
      a = Table.new!([{"c", :category, ["x", "y", nil, "x"]}])
      b = Table.new!([{"c", :category, ["z", "x", true]}])
      {:ok, input} = Table.from_chunks([{"c", :category}], chunks(a) ++ chunks(b))

      out =
        Step.gather(
          input,
          [{1, 0}, {0, 1}, {0, 2}, {1, 2}, {1, 1}, {0, 0}],
          [{"c", :category}],
          %{},
          :k
        )

      assert Table.column(out, "c") == ["z", "y", nil, true, "x", "x"]
      [{storage, 0, 6}] = Table.packed(out, "c")
      assert {:dictionary, _codes, _validity, {_offsets, "xyz"}, {_kinds, _values}} = storage
    end
  end

  defp chunks(table), do: for({chunk, _f, _n} <- Table.chunks(table), do: chunk)
end
