defmodule Macaw.Data.ManagersPlannerTest do
  @moduledoc """
  The read planner and its cost model (macaw_data#402, spec/01 §6.4.2): the reads a demand
  change needs, merged across held runs no longer than the measured merge distance, split
  at the cap, read ahead at a leading edge, one whole read where the adapter doesn't
  honor windows; and the range algebra the planner reads them by.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.Source.{Planner, Ranges}
  alias Macaw.Data.Source.Planner.Cost
  alias Macaw.Data.Table

  doctest Macaw.Data.Source.Ranges
  doctest Macaw.Data.Source.Planner

  @universe -300..300

  defp points(ranges), do: ranges |> Enum.flat_map(&points_of/1) |> MapSet.new()

  defp points_of({lo, hi}) do
    first = if lo == nil, do: @universe.first, else: max(lo, @universe.first)
    last = if hi == nil, do: @universe.last, else: min(hi - 1, @universe.last)
    if first <= last, do: Enum.to_list(first..last), else: []
  end

  # Ranges from generated bounds, kept inside the universe's middle so an open end reaches
  # past every bounded one.
  defp ranges_gen do
    list_of(
      bind({one_of([integer(-100..100), constant(nil)]), integer(0..12)}, fn
        {nil, n} -> constant({nil, -100 + n})
        {lo, n} -> one_of([constant({lo, lo + n + 1}), constant({lo, nil})])
      end),
      max_length: 6
    )
    |> map(&Ranges.normalize/1)
  end

  defp sorted_disjoint?(ranges) do
    ranges
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.all?(fn [{_, hi}, {lo, _}] -> hi != nil and lo != nil and hi <= lo end)
  end

  @tag verifies: ["managers-planner", "sources-managers-planner"]
  property "the range algebra agrees with sets of slots" do
    check all(a <- ranges_gen(), b <- ranges_gen()) do
      pa = points(a)
      pb = points(b)
      assert points(Ranges.union(a, b)) == MapSet.union(pa, pb)
      assert points(Ranges.subtract(a, b)) == MapSet.difference(pa, pb)
      assert points(Ranges.intersect(a, b)) == MapSet.intersection(pa, pb)

      for r <- [Ranges.union(a, b), Ranges.subtract(a, b), Ranges.intersect(a, b)] do
        assert sorted_disjoint?(r) and Ranges.normalize(r) == r
      end

      for r <- b, do: assert(Ranges.covers?(a, r) == MapSet.subset?(points([r]), pa))
    end
  end

  defp length_of({lo, hi}) when is_integer(lo) and is_integer(hi), do: hi - lo
  defp length_of(_open), do: :infinity

  @tag verifies: ["managers-planner", "sources-managers-planner"]
  property "reads cover every needed slot not held, and read another only between merged gaps or ahead" do
    check all(
            needed <- ranges_gen(),
            held <- ranges_gen(),
            call <- integer(0..40),
            cap <- integer(1..20),
            ahead <- integer(0..3)
          ) do
      {:ok, cost} = Cost.new(call: call * 1.0, row: 1.0)
      distance = Cost.merge_distance(cost, 1)

      {:ok, reads} =
        Planner.plan(needed, held, cost: cost, rows_per_slot: 1, cap: cap, ahead: ahead)

      gaps = Ranges.subtract(needed, held)

      assert sorted_disjoint?(reads)
      assert MapSet.subset?(points(gaps), points(reads))

      # Nothing but a gap is read, save the slots between two gaps merged, each run at most
      # the distance, and the read-ahead: one run after the last gap, ending where the reads
      # end, at most `ahead` slots in all though a cap split it across the last reads
      # (§6.4.2: the last read reaches ahead, then is split by the cap).
      gap_ends = MapSet.new(gaps, &elem(&1, 1))
      gap_starts = MapSet.new(gaps, &elem(&1, 0))
      last_gap_end = with {_lo, hi} <- List.last(gaps), do: hi
      reads_end = with {_lo, hi} <- List.last(reads), do: hi

      for {lo, hi} = run <- Ranges.subtract(reads, gaps) do
        if lo == last_gap_end do
          assert hi == reads_end and length_of(run) <= ahead,
                 "read-ahead #{inspect(run)} of #{inspect(reads)}, ahead #{ahead}"
        else
          assert lo in gap_ends and hi in gap_starts and length_of(run) <= distance,
                 "#{inspect(reads)} reads #{inspect(run)}, distance #{distance}"
        end
      end

      # A bounded read is never longer than the cap.
      for read <- reads, length_of(read) != :infinity, do: assert(length_of(read) <= cap)

      # Neighbors not merged are further apart than the distance, or one read split.
      for [{_, hi}, {lo, _}] <- Enum.chunk_every(reads, 2, 1, :discard) do
        assert lo - hi > distance or lo == hi
      end
    end
  end

  @tag verifies: ["managers-planner", "sources-managers-planner"]
  test "gaps within the merge distance are one read, further ones two" do
    {:ok, cost} = Cost.new(call: 3.0, row: 1.0)
    assert Cost.merge_distance(cost, 1) == 3
    held = [{10, 13}, {20, 24}]
    needed = [{0, 30}]

    assert Planner.plan(needed, held, cost: cost, rows_per_slot: 1) ==
             {:ok, [{0, 20}, {24, 30}]}

    assert Planner.plan(needed, held, cost: cost, rows_per_slot: 1, cap: 8) ==
             {:ok, [{0, 8}, {8, 16}, {16, 20}, {24, 30}]}

    assert Planner.plan([{0, 5}], [], cost: cost, rows_per_slot: 1, ahead: 2) == {:ok, [{0, 7}]}

    assert Planner.plan([{0, 5}], [{6, 9}], cost: cost, rows_per_slot: 1, ahead: 4) ==
             {:ok, [{0, 6}]}

    assert Planner.plan([{3, nil}], [], cost: cost, cap: 2, ahead: 2) == {:ok, [{3, nil}]}
    assert Planner.plan(needed, [{0, 30}], cost: cost) == {:ok, []}
  end

  # The property's shrunk case at --seed 291763 (macaw_data#430): the last read reaches
  # ahead to [0, 11), then the cap splits it, so the read-ahead {9, 11} spans the last two
  # reads.
  @tag verifies: ["managers-planner", "sources-managers-planner"]
  test "the read-ahead is read before the cap splits the last read" do
    {:ok, cost} = Cost.new(call: 0.0, row: 1.0)
    assert Cost.merge_distance(cost, 1) == 0

    assert Planner.plan([{0, 9}], [], cost: cost, rows_per_slot: 1, cap: 5, ahead: 2) ==
             {:ok, [{0, 5}, {5, 10}, {10, 11}]}
  end

  @tag verifies: ["managers-planner", "sources-managers-planner"]
  test "an adapter that doesn't honor windows is read whole once, or not at all" do
    assert Planner.plan([{0, 5}, {9, 12}], [{0, 1}], windows: false) == {:ok, [{nil, nil}]}
    assert Planner.plan([{0, 5}], [{nil, nil}], windows: false) == {:ok, []}
    assert Planner.plan([], [], windows: false) == {:ok, []}
  end

  @tag verifies: ["managers-planner", "sources-managers-planner"]
  test "bad options are each their fault" do
    assert Planner.plan([], [], cap: 0, ahead: -1, windows: :yes, rows_per_slot: 0, cost: 3) ==
             {:error,
              [
                {[:cost], {:type, :cost}},
                {[:rows_per_slot], {:type, :number}},
                {[:cap], {:type, :pos_integer}},
                {[:ahead], {:type, :non_neg_integer}},
                {[:windows], {:type, :boolean}}
              ]}

    assert Planner.plan([], [], speed: 1) == {:error, [{[:speed], :unknown_key}]}
  end

  # -- the cost model -------------------------------------------------------------------------

  @tag verifies: ["managers-planner-cost", "sources-managers-planner"]
  property "observations of reads of several row counts fit a generated overhead and per-row cost" do
    check all(
            call <- float(min: 0.0, max: 10_000.0),
            row <- float(min: 0.0, max: 50.0),
            rows <- uniq_list_of(integer(0..20_000), min_length: 2, max_length: 12)
          ) do
      {:ok, cost} = Cost.new()
      cost = Enum.reduce(rows, cost, fn n, c -> Cost.observe(c, n, call + row * n) end)
      {c, r} = Cost.estimate(cost)
      assert_in_delta c, call, 1.0e-6 * max(1.0, call + row * 20_000)
      assert_in_delta r, row, 1.0e-6 * max(1.0, row)
      assert_in_delta Cost.read(cost, 100), c + 100 * r, 1.0e-6 * max(1.0, c + 100 * r)
    end
  end

  @tag verifies: ["managers-planner-cost", "sources-managers-planner"]
  test "with one row count or none the starting estimate holds, else a chunk's rows a call" do
    {:ok, none} = Cost.new()
    assert Cost.estimate(none) == {Table.chunk_rows() * 1.0, 1.0}
    assert Cost.merge_distance(none, Table.chunk_rows()) == 1

    {:ok, given} = Cost.new(call: 500.0, row: 2.0)
    assert Cost.estimate(Cost.observe(given, 100, 9_999.0)) == {500.0, 2.0}
    assert Cost.merge_distance(given, 10) == 25
    assert Cost.merge_distance(given, 1_000) == 0

    # A fit can't go negative: a cheaper large read than small one says its rows cost
    # nothing, and its calls what the reads cost on average.
    {:ok, c} = Cost.new()
    c = c |> Cost.observe(10, 100.0) |> Cost.observe(1_000, 50.0)
    {call, row} = Cost.estimate(c)
    assert row == 0.0 and call > 0.0
    assert Cost.merge_distance(c, 1) == :infinity

    assert Cost.new(call: -1, row: :x) ==
             {:error, [{[:call], {:type, :number}}, {[:row], {:type, :number}}]}
  end
end
