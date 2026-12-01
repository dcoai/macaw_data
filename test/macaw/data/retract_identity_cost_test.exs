defmodule Macaw.Data.RetractIdentityCostTest do
  @moduledoc """
  What a retraction by a dictionary or a text identity costs (macaw_data#361, spec/01
  §4.2): the rows of its identity found where the column lies, a dictionary's code in its
  strings and a text identity in a lookup read once a chunk a drain, never the column or
  the dictionary decoded a retraction. Measured on the Elixir path, which CI's test-elixir job
  runs without the kernels, and which this path takes either way: no kernel is called.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Test.Work

  @n 10_000

  # A table of 10,000 rows, two chunks, each row's identity its own `host-<i>`, held as a
  # dictionary (`:category`) or as text.
  defp held(type) do
    ids = for i <- 0..(@n - 1), do: "host-#{i}"
    Table.new!([{"id", type, ids}, {"v", :number, Enum.to_list(0..(@n - 1))}])
  end

  defp schema(type),
    do: Schema.new!(%{"id" => %{type: type, identity: true}, "v" => %{type: :number}})

  # Reductions of retracting `r` rows spread over the table, each by its identity alone.
  defp work(type, r) do
    table = held(type)
    retract = for i <- 0..(r - 1), do: %{"id" => "host-#{div(i * @n, r)}"}

    change = %{
      insert: [],
      retract: retract,
      replace: [],
      schema: schema(type),
      settled: nil,
      thinned: false
    }

    {work, {out, faults, 0}} =
      Work.reductions(fn -> Table.apply(table, change) end, native: :normal_schedulers)

    {work, out, faults}
  end

  # Measured 2026-11-18 on the Elixir path, reductions (words, ms):
  # - dictionary: 1 retraction 221,344 (1,619,797, 13 ms), 100 371,716, 1,000 1,471,217
  #   (2,445,749, 65 ms). Before macaw_data#361: 281,352 (1,178,970, 12 ms), 9,836,737 and
  #   96,421,455 (157,525,353, 2.0 s): every string of the dictionary made again to find a
  #   key's code, and again to read the one row found, a retraction and a chunk.
  # - text: 165,338 (674,573, 5 ms), 228,260 and 568,274 (1,275,895, 13 ms). Before:
  #   225,348 (206,074, 3 ms), 11,181,580 and 110,557,507 (110,477,116, 1.2 s): the column
  #   decoded and compared row by row a retraction and a chunk.
  # The one retraction is mostly the two chunks cut and hashed once; each more costs
  # about 1,250 reductions with a dictionary and 400 with text, where it cost 96,000 and
  # 110,000.
  @thousand %{category: 3_000_000, text: 1_500_000}
  @each 2_500

  @tag verifies: "retract-identity-cost"
  @tag timeout: 300_000
  test "a retraction by a dictionary or text identity costs the rows it finds, not the column" do
    for type <- [:category, :text] do
      {one, _out, []} = work(type, 1)
      {thousand, out, []} = work(type, 1_000)

      assert thousand < @thousand[type], "#{type}: 1,000 retractions cost #{thousand}"

      assert (thousand - one) / 999 < @each,
             "#{type}: each retraction past the first costs #{div(thousand - one, 999)}"

      assert Table.size(out) == @n - 1_000
    end
  end
end
