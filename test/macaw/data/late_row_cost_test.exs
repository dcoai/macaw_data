defmodule Macaw.Data.LateRowCostTest do
  @moduledoc """
  What placing one late row costs in a chunk laid by row count (macaw_data#356, spec/01
  §1.1.4): its own placement, as a side row of the chunk's delta, not the chunk's
  rewrite. One row's work is appending one row in order to the same chunk, which joins
  it after the held rows and hashes the chunk once (§1.1.2); a late row costs that within
  a constant, whatever the chunk's row count. Measured on the Elixir path, which CI's
  test-elixir job runs without the kernels, and which this path takes either way: no kernel is called.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Table.Chunk
  alias Macaw.Data.Test.Work

  @schema Schema.new!(%{
            "id" => %{type: :number, identity: true},
            "t" => %{type: :number, window: true},
            "s" => %{type: :text},
            "v" => %{type: :number}
          })

  # One chunk of `n` rows laid by row count with its window field, and a text column, so
  # the chunk is not int64 and float64 alone.
  defp held(n) do
    ids = Enum.to_list(0..(n - 1))

    Table.new!(
      [
        {"id", :number, ids},
        {"t", :number, ids},
        {"s", :text, Enum.map(ids, &"r#{&1}")},
        {"v", :number, Enum.map(ids, &(&1 * 0.5))}
      ],
      origin: %{source: "taps", resolution: 1, window: "t", span: nil}
    )
  end

  defp change(rows),
    do: %{insert: rows, retract: [], replace: [], schema: @schema, settled: nil, thinned: false}

  defp row(id, t), do: %{"id" => id, "t" => t, "s" => "r#{t}", "v" => t * 0.5}

  # Reductions and words of applying `rows` to `table`, one chunk in and one out, and the
  # table it answers.
  defp applied(table, rows) do
    fun = fn -> Table.apply(table, change(rows)) end
    {work, {out, [], 0}} = Work.reductions(fun, native: :normal_schedulers)
    {words, _out} = Work.words(fun, native: :normal_schedulers)
    assert [_one] = Table.chunks(out)
    {work, words, out}
  end

  # One late row, one in order, and a second late row in the chunk already holding the
  # first as a side row, into a chunk of `n` rows: reductions.
  defp costs(n) do
    table = held(n)
    {late, _words, out} = applied(table, [row(n, 7)])
    {in_order, _words, _out} = applied(table, [row(n, n)])
    {second, _words, _out} = applied(out, [row(n + 1, 9)])
    [{chunk, 0, _n}] = Table.chunks(out)
    assert Chunk.delta?(chunk), "the late row is a side row"
    %{late: late, in_order: in_order, second: second}
  end

  # Measured 2026-11-18 on the Elixir path, and the same with the kernels loaded:
  # - 1,000 rows: late 11,116 reductions, in order 11,085, a second late row 11,116;
  # - 8,000 rows: late 77,173, in order 77,142, a second late row 77,173;
  # - 8,192 rows: late 81,453 reductions and 10,966 words. Before macaw_data#356,
  #   1,081,508 and 1,374,568: the chunk read, 393,459; its rows sorted, 147,623; packed,
  #   428,028; hashed, 69,355; finding the late row and its chunk, the rest.
  # A late row costs 31 reductions more than an in-order one at every size: the binary
  # search, the side row's place and its delta. Both grow with the chunk by its hash and
  # its columns joined once, nothing else; in words, by the validity bitmaps sliced, a
  # word for 64 rows.
  # Since macaw_data#377 an in-order row's text join keeps the held offsets as they lie,
  # where a late row's splice still moves the offsets after its place, about one
  # reduction a held row: measured 2026-11-18, late 11,201 and in order 10,060 at 1,000
  # rows, 77,289 and 69,267 at 8,000. So the constant is a row's work and that.
  @constant 1_000
  @per_held_row 1.25
  @one_late {150_000, 60_000}

  @tag verifies: "late-row-cost"
  @tag timeout: 120_000
  test "one late row costs one row's work within a constant, whatever the chunk's size" do
    for n <- [1_000, 8_000] do
      c = costs(n)
      bound = @constant + @per_held_row * n
      assert c.late - c.in_order < bound, "#{n} rows: late #{c.late}, in order #{c.in_order}"
      assert c.second - c.in_order < bound, "#{n} rows: second #{c.second}"
    end
  end

  @tag verifies: "late-row-cost"
  @tag timeout: 120_000
  test "one late row in an 8,192-row chunk is placed, not the chunk written again" do
    {work, words, _out} = applied(held(8_192), [row(8_192, 7)])
    {work_budget, words_budget} = @one_late
    assert work < work_budget, "reductions: #{work}"
    assert words < words_budget, "words: #{words}"
  end
end
