defmodule Macaw.Data.FinishGroupsCostTest do
  @moduledoc """
  What finishing 100,000 rows by a bool or a text category costs (macaw_data#363, spec/01
  §1.1.6): the series grouped on the column's bits or offsets where they lie, no value
  decoded, and rows given as rows reduced with their readings packed as numbers, never a
  column of terms. Measured on the Elixir path, which CI's test-elixir job runs without the kernels.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Source.{Description, Finish, Request}
  alias Macaw.Data.Source.Finish.Columns
  alias Macaw.Data.Test.Work

  @n 100_000
  @base ~U[2026-01-01 00:00:00Z]
  @request Request.new!(now: ~U[2026-10-27 00:00:00Z], budget: 2_000)

  defp times, do: for(i <- 0..(@n - 1), do: DateTime.add(@base, div(i, 50), :second))
  defp hosts, do: for(i <- 0..(@n - 1), do: "h#{rem(i, 50)}")
  defp cpus, do: for(i <- 0..(@n - 1), do: rem(i * 7, 100) * 1.0)

  @text Schema.new!(%{t: %{type: :time}, host: %{type: :category}, cpu: %{type: :number}})

  # Measured 2026-11-18 on the Elixir path, reductions (words):
  # - grouping 100,000 rows by a text category of 50 values: 530,141 (4,643,490); before
  #   macaw_data#363, 1,117,706 (4,736,375), the column decoded a chunk at a time;
  # - by a bool category: 704,677 (599,793); before, 1,129,681 (2,633,115);
  # - finishing them by a text category to a budget of 2,000: 8,988,860 (20,793,426, 590
  #   ms); before, 9,576,885 (20,972,659, 560 ms);
  # - finishing them given as rows: 15,536,818 (13,704,571, 162 ms); before, 18,145,119
  #   (16,695,847, 169 ms), each series' readings a column of terms.
  @group_text 800_000
  @group_bool_words 1_200_000
  @finish_text 9_300_000
  @finish_rows 16_800_000
  @finish_rows_words 15_000_000

  @tag verifies: "finish-groups-cost"
  @tag timeout: 300_000
  test "finishing 100,000 rows by a text or bool category costs its codes, and rows no column of terms" do
    text = Table.new!([{"t", :time, times()}, {"host", :text, hosts()}, {"cpu", :number, cpus()}])
    bool = Table.new!([{"up", :category, for(i <- 0..(@n - 1), do: rem(i, 3) == 0)}])

    {grouped, groups} = Work.reductions(fn -> Columns.groups(text, ["host"]) end)
    assert length(groups) == 50
    assert grouped < @group_text, "grouping by a text category: #{grouped}"

    {bool_words, _groups} = Work.words(fn -> Columns.groups(bool, ["up"]) end)
    assert bool_words < @group_bool_words, "grouping by a bool category: #{bool_words} words"

    description = %Description{schema: @text}
    table = Delivery.new!(text)

    {finished, {:ok, _out}} =
      Work.reductions(fn -> Finish.finish(table, description, @request) end)

    assert finished < @finish_text, "finishing by a text category: #{finished}"

    rows = Delivery.new!(Table.rows!(text))
    fun = fn -> Finish.finish(rows, description, @request) end
    {by_rows, {:ok, out}} = Work.reductions(fun)
    {by_rows_words, _out} = Work.words(fun)
    assert length(out.rows) == 2_000
    assert by_rows < @finish_rows, "finishing rows: #{by_rows}"
    assert by_rows_words < @finish_rows_words, "finishing rows: #{by_rows_words} words"
  end
end
