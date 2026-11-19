defmodule Macaw.Data.DrainChunkTermTest do
  @moduledoc """
  A change into a holding of many chunks visits only the chunks it writes (macaw_data#407,
  spec/01 §1.1.4, §4): for generated changelogs over holdings of many chunks, in slots of
  numbers and of times, settled and open, by row count and indexed, with insertions in
  order, late and into new slots, retractions held and not, and range replacements,
  applied one after another, every view `Table.apply_tracked/3` lays (each chunk, its id,
  digest and contents), the table's size and next position, its faults, unheld count and
  index, and what each change wrote (`changed`, `dropped`, `before` and the digests kept
  for hashing, which `Push.changed/1` and `Push.write_seq/2` are learned from) are those
  of the path before it, `Macaw.Data.Test.ApplyWalked`. Slots past a float's precision,
  which may lie out of their rows' order, are among them; so are slices of the holdings
  to their end.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Table.Identity
  alias Macaw.Data.Test.ApplyWalked

  @t0 ~U[2026-01-01 00:00:00Z]

  defp schema(type),
    do:
      Schema.new!(%{
        "id" => %{type: :number, identity: true},
        "t" => %{type: type, window: true},
        "v" => %{type: :number}
      })

  defp header(type), do: [{"id", :number}, {"t", type}, {"v", :number}]

  defp row(id, t), do: %{"id" => id, "t" => t, "v" => rem(id * 7, 11)}

  defp table(rows, type, span) do
    rows = Enum.sort_by(rows, &position(&1["t"]))
    columns = for {name, type} <- header(type), do: {name, type, Enum.map(rows, & &1[name])}
    Table.new!(columns, origin: %{source: "s", resolution: 1, window: "t", span: span})
  end

  defp position(%DateTime{} = t), do: DateTime.to_unix(t, :microsecond)

  defp position(%NaiveDateTime{} = t),
    do: NaiveDateTime.diff(t, ~N[1970-01-01 00:00:00], :microsecond)

  defp position(n), do: n

  defp change(type, fields),
    do:
      Map.merge(
        %{
          insert: [],
          retract: [],
          replace: [],
          schema: schema(type),
          settled: nil,
          thinned: false
        },
        Map.new(fields)
      )

  # Each step applied through both paths, from the same table, compared, and the live
  # path's table carried to the next step.
  defp same!(held, steps, index) do
    Enum.reduce(steps, {held, index, %{}, %{}}, fn change, {held, index, live_h, walked_h} ->
      {table, faults, unheld, live_index, changes} =
        Table.apply_tracked(held, Map.put(change, :hashing, live_h), index)

      {views, size, next, faults_was, unheld_was, walked_index, changes_was} =
        ApplyWalked.applied(held, Map.put(change, :hashing, walked_h), index)

      assert Table.chunks(table) == views
      assert {table.size, table.next} == {size, next}
      assert {faults, unheld} == {faults_was, unheld_was}
      assert pairs(live_index) == pairs(walked_index)

      assert Map.take(changes, [:changed, :dropped, :before]) ==
               Map.take(changes_was, [:changed, :dropped, :before])

      assert digests(changes.hashing) == digests(changes_was.hashing)
      {table, live_index, changes.hashing, changes_was.hashing}
    end)
  end

  defp pairs(nil), do: nil
  defp pairs(index), do: Enum.sort(Identity.pairs(index))

  # A hash context is a reference, so only the digests it continues are compared.
  defp digests(hashing), do: Map.new(hashing, fn {id, {digest, _contexts}} -> {id, digest} end)

  defp step_gen(times) do
    gen all(
          inserts <- list_of(member_of(times), max_length: 6),
          picks <-
            list_of(tuple({integer(0..10_000), member_of([:row, :identity, :absent])}),
              max_length: 4
            ),
          ranges <- list_of(tuple({member_of(times), integer(0..3), boolean()}), max_length: 2),
          settled <- one_of([constant(nil), member_of(times)])
        ) do
      %{inserts: inserts, picks: picks, ranges: ranges, settled: settled}
    end
  end

  # A generated step's change over the rows `held` started with.
  defp step(%{inserts: inserts, picks: picks, ranges: ranges, settled: settled}, rows, k, shift) do
    insert = for {t, i} <- Enum.with_index(inserts), do: row(10_000 * (k + 1) + i, t)

    retract =
      for {n, how} <- picks do
        r = Enum.at(rows, rem(n, length(rows)))

        case how do
          :row -> r
          :identity -> Map.take(r, ["id", "t"])
          :absent -> %{r | "id" => -1}
        end
      end

    replace =
      for {{from, width, whole?}, i} <- Enum.with_index(ranges) do
        to = shift.(from, width)
        ids = if whole?, do: nil, else: Enum.map(Enum.take(rows, 3), & &1["id"])
        %{from: from, to: to, identities: ids, rows: [row(20_000 * (k + 1) + i, from)]}
      end

    %{insert: insert, retract: retract, replace: replace, settled: settled}
  end

  @tag verifies: "drain-chunk-term"
  property "a changelog over many chunks in number slots lays every view as the walk does" do
    check all(
            span <- member_of([1, 2, 5, 10]),
            chunks <- member_of([3, 40, 130]),
            per <- integer(1..4),
            extreme? <- frequency([{3, constant(false)}, {2, constant(true)}]),
            steps <-
              list_of(step_gen(times(chunks, span, extreme?)), min_length: 1, max_length: 4),
            max_runs: 60
          ) do
      ts = for c <- 0..(chunks - 1), i <- 1..per, do: c * span + rem(i, span)
      ts = if extreme?, do: ts ++ extremes(), else: ts
      rows = for {t, id} <- Enum.with_index(ts), do: row(id, t)
      held = table(rows, :number, span)
      shift = fn from, w -> from + w * span end

      changes =
        for {s, k} <- Enum.with_index(steps), do: change(:number, step(s, rows, k, shift))

      same!(held, changes, nil)
    end
  end

  defp times(chunks, span, extreme?) do
    top = chunks * span

    base = [
      -2 * span,
      0,
      1,
      div(top, 2),
      div(top, 2) + 0.5,
      top - span,
      top - 1,
      top - 0.5,
      top,
      top + span,
      top + 3 * span + 0.5
    ]

    if extreme?, do: base ++ extremes(), else: base
  end

  # Values past a float's precision over the span: their own slots, and integers' beside them.
  defp extremes,
    do: [
      1.152921504606847e18,
      1_152_921_504_606_846_976,
      1_152_921_504_606_846_983,
      # A float between two integers of one slot, its own slot: that slot is laid in two
      # chunks, apart.
      1_152_921_504_606_847_231,
      1.152921504606847232e18,
      1_152_921_504_606_847_233,
      -1_152_921_504_606_846_976
    ]

  @tag verifies: "drain-chunk-term"
  property "a changelog over many chunks in time slots lays every view as the walk does" do
    check all(
            chunks <- member_of([3, 60]),
            naive? <- boolean(),
            steps <- list_of(step_gen(time_values(60)), min_length: 1, max_length: 3),
            max_runs: 30
          ) do
      ts = for s <- 0..(chunks * 10 - 1)//3, do: DateTime.add(@t0, s)
      rows = for {t, id} <- Enum.with_index(ts), do: row(id, t)
      held = table(rows, :time, Duration.new!(second: 10))
      shift = fn from, w -> time_add(from, w * 10) end
      steps = for {s, k} <- Enum.with_index(steps), do: step(s, rows, k, shift)
      steps = if naive?, do: Enum.map(steps, &naive/1), else: steps
      same!(held, Enum.map(steps, &change(:time, &1)), nil)
    end
  end

  defp time_values(chunks),
    do:
      for(
        s <- [-20, 0, 5, 300, 305, chunks * 10 - 5, chunks * 10, chunks * 10 + 25],
        do: DateTime.add(@t0, s)
      )

  defp time_add(%DateTime{} = t, s), do: DateTime.add(t, s)
  defp time_add(%NaiveDateTime{} = t, s), do: NaiveDateTime.add(t, s)

  # The step's inserted times as naive times at the same instants, so slots of two kinds
  # name one instant.
  defp naive(step),
    do: %{step | insert: Enum.map(step.insert, &%{&1 | "t" => DateTime.to_naive(&1["t"])})}

  @tag verifies: "drain-chunk-term"
  @tag timeout: 300_000
  property "a changelog over a holding by row count, indexed, lays every view as the walk does" do
    n = 4 * Table.chunk_rows() - 50
    rows = for id <- 0..(n - 1), do: row(id, id)
    held = table(rows, :number, nil)
    index = Identity.build(held, ["id"])
    times = [5.5, 8_191, 8_191.5, 16_384.5, n - 1, n - 0.5, n + 3, n + 9_000]
    shift = fn from, w -> from + w * 1_000 end

    check all(steps <- list_of(step_gen(times), min_length: 1, max_length: 3), max_runs: 15) do
      changes = for {s, k} <- Enum.with_index(steps), do: change(:number, step(s, rows, k, shift))
      same!(held, changes, index)
    end
  end

  @tag verifies: "drain-chunk-term"
  property "a slice, of a table or of a slice, is the views the walk from the first cuts" do
    check all(
            counts <- list_of(integer(1..9), min_length: 1, max_length: 30),
            cuts <-
              list_of(tuple({integer(0..300), integer(0..300)}), min_length: 1, max_length: 3)
          ) do
      rows = for {n, c} <- Enum.with_index(counts), i <- 1..n, do: row(c * 10 + i, c * 10 + i)

      Enum.reduce(cuts, table(rows, :number, 10), fn {start, count}, held ->
        size = Table.size(held)
        sliced = Table.slice(held, start, count)
        first = min(start, size)
        n = min(count, size - first)
        assert Table.chunks(sliced) == walked_cut(Table.chunks(held), first, n)
        assert Table.size(sliced) == n
        sliced
      end)
    end
  end

  # `Reshape.cut/3` as it was: the views of `take` rows after the first `skip`.
  defp walked_cut(_views, _skip, 0), do: []

  defp walked_cut([{_c, _f, n} | rest], skip, take) when skip >= n,
    do: walked_cut(rest, skip - n, take)

  defp walked_cut([{chunk, first, n} | rest], skip, take) do
    k = min(n - skip, take)
    [{chunk, first + skip, k} | walked_cut(rest, 0, take - k)]
  end
end
