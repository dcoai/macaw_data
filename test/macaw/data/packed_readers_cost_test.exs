defmodule Macaw.Data.PackedReadersCostTest do
  @moduledoc """
  What the readers finishing, a push, a combined source, a static source and a delta read
  their columns with cost on a 100,000-row table (macaw_data#343, spec/01 §1.1.6): each
  reads the packed column where it lies (its dictionary codes, its extent, a bisection of
  its sorted buffer, its validity bits, a chunk's digest), never a decoded list of every
  value, and answers what reading every value answered.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Delivery, Native, Schema, Source, Table}
  alias Macaw.Data.Source.{Combined, Description, Finish, Push, Request, Static}
  alias Macaw.Data.Test.Work

  @n 100_000
  @now ~U[2026-11-18 00:00:00Z]

  # Reductions and words, measured 2026-11-18 on 100,000 rows on the Elixir path, which
  # CI runs (before macaw_data#343 in parentheses). Only finishing reads differently with
  # the kernels; every other count is the same on both paths:
  # - a budget of 2,000 over 50 hosts, finished whole: 9,204,390 and 17,964,193
  #   (10,892,707 and 18,686,967) in a build without the kernels, as CI's; with them
  #   7,711,179 and 14,784,121 (9,399,246 and 15,539,121). The grouping is a small part of
  #   it, the reducers the rest, so only its reductions are gated, on each path;
  # - Table.equal?/2 of two tables a settled chunk's delta apart: 156 and 154 (53,733 and
  #   74,878);
  # - the first drain after a snapshot, its served window read from the column's extent:
  #   233,546 and 3,880 (608,335 and 818,166);
  # - a combined source's fetch over a sorted 100,000-row part: 5,634 and 3,675
  #   (10,321,738 and 4,235,434);
  # - Static.new/2 checking a 100,000-row identity column: 13,351 and 645 (502,437 and
  #   418,985);
  # - a replacement of 1,000 identities over a settled 8,192-row chunk: 786,880 and 954,239
  #   (1,170,867 and 951,473); only its reductions are gated.
  @budgets %{
    finish: {10_000_000, 20_000_000},
    equal: {1_000, 1_000},
    drain: {300_000, 10_000},
    seam: {20_000, 20_000},
    static: {20_000, 5_000},
    predicate: {900_000, 1_100_000}
  }

  # Finishing with the kernels, where they are loaded.
  @kernels_budgets %{finish: 8_500_000}

  # Counted on the Elixir path, which every build has; and, where the kernels are loaded
  # and the reader has a budget with them, on their path too.
  defp measured(what, fun) do
    {work, result} = Work.reductions(fun, native: :elixir)
    {words, _result} = Work.words(fun, native: :elixir)
    {work_budget, words_budget} = Map.fetch!(@budgets, what)
    assert work < work_budget, "#{what}, reductions on the Elixir path: #{work}"
    assert words < words_budget, "#{what}, words on the Elixir path: #{words}"

    with true <- Native.runs?([:ladder, :m4_finish, :lttb_finish, :group_sum, :take, :take_bits]),
         {:ok, budget} <- Map.fetch(@kernels_budgets, what) do
      {work, _result} = Work.reductions(fun, native: :normal_schedulers)
      assert work < budget, "#{what}, reductions with the kernels: #{work}"
    end

    result
  end

  # -- finishing's series (spec/01 §2.4) ---------------------------------------------------

  @hosts Schema.new!(%{
           t: %{type: :time},
           host: %{type: :category, identity: true},
           cpu: %{type: :number}
         })

  defp readings do
    base = ~U[2026-01-01 00:00:00Z]

    Table.new!([
      {:t, :time, for(i <- 0..(@n - 1), do: DateTime.add(base, div(i, 50), :second))},
      {:host, :category, for(i <- 0..(@n - 1), do: "h#{rem(i, 50)}")},
      {:cpu, :number, for(i <- 0..(@n - 1), do: rem(i * 7, 100) * 1.0)}
    ])
  end

  @tag verifies: "packed-readers-cost"
  @tag timeout: 300_000
  test "finishing a budget groups its series by the category's codes" do
    table = readings()
    request = Request.new!(now: @now, budget: 2_000)
    finish = fn -> Finish.finish(Delivery.new!(table), %Description{schema: @hosts}, request) end
    {:ok, finished} = measured(:finish, finish)
    assert Table.size(finished.rows) in 1..2_000
  end

  # -- a delta, and Table.equal?/2 (spec/01 §1.1.2, §1.1.4) -------------------------------

  @slotted Schema.new!(%{
             "id" => %{type: :category, identity: true},
             "t" => %{type: :number, window: true},
             "v" => %{type: :number}
           })

  # 8,192 rows in one slot of a source's table, ids "e0" to "e1999".
  defp slotted do
    n = 8_192

    Table.new!(
      [
        {"id", :category, for(i <- 0..(n - 1), do: "e#{rem(i, 2_000)}")},
        {"t", :number, Enum.to_list(0..(n - 1))},
        {"v", :number, for(i <- 0..(n - 1), do: i * 1.0)}
      ],
      origin: %{source: "taps", resolution: 1, window: "t", span: 10_000}
    )
  end

  defp change(fields),
    do:
      Map.merge(
        %{insert: [], retract: [], replace: [], schema: @slotted, settled: nil, thinned: false},
        Map.new(fields)
      )

  defp replaced(ids) do
    replace = [%{from: 0, to: 10_000, identities: ids, rows: []}]
    {table, [], 0} = Table.apply(slotted(), change(settled: 20_000, replace: replace))
    table
  end

  @tag verifies: "packed-readers-cost"
  test "a replacement of many identities tests each row's identity once" do
    ids = for i <- 0..999, do: "e#{i * 2}"
    replace = [%{from: 0, to: 10_000, identities: ids, rows: []}]
    table = slotted()

    {applied, [], 0} =
      measured(:predicate, fn ->
        Table.apply(table, change(settled: 20_000, replace: replace))
      end)

    kept = MapSet.new(ids)
    assert Enum.all?(Table.column(applied, "id"), &(not MapSet.member?(kept, &1)))
    assert Table.size(applied) == 8_192 - Enum.count(0..8_191, &(rem(rem(&1, 2_000), 2) == 0))
  end

  @tag verifies: "packed-readers-cost"
  test "Table.equal?/2 tells tables with deltas apart by their digests" do
    a = replaced(["e0"])
    b = replaced(["e2"])
    refute measured(:equal, fn -> Table.equal?(a, b) end)
    assert Table.equal?(a, replaced(["e0"]))
  end

  # -- a push's served window (spec/01 §4) ------------------------------------------------

  @window Schema.new!(%{"t" => %{type: :number, window: true}, "v" => %{type: :number}})

  @tag verifies: "packed-readers-cost"
  test "the first drain after a snapshot reads its window's ends from the column's extent" do
    ref = make_ref()
    version = Schema.version(@window)

    table =
      Table.new!([
        {"t", :number, Enum.to_list(0..(@n - 1))},
        {"v", :number, List.duplicate(1, @n)}
      ])

    snapshot = Delivery.new!(table, schema: version, served: [position: 0])
    {:ok, push} = Push.receive(Push.new!(:ticks, ref), Push.schema_message(ref, @window))
    push = Push.drain(Push.snapshot(push, snapshot), &{:error, &1})
    increment = Delivery.new!([%{"t" => @n, "v" => 2}], schema: version)
    {:ok, push} = Push.receive(push, Push.increment_message(ref, 1, increment))

    drained = measured(:drain, fn -> Push.drain(push, &{:error, &1}) end)
    assert drained.errors == []
    assert Push.held(drained).served.window == [0, @n]
  end

  # -- a combined source's seam (spec/01 §10.2) -------------------------------------------

  @tag verifies: "packed-readers-cost"
  test "a combined source's seam bisects a sorted part" do
    part = fn from ->
      ts = Enum.to_list(from..(from + @n - 1))
      table = Table.new!([{"t", :number, ts}, {"v", :number, ts}])

      {:ok, sorted} =
        Table.from_chunks([{"t", :number}, {"v", :number}], Table.chunks(table), sorted: "t")

      Static.new!(sorted, schema: @window)
    end

    {:ok, combined} = Combined.new([part.(@n), part.(0)])
    {:ok, description} = Source.describe(combined, nil)
    request = Request.new!(window: [10, 2 * @n], now: @now)

    {:ok, delivery} = measured(:seam, fn -> Source.fetch(combined, description, request) end)
    assert Table.column(delivery.rows, "t") == Enum.to_list(10..(2 * @n - 1))
  end

  # -- a static source's identities (spec/01 §10.4) ---------------------------------------

  @identified Schema.new!(%{"id" => %{type: :number, identity: true}, "v" => %{type: :number}})

  @tag verifies: "packed-readers-cost"
  test "a static source checks its identity column by its validity bits" do
    ids = Enum.to_list(0..(@n - 1))
    table = Table.new!([{"id", :number, ids}, {"v", :number, ids}])
    assert {:ok, _static} = measured(:static, fn -> Static.new(table, schema: @identified) end)

    gap = Table.new!([{"id", :number, [nil | tl(ids)]}, {"v", :number, ids}])

    assert {:error, [{[:rows, "id"], :no_identity}]} = Static.new(gap, schema: @identified)
  end
end
