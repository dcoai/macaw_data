defmodule Macaw.Data.FormatMeasureCostTest do
  @moduledoc """
  A measure's default format resolves its unit once (spec/05 §6, spec/03 §6,
  macaw_data#459): `Format.for_measure/2` keeps each conversion and suffix it writes by,
  so `Format.measure/2` applies a conversion and reads no unit code per value. Reading a
  code is `ucum`'s parse, and its cost is pinned beside, so a change to the unit layer
  that brings a per-value read back fails here, not in a repository downstream. Measured
  on the Elixir path, which CI's test-elixir job runs.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Format, Unit}
  alias Macaw.Data.Test.Work

  # One value written, measured 2026-11-30 (macaw_data#459): 135 reductions for 4.5 `ms`
  # at precision 2, 349 for 1,500,000 `By` and 70 for 42 `%`; on 0.20.0, which read the
  # codes for every value, 1,185, 6,386 and 70 (444, 2,515 and 70 before `ucum`, 7cc7d6a).
  @measure_budgets %{"ms" => 250, "By" => 600, "%" => 150}

  # One read of `ms`, measured 2026-11-30: 303 reductions to parse it and 379 to write its
  # symbol (115 and 173 before `ucum`). Nearly all of a parse is `Ucum.parse/1`'s (294).
  @parse_budget 400
  @symbol_budget 500

  defp work(fun) do
    {work, _result} = Work.reductions(fun, native: :elixir)
    work
  end

  @tag verifies: "format-default-cost"
  test "a value written by a measure's default costs a conversion applied, no code read" do
    cases = [
      {"ms", Format.for_measure!(%{unit: "ms"}, precision: 2), 4.5, "4.5ms"},
      {"By", Format.for_measure!(%{unit: "By"}), 1_500_000, "1.50 MB"},
      {"%", Format.for_measure!(%{unit: "%"}), 42, "42.00%"}
    ]

    counts =
      for {unit, format, value, written} <- cases do
        assert Format.measure(format, value) == written
        {unit, work(fn -> Format.measure(format, value) end), @measure_budgets[unit]}
      end

    assert Enum.filter(counts, fn {_unit, work, budget} -> work > budget end) == [],
           inspect(counts)

    # At or under the pre-`ucum` cost of a duration in `ms` (macaw_data#458).
    {"ms", ms, _budget} = List.keyfind(counts, "ms", 0)
    assert ms <= 451, "ms: #{ms}"
  end

  @tag verifies: "units-read-cost"
  test "reading a code and writing its symbol cost at most their budget" do
    parse = work(fn -> Unit.parse("ms") end)
    symbol = work(fn -> Unit.symbol("ms", annotations: true) end)

    assert parse <= @parse_budget, "parse: #{parse}"
    assert symbol <= @symbol_budget, "symbol: #{symbol}"
  end
end
