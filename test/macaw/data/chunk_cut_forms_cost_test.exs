defmodule Macaw.Data.ChunkCutFormsCostTest do
  @moduledoc """
  What withdrawing 1,000 rows from an open 8,192-row chunk costs with a column of each
  form a cut used to pack again (macaw_data#362, spec/01 §1.1.4): the cut gathers the
  column where it lies, so each form costs, beyond finding the rows, about what an int64
  column's cut does, and never the chunk's rows read and packed again. Measured on the
  Elixir path, which CI's test-elixir job runs without the kernels, and which this path takes either way.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Test.Work

  @n 8_192
  @t0 ~U[2026-01-01 00:00:00.000000Z]

  defp zoned(t, {tz, abbr, offset, std}) do
    wall = DateTime.add(t, offset + std, :second)
    %{wall | time_zone: tz, zone_abbr: abbr, utc_offset: offset, std_offset: std}
  end

  @zones [{"Etc/UTC", "UTC", 0, 0}, {"Europe/Paris", "CET", 3600, 0}]

  # Each form's column, beside an int64 identity.
  defp value(:int64, i), do: i * 3
  defp value(:zoned, i), do: zoned(DateTime.add(@t0, i), Enum.at(@zones, rem(i, 2)))
  defp value(:mixed_utc, i), do: %{DateTime.add(@t0, i) | microsecond: {0, rem(i, 3) * 3}}

  defp value(:mixed_naive, i), do: DateTime.to_naive(value(:mixed_utc, i))

  defp value(:binary, i), do: <<255, i::32>>
  defp value(:point, i), do: {i, rem(i, 7)}
  defp value(:terms, i), do: {:series, rem(i, 5) + 1}

  defp value(:list, i),
    do: if(rem(i, 2) == 0, do: DateTime.add(@t0, i), else: Date.add(~D[2026-01-01], i))

  defp value(:category_bool, i), do: if(rem(i, 3) == 0, do: true, else: "c#{rem(i, 50)}")
  defp value(:integral, i), do: if(rem(i, 2) == 0, do: i, else: i + 0.5)

  defp type(form) when form in [:zoned, :mixed_utc, :mixed_naive, :list], do: :time
  defp type(:binary), do: :text
  defp type(:point), do: :point
  defp type(:terms), do: :term
  defp type(:category_bool), do: :category
  defp type(_form), do: :number

  # Reductions of withdrawing every eighth row, 1,000 in all, from the open chunk.
  defp cut(form) do
    schema = Schema.new!(%{"id" => %{type: :number, identity: true}, "c" => %{type: type(form)}})
    ids = Enum.to_list(0..(@n - 1))
    table = Table.new!([{"id", :number, ids}, {"c", type(form), Enum.map(ids, &value(form, &1))}])
    retract = for i <- 0..999, do: %{"id" => i * 8}

    change = %{
      insert: [],
      retract: retract,
      replace: [],
      schema: schema,
      settled: nil,
      thinned: false
    }

    {work, {out, [], 0}} =
      Work.reductions(fn -> Table.apply(table, change) end, native: :normal_schedulers)

    assert Table.size(out) == @n - 1_000
    work
  end

  # Measured 2026-11-18 on the Elixir path, reductions beyond the int64 column's cut
  # (1,255,731, most of it finding the 1,000 rows and reading each): zoned 167,217, UTC of
  # mixed precision 362,766, naive so 510,789, binary 63,688, a point 386,357, a term
  # column's terms 101,410, a list 4,241,938 (its terms hashed one by one), a category beside booleans
  # 293,411, integral numbers 116,531. Before macaw_data#362, each packed the chunk again:
  # 779,255, 1,038,808, 1,202,818, 575,717, 1,018,391, 689,436, 5,270,005, 749,446 and
  # 684,570.
  @beyond %{
    zoned: 400_000,
    mixed_utc: 600_000,
    mixed_naive: 750_000,
    binary: 300_000,
    point: 650_000,
    terms: 350_000,
    list: 4_700_000,
    category_bool: 500_000,
    integral: 350_000
  }

  @tag verifies: "chunk-cut-forms-cost"
  @tag timeout: 300_000
  test "a 1,000-row cut of each form costs about what an int64 column's does" do
    base = cut(:int64)

    over =
      for {form, budget} <- @beyond, (beyond = cut(form) - base) >= budget, do: {form, beyond}

    assert over == [], "beyond the int64 cut's #{base}: #{inspect(over)}"
  end
end
