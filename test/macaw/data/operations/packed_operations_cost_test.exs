defmodule Macaw.Data.Operations.PackedOperationsCostTest do
  @moduledoc """
  An operation reads its inputs where they lie, never decoding a column to compute
  (spec/04 §1.4, macaw_data#317, #319): its Elixir path folds each chunk's packed run
  (`Macaw.Data.Operations.Transforms.fold_view/4`, `Aggregates.Packed.over/6`), so the
  words it allocates beyond its output are a few a chunk, or, where its own arithmetic
  makes a term a row (a float's), those terms and no list. Counted in words of heap and in
  reductions (`Macaw.Data.Test.Work`) on the Elixir path (`native: :elixir`), over 100,000
  rows in 13 chunks. Every pin states its measured value and its date.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Macaw.Data.{Operations, Table}
  alias Macaw.Data.Operations.{Aggregates, Step}
  alias Macaw.Data.Operations.Aggregates.Packed
  alias Macaw.Data.Table.Chunk
  alias Macaw.Data.Test.{Storage, Work}

  @registry Operations.registry()
  @n 100_000
  @chunks 13

  defp checked(node) do
    {:ok, [checked]} = Operations.validate(@registry, [node], %{})
    checked
  end

  defp module(node), do: Map.fetch!(@registry.transforms, node.op)

  # The words and the reductions of one run of the step on the Elixir path, and its table.
  defp cost(node, table) do
    {module, checked} = {module(node), checked(node)}
    run = fn -> Step.run!(module, checked, table, %{}) end
    {words, out} = Work.words(run, native: :elixir)
    {reductions, ^out} = Work.reductions(run, native: :elixir)
    {words, reductions, out}
  end

  defp ints, do: Table.new!([{"v", :number, Enum.to_list(1..@n)}, {"k", :category, keys()}])

  defp gaps,
    do:
      Table.new!([
        {"v", :number, Enum.map(1..@n, &if(rem(&1, 7) == 0, do: nil, else: &1))},
        {"k", :category, keys()}
      ])

  defp floats,
    do: Table.new!([{"v", :number, Enum.map(1..@n, &(&1 * 0.5))}, {"k", :category, keys()}])

  defp keys, do: Enum.map(1..@n, &"k#{rem(&1, 5)}")

  defp aggregate(name), do: %{op: "aggregate", field: "v", fn: name}

  # -- the statistics that read a count, a sum, an extent or the ends ---------------------

  # Words for each over 100,000 int64 rows, its one-row output included, measured
  # 2026-11-17: count 10,969, sum 11,377, mean 11,647, min 11,879, max 11,927, extent
  # 12,115, first 10,910, last 10,958, delta 10,672, the sum transform 11,196; with every
  # seventh row missing, sum 11,977 and mean 12,247, the rest the same. About 850 a chunk,
  # the step's own: its keys, its parts, its output chunk. Before (each chunk decoded with
  # `Chunk.values/4` and the list folded), 217,142, 518,215, 820,139, 218,894, 218,942,
  # 620,577, 217,094, 217,142, 3,419,180 and 518,034.
  @per_chunk 1_200
  # Reductions, measured 2026-11-17: count 21,656 and first, last and delta about 9,160 (a
  # bitmap's bytes, or one value); sum 121,689 and mean 134,360 over every row present
  # (a slot a reduction), 421,689 and 434,360 with gaps (a validity bit read a slot); min,
  # max and extent about 409,200. Before: 709,099, 708,982, 1,209,132, 1,309,160 and
  # 1,609,069.
  @counted_reductions 30_000
  @ends_reductions 15_000
  @sum_reductions 5 * @n
  @extent_reductions 5 * @n

  @tag verifies: "operations-step-reads-in-place"
  test "count, sum, mean, min, max, extent, first, last and delta allocate words a chunk over int64" do
    for table <- [ints(), gaps()],
        node <-
          [
            %{op: "sum", field: "v"}
            | Enum.map(~w(count sum mean min max extent first last delta), &aggregate/1)
          ] do
      {words, reductions, _out} = cost(node, table)
      assert words <= @per_chunk * @chunks, "#{inspect(node)}: #{words} words"

      bound =
        case node do
          %{fn: "count"} -> @counted_reductions
          %{fn: f} when f in ~w(first last delta) -> @ends_reductions
          %{fn: f} when f in ~w(min max extent) -> @extent_reductions
          _sum_or_mean -> @sum_reductions
        end

      assert reductions <= bound, "#{inspect(node)}: #{reductions} reductions"
    end

    # The same through the decoded column: words a row.
    table = ints()
    through = elem(Work.words(fn -> Enum.count(Table.column(table, "v")) end), 0)
    assert through > 10 * @per_chunk * @chunks
  end

  @tag verifies: "operations-step-reads-in-place"
  test "a statistic's words grow with the chunks, never with the rows" do
    sum = fn n ->
      table = Table.new!([{"v", :number, Enum.to_list(1..n)}])
      elem(cost(aggregate("sum"), table), 0)
    end

    # The same 13 chunks, the last one of one row against a full one, 8,191 rows more:
    # measured 2026-11-17 within 100 words.
    assert abs(sum.(12 * 8_192 + 1) - sum.(13 * 8_192)) <= 256
  end

  # -- a float a row: the arithmetic's own term ------------------------------------------

  # Words over 100,000 rows, measured 2026-11-17, against before: over int64, variance
  # 1,012,304 (4,214,469), deviation 1,013,291 (4,214,869), slope 2,211,902 (5,464,829),
  # Welford's float updates boxed a row; over float64, sum 2,056,331 (2,375,527) and mean
  # 2,356,600 (2,677,707), the exact sum's exponent map a reading, and min 211,884
  # (420,827), a new extreme's float over ascending values. None is a list: each is its
  # states' and readings' terms, which the native kernels don't make (spec/04 §5.1).
  @float_words %{
    {"variance", :ints} => 11 * @n,
    {"deviation", :ints} => 11 * @n,
    {"slope", :ints} => 23 * @n,
    {"sum", :floats} => 21 * @n,
    {"mean", :floats} => 24 * @n,
    {"min", :floats} => 3 * @n
  }

  @tag verifies: "operations-step-reads-in-place"
  test "a statistic whose arithmetic is a float a row allocates its terms and no list" do
    tables = %{ints: ints(), floats: floats()}

    for {{name, table}, bound} <- @float_words do
      {words, _reductions, _out} = cost(aggregate(name), Map.fetch!(tables, table))
      assert words <= bound, "#{name} over #{table}: #{words} words"
    end
  end

  # -- the steps whose part or output is a row's ------------------------------------------

  # Words over 100,000 int64 rows, measured 2026-11-17, against before: `sum` by a
  # dictionary column 1,519,813 (1,933,391), its group's state and map a row; `bin`
  # 6,845,281 (7,562,686), its partial a reading and a row each, which its inverse update
  # reads, and its `values` column every reading; `cumulative` along the rows 2,530,756
  # (4,036,854 while `Step.gather/5` decoded the input to repack it, 9,849,871 before
  # #319), its running column a row, its picks and the column packed from them, measured
  # 2026-11-17 (#326);
  # `density` 320,842,805 (321,278,395), a kernel's float and the exact sum's update for
  # each reading at each of its 100 points.
  @row_words %{
    "sum by k" => 17 * @n,
    "bin" => 72 * @n,
    "cumulative" => 26 * @n,
    "density" => 3_250 * @n
  }

  @tag verifies: "operations-step-reads-in-place"
  test "grouping, binning, a running column and a density allocate their own terms and no list" do
    table = ints()

    nodes = %{
      "sum by k" => %{op: "aggregate", field: "v", fn: "sum", by: "k"},
      "bin" => %{op: "bin", field: "v"},
      "cumulative" => %{op: "cumulative", field: "v"},
      "density" => %{op: "density", field: "v"}
    }

    for {label, bound} <- @row_words do
      {words, _reductions, _out} = cost(Map.fetch!(nodes, label), table)
      assert words <= bound, "#{label}: #{words} words"
    end
  end

  # -- the second-cut statistics (macaw_data#336, #337) ----------------------------------

  # Words over 100,000 rows in 13 chunks, measured 2026-11-17 (#337), with reductions:
  # `bucket` of a UTC column 247,776 (664,740), its starts a packed buffer a chunk and its
  # other columns copied by their slots, no time decoded; `aggregate` `box` by a dictionary
  # column 2,786,843 (1,794,808), each group's readings a cell a reading, grouped by the
  # dictionary's codes, then sorted, its five columns a float a group (5,905,330 and
  # 4,171,456 while a global grouping's part was every row's key and reading as lists);
  # the four aggregates of a candle by the bucket 2,251,358 (4,812,360), each group's
  # state stepped along its run of rows, the bucket read by its slots (17,378,069 while
  # the bucket was decoded a row and every row updated its group's map).
  @second_cut_words %{
    "bucket" => 3 * @n,
    "box by k" => 30 * @n,
    "candle" => 25 * @n
  }

  defp stamped do
    start = DateTime.to_unix(~U[2026-01-01 00:00:00Z], :microsecond)

    Table.new!([
      {"t", :time, for(i <- 1..@n, do: DateTime.from_unix!(start + i * 7_000_000, :microsecond))},
      {"v", :number, Enum.to_list(1..@n)},
      {"k", :category, keys()}
    ])
  end

  @tag verifies: "operations-step-reads-in-place"
  test "bucket writes its starts packed, and box and a candle allocate their own terms" do
    table = stamped()
    assert length(Table.chunks(table)) == @chunks
    bucketed = Operations.apply!(@registry, [%{op: "bucket", field: "t", every: "1h"}], table)

    nodes = %{
      "bucket" => {%{op: "bucket", field: "t", every: "1h"}, table},
      "box by k" => {%{op: "aggregate", field: "v", fn: "box", by: "k"}, table},
      "candle" =>
        {%{op: "aggregate", field: "v", fn: ~w(first max min last), by: "bucket"}, bucketed}
    }

    for {label, bound} <- @second_cut_words do
      {node, input} = Map.fetch!(nodes, label)
      {words, _reductions, out} = cost(node, input)
      assert words <= bound, "#{label}: #{words} words"
      assert %Table{} = out
    end
  end

  # -- a global step's gather -------------------------------------------------------------

  # Words for `Step.gather/5` of half of 100,000 int64 rows, picks given, its output
  # included, measured 2026-11-17 (#326): the first half 4,406, each chunk's first half
  # 4,134, every other row 5,173 and every other row reversed 5,173, about 400 a chunk;
  # before, every value decoded and packed again, 658,204 whatever the picks.
  @gather_per_chunk 600

  @tag verifies: "operations-step-gather-buffers"
  test "gathering half of 100,000 int64 rows allocates words a chunk, not a row" do
    table = Table.new!([{"v", :number, Enum.to_list(1..@n)}])
    sizes = for {_chunk, _first, count} <- Table.chunks(table), do: count
    assert length(sizes) == @chunks

    all =
      for {count, v} <- Enum.with_index(sizes), i <- 0..(count - 1), do: {v, i}

    every = Enum.take_every(all, 2)

    halves =
      for {count, v} <- Enum.with_index(sizes), i <- 0..(div(count, 2) - 1), do: {v, i}

    for {label, picks} <- [
          first: Enum.take(all, div(@n, 2)),
          halves: halves,
          every_other: every,
          reversed: Enum.reverse(every)
        ] do
      gather = fn -> Step.gather(table, picks, [{"v", :number}], %{}, :gather) end
      {words, out} = Work.words(gather, native: :elixir)
      assert words <= @gather_per_chunk * @chunks, "#{label}: #{words} words"
      assert Table.column(out, "v") == Enum.map(picks, fn {v, i} -> v * 8192 + i + 1 end)
    end
  end

  # -- the fold is the step's fold ----------------------------------------------------------

  @streaming Enum.filter(Aggregates.all(), &function_exported?(&1, :step, 3))

  defp reading,
    do:
      StreamData.one_of([
        StreamData.integer(-1_000..1_000),
        StreamData.float(min: -1.0e3, max: 1.0e3)
      ])

  defp column_values do
    StreamData.list_of(
      StreamData.one_of([
        StreamData.list_of(StreamData.integer(-1_000..1_000), max_length: 12),
        StreamData.list_of(StreamData.float(min: -1.0e3, max: 1.0e3), max_length: 12),
        StreamData.list_of(StreamData.one_of([reading(), StreamData.constant(nil)]),
          max_length: 12
        )
      ]),
      max_length: 5
    )
  end

  @tag verifies: "operations-step-reads-in-place"
  property "a statistic over a packed run is its step folded over the run's readings" do
    check all(
            chunks <- column_values(),
            size <- StreamData.integer(1..9),
            offset <- StreamData.integer(0..3),
            max_runs: 200
          ) do
      values = List.flatten(chunks)
      table = Table.new!([{"v", :number, values}]) |> Storage.chunked(size)
      table = Table.slice(table, min(offset, length(values)), length(values))

      for module <- @streaming,
          Code.ensure_loaded!(module),
          {chunk, first, count} <- Table.chunks(table) do
        options = if module == Aggregates.Quantile, do: %{"p" => 0.5}, else: %{}
        init = module.init(options)
        readings = chunk |> Chunk.values("v", first, count) |> Enum.reject(&is_nil/1)
        expected = Enum.reduce(readings, init, &module.step(&2, &1, options))

        assert Packed.over(module, Chunk.packed(chunk, "v"), first, count, init, options) ===
                 expected,
               "#{inspect(module)} over #{inspect(readings)}"
      end
    end
  end
end
