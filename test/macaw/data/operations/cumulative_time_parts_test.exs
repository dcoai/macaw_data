defmodule Macaw.Data.Operations.CumulativeTimePartsTest do
  # `cumulative` and `time_parts` (spec/04 §4.13, §4.14, macaw_data#309): a running
  # statistic along an order, exact across chunks, and the calendar parts of a time of any
  # kind in a zone. Errors are values: a malformed option, a reading the step cannot read
  # and a sum past a float's range are faults, never a raise.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Ops, Operations, Table}
  alias Macaw.Data.Derived.Sandbox
  alias Macaw.Data.Operations.Step
  alias Macaw.Data.Operations.Transforms.{Cumulative, TimeParts}
  alias Macaw.Data.Test.Storage

  @registry Operations.registry()

  defp run(node, rows), do: @registry |> Operations.apply!([node], rows) |> Table.rows!()

  defp checked(node) do
    {:ok, [checked]} = Operations.validate(@registry, [node], %{})
    checked
  end

  defp column(rows, name), do: Enum.map(rows, & &1[name])

  describe "cumulative (spec/04 §4.13)" do
    @rows [
      %{t: 3, v: 1, k: "a"},
      %{t: 1, v: 2.5, k: "a"},
      %{t: 5, v: nil, k: "b"},
      %{t: 0, v: 4, k: "b"},
      %{t: 2, v: -1, k: "a"}
    ]

    @tag verifies: "operations-cumulative-running"
    test "a running statistic along the rows' order, nils dropped, in the column as" do
      cumulative = fn node -> node |> Map.put(:op, "cumulative") |> run(@rows) end

      assert column(cumulative.(%{field: :v}), "cumulative") == [1, 3.5, 3.5, 7.5, 6.5]
      assert column(cumulative.(%{field: :v, fn: :count}), "cumulative") == [1, 2, 2, 3, 4]
      assert column(cumulative.(%{field: :v, fn: "min"}), "cumulative") == [1, 1, 1, 1, -1]
      assert column(cumulative.(%{field: :v, fn: :max, as: :top}), :top) == [1, 2.5, 2.5, 4, 4]

      assert column(cumulative.(%{field: :v, fn: :mean}), "cumulative") == [
               1.0,
               1.75,
               1.75,
               2.5,
               1.625
             ]

      # Every row is kept, in order, with every column it had.
      out = cumulative.(%{field: :v})
      assert Enum.map(out, &Map.delete(&1, "cumulative")) == @rows

      # Before any reading, the statistic of none: a sum 0, a min nil.
      gap = [%{v: nil}, %{v: 2}]
      assert column(run(%{op: "cumulative", field: :v}, gap), "cumulative") == [0, 2]
      assert column(run(%{op: "cumulative", field: :v, fn: :min}, gap), "cumulative") == [nil, 2]
    end

    @tag verifies: "operations-cumulative-running"
    test "it starts again at each change of by, and runs along order when given" do
      by = run(%{op: "cumulative", field: :v, by: :k}, @rows)
      assert column(by, "cumulative") == [1, 3.5, 0, 4, -1]

      # A change of key, not a group: a key met again starts again.
      rows = for {k, v} <- [{"a", 1}, {"b", 2}, {"a", 3}, {"a", 4}], do: %{k: k, v: v}

      assert column(run(%{op: "cumulative", field: :v, by: :k}, rows), "cumulative") == [
               1,
               2,
               3,
               7
             ]

      # Along `order`, ascending and stable, nil last, the rows in that order.
      ordered =
        run(%{op: "cumulative", field: :v, order: :t}, @rows ++ [%{t: nil, v: 10}, %{t: 0, v: 1}])

      assert column(ordered, :t) == [0, 0, 1, 2, 3, 5, nil]
      assert column(ordered, "cumulative") == [4, 5, 7.5, 6.5, 7.5, 7.5, 17.5]

      by_order = run(%{op: "cumulative", field: :v, order: :t, by: :k}, @rows)
      assert column(by_order, "cumulative") == [4, 2.5, 1.5, 2.5, 0]

      # Over times, min and max keep the reading's own kind and type.
      times = [%{at: ~U[2026-01-02 00:00:00Z]}, %{at: ~U[2026-01-01 00:00:00Z]}]
      table = Operations.apply!(@registry, [%{op: "cumulative", field: :at, fn: :min}], times)

      assert Table.column(table, "cumulative") == [
               ~U[2026-01-02 00:00:00Z],
               ~U[2026-01-01 00:00:00Z]
             ]

      assert Table.column_type(table, "cumulative") == :time
    end

    @tag verifies: "operations-cumulative-running"
    test "its outputs name its run's columns, a stored function calls it, and its faults are values" do
      for node <- [
            %{op: "cumulative", field: :v, by: :k},
            %{op: "cumulative", field: :v, fn: :count, as: :n}
          ] do
        {:ok, input} = Table.from(@rows)
        table = Operations.apply!(@registry, [node], input)

        assert Operations.outputs(@registry, [node], Operations.columns(input)) ==
                 {:ok, Operations.columns(table)}
      end

      {:ok, compiled} =
        Sandbox.compile(
          ~S|fn rows -> Macaw.Data.Ops.transform!(rows, "cumulative", %{field: "v", fn: :mean}) end|
        )

      assert Sandbox.run(compiled, [@rows]) ==
               {:ok, Ops.transform!(@rows, "cumulative", %{field: "v", fn: :mean})}

      assert Ops.transform([%{v: "x"}], "cumulative", %{field: "v"}) ==
               {:error, [{[0, "field"], {:reads, :number}}]}

      assert Ops.transform([%{v: 1}, %{v: ~D[2026-01-01]}], "cumulative", %{field: "v", fn: :max}) ==
               {:error, [{[0, "field"], {:reads, :comparable}}]}

      assert {:ok, _rows} = Ops.transform([%{v: "x"}], "cumulative", %{field: "v", fn: :count})

      for {key, value} <- [fn: :median, order: 3, by: 4.5, as: [1]] do
        assert {:error, [{[0, path], {:type, _}}]} =
                 Ops.transform(@rows, "cumulative", %{:field => "v", key => value})

        assert path == Atom.to_string(key)
      end

      # A running sum past a float's range is a fault, as sum's is.
      huge = [%{v: 1.0e308}, %{v: 1.0e308}, %{v: -1.0e308}]

      assert Ops.transform(huge, "cumulative", %{field: "v"}) ==
               {:error, [{[0, "field"], :overflow}]}

      assert Ops.transform(huge, "cumulative", %{field: "v", fn: :mean}) ==
               {:error, [{[0, "field"], :overflow}]}
    end

    @tag verifies: "operations-cumulative-exact"
    property "the last row equals the aggregate, the same bits under every chunking" do
      check all(
              values <-
                list_of(
                  one_of([float(min: -1.0e12, max: 1.0e12), integer(-1000..1000), constant(nil)]),
                  min_length: 1,
                  max_length: 40
                ),
              fun <- member_of(~w(sum count min max mean)),
              ordered? <- boolean(),
              max_runs: 60
            ) do
        orders = Enum.map(Enum.with_index(values), fn {_v, i} -> rem(i * 7, 11) end)
        table = Table.new!([{"v", :number, values}, {"o", :number, orders}])
        node = %{op: "cumulative", field: "v", fn: fun}
        node = if ordered?, do: Map.put(node, :order, "o"), else: node
        whole = Table.rows!(Operations.apply!(@registry, [node], Storage.chunked(table, :one)))

        {:ok, aggregate} = Operations.aggregate(@registry, fun, Table.column(table, "v"), %{})
        assert List.last(whole)["cumulative"] === aggregate

        for size <- [1, 3, 7] do
          assert Table.rows!(Operations.apply!(@registry, [node], Storage.chunked(table, size))) ===
                   whole
        end
      end
    end

    @tag verifies: "operations-cumulative-exact"
    test "a running sum is exact, where a float fold is not" do
      values = [1.0e16, 1.0, -1.0e16, 1.0]
      assert Enum.reduce(values, 0, &(&2 + &1)) == 1.0

      sums =
        run(%{op: "cumulative", field: :v}, Enum.map(values, &%{v: &1})) |> column("cumulative")

      assert sums == [1.0e16, 1.0e16, 1.0, 2.0]
      assert Cumulative.class(checked(%{op: "cumulative", field: "v"})) == :global
    end
  end

  describe "time_parts (spec/04 §4.14)" do
    @all ~w(year quarter month iso_week weekday day day_of_year hour)

    # The parts as Erlang's :calendar and Elixir's Calendar answer them, from a wall clock.
    defp oracle(%NaiveDateTime{} = wall) do
      date = {wall.year, wall.month, wall.day}
      {_iso_year, week} = :calendar.iso_week_number(date)

      %{
        "year" => wall.year,
        "quarter" => div(wall.month + 2, 3),
        "month" => wall.month,
        "iso_week" => week,
        "weekday" => :calendar.day_of_the_week(date),
        "day" => wall.day,
        "day_of_year" =>
          :calendar.date_to_gregorian_days(date) -
            :calendar.date_to_gregorian_days({wall.year, 1, 1}) + 1,
        "hour" => wall.hour
      }
    end

    # A time of each kind, and its wall clock as UTC: a DateTime in UTC, in another zone
    # (built by its fields, no database), a NaiveDateTime and a Date.
    defp time do
      gen all(
            seconds <- integer(-62_000_000_000..250_000_000_000),
            kind <- member_of([:utc, :zoned, :naive, :date]),
            offset <- member_of([-36_000, -16_200, 0, 3600, 20_700, 46_800])
          ) do
        utc = DateTime.from_unix!(seconds)

        case kind do
          :utc ->
            {utc, DateTime.to_naive(utc)}

          :zoned ->
            local = DateTime.add(utc, offset, :second)

            zoned = %{
              local
              | time_zone: "Test/Zone",
                zone_abbr: "TZ",
                utc_offset: offset,
                std_offset: 0
            }

            {zoned, DateTime.to_naive(utc)}

          :naive ->
            {DateTime.to_naive(utc), DateTime.to_naive(utc)}

          :date ->
            date = DateTime.to_date(utc)
            {date, NaiveDateTime.new!(date, ~T[00:00:00])}
        end
      end
    end

    defp offset do
      member_of([
        {"Etc/UTC", 0},
        {"UTC", 0},
        {"+00:00", 0},
        {"+05:30", 19_800},
        {"-08:00", -28_800},
        {"+14:00", 50_400}
      ])
    end

    @tag verifies: "operations-time-parts-calendar"
    property "every part agrees with Calendar, for generated times of every kind in every zone" do
      check all(
              times <- list_of(time(), min_length: 1, max_length: 12),
              {zone, seconds} <- offset(),
              max_runs: 100
            ) do
        # Each kind reaches the step as given: a :term column keeps it, where a :time
        # column reads every one as a DateTime at the edge.
        table = Table.new!([{"t", :term, Enum.map(times, &elem(&1, 0))}])
        node = %{op: "time_parts", field: "t", parts: @all, time_zone: zone}
        out = Table.rows!(Operations.apply!(@registry, [node], table))

        for {row, {_time, utc}} <- Enum.zip(out, times) do
          assert Map.take(row, @all) == oracle(NaiveDateTime.add(utc, seconds, :second))
        end
      end
    end

    @tag verifies: "operations-time-parts-calendar"
    test "parts at the year's edges: ISO weeks of the year before and after, Monday 1" do
      rows =
        for t <- [
              ~D[2021-01-03],
              ~D[2021-01-04],
              ~D[2024-12-30],
              ~D[2026-12-31],
              ~N[2020-12-31 23:00:00]
            ],
            do: %{t: t}

      out =
        run(
          %{op: "time_parts", field: :t, parts: [:iso_week, :weekday, :day_of_year, :quarter]},
          rows
        )

      assert column(out, "iso_week") == [53, 1, 1, 53, 53]
      assert column(out, "weekday") == [7, 1, 1, 4, 4]
      assert column(out, "day_of_year") == [3, 4, 365, 365, 366]
      assert column(out, "quarter") == [1, 1, 4, 4, 4]
    end

    @tag verifies: "operations-time-parts-zone"
    test "a DateTime's parts are its instant's in time_zone, UTC by default, nil of none" do
      rows = [%{t: ~U[2026-03-31 23:30:00Z]}, %{t: nil}, %{u: 1}]
      parts = [:day, :month, :quarter, :hour]

      assert run(%{op: "time_parts", field: :t, parts: parts}, rows)
             |> Enum.map(&Map.take(&1, ~w(day month quarter hour))) ==
               [
                 %{"day" => 31, "month" => 3, "quarter" => 1, "hour" => 23},
                 %{"day" => nil, "month" => nil, "quarter" => nil, "hour" => nil},
                 %{"day" => nil, "month" => nil, "quarter" => nil, "hour" => nil}
               ]

      [east | _] = run(%{op: "time_parts", field: :t, parts: parts, time_zone: "+01:00"}, rows)

      assert Map.take(east, ~w(day month quarter hour)) == %{
               "day" => 1,
               "month" => 4,
               "quarter" => 2,
               "hour" => 0
             }

      # A zone the host's database lacks (the default database holds UTC alone) is a fault.
      assert Ops.transform(rows, "time_parts", %{
               field: "t",
               parts: ["day"],
               time_zone: "Europe/Paris"
             }) ==
               {:error, [{[0, "time_zone"], {:unknown, :time_zone, "Europe/Paris"}}]}

      for zone <- ["+24:00", "+1:00", "05:00", "-08:60", ""] do
        assert {:error, [{[0, "time_zone"], {:unknown, :time_zone, ^zone}}]} =
                 Ops.transform(rows, "time_parts", %{field: "t", parts: ["day"], time_zone: zone})
      end

      assert Operations.format_error({[0, "time_zone"], {:unknown, :time_zone, "Mars/Base"}}) ==
               ~s(step 1, time_zone: time_zone "Mars/Base" is not available)
    end

    @tag verifies: "operations-time-parts-zone"
    test "a per-row reshape: every row and column kept, a part listed twice added once" do
      assert TimeParts.class(checked(%{op: "time_parts", field: "t", parts: ["day"]})) == :row

      table =
        Storage.chunked(
          Table.new!([
            {"t", :time, for(d <- 1..9, do: DateTime.new!(Date.new!(2026, 1, d), ~T[12:00:00]))},
            {"v", :number, Enum.to_list(1..9)}
          ]),
          4
        )

      node = checked(%{op: "time_parts", field: "t", parts: ["day", :day, "weekday"]})
      {:ok, out} = Step.run(TimeParts, node, table, %{})

      assert length(Table.chunks(out)) == 3
      assert Table.names(out) == ["t", "v", "day", "weekday"]
      assert Table.column(out, "day") == Enum.to_list(1..9)
      assert Table.column(out, "v") == Enum.to_list(1..9)

      {:ok, input} = Table.from([%{t: ~U[2026-01-01 00:00:00Z], day: "x"}])
      node = %{op: "time_parts", field: :t, parts: [:day, :hour]}
      result = Operations.apply!(@registry, [node], input)

      assert Operations.outputs(@registry, [node], Operations.columns(input)) ==
               {:ok, Operations.columns(result)}

      assert Table.rows!(result) == [%{:t => ~U[2026-01-01 00:00:00Z], "day" => 1, "hour" => 0}]
    end

    @tag verifies: "operations-time-parts-zone"
    test "a stored function calls it, and its faults are values" do
      rows = [%{t: ~U[2026-05-04 10:00:00Z]}]

      {:ok, compiled} =
        Sandbox.compile(
          ~S|fn rows -> Macaw.Data.Ops.transform!(rows, "time_parts", %{field: "t", parts: [:weekday, :iso_week]}) end|
        )

      assert Sandbox.run(compiled, [rows]) ==
               {:ok, [%{:t => ~U[2026-05-04 10:00:00Z], "weekday" => 1, "iso_week" => 19}]}

      for not_a_time <- [5, "soon", :ok, [1, 2]] do
        assert Ops.transform([%{t: not_a_time}], "time_parts", %{field: "t", parts: ["day"]}) ==
                 {:error, [{[0, "field"], {:reads, :instant}}]}
      end

      assert Operations.format_error({[0, "field"], {:reads, :instant}}) ==
               "step 1, field: reads a value that is not a time"

      for {key, value} <- [parts: [], parts: ["minute"], parts: "day", time_zone: 3] do
        assert {:error, [{[0, path], {:type, _}}]} =
                 Ops.transform(rows, "time_parts", %{
                   :field => "t",
                   :parts => ["day"],
                   key => value
                 })

        assert path == Atom.to_string(key)
      end

      assert {:error, [{[0, "parts"], :required}]} =
               Ops.transform(rows, "time_parts", %{field: "t"})
    end
  end
end

defmodule Macaw.Data.Operations.TimePartsZoneTest do
  # A named zone is read through the host's time-zone database (spec/04 §4.14). Not async:
  # the database is the runtime's, set here for one test and put back.
  use ExUnit.Case, async: false

  alias Macaw.Data.Ops

  defmodule PlusTwo do
    @moduledoc false
    # A database of one zone, "Test/PlusTwo", two hours east of UTC with no daylight time.
    @behaviour Calendar.TimeZoneDatabase
    @period %{utc_offset: 7200, std_offset: 0, zone_abbr: "P2"}

    @impl true
    def time_zone_period_from_utc_iso_days(_days, "Test/PlusTwo"), do: {:ok, @period}
    def time_zone_period_from_utc_iso_days(_days, _zone), do: {:error, :time_zone_not_found}

    @impl true
    def time_zone_periods_from_wall_datetime(_wall, "Test/PlusTwo"), do: {:ok, @period}
    def time_zone_periods_from_wall_datetime(_wall, _zone), do: {:error, :time_zone_not_found}
  end

  @tag verifies: "operations-time-parts-zone"
  test "a zone the host's database names reads each instant's wall clock there" do
    before = Calendar.get_time_zone_database()
    Calendar.put_time_zone_database(PlusTwo)
    on_exit(fn -> Calendar.put_time_zone_database(before) end)

    rows = [%{t: ~U[2026-12-31 23:00:00Z]}, %{t: ~D[2026-06-01]}]

    assert {:ok, [first, second]} =
             Ops.transform(rows, "time_parts", %{
               field: "t",
               parts: [:year, :day, :hour],
               time_zone: "Test/PlusTwo"
             })

    assert Map.take(first, ~w(year day hour)) == %{"year" => 2027, "day" => 1, "hour" => 1}
    assert Map.take(second, ~w(year day hour)) == %{"year" => 2026, "day" => 1, "hour" => 2}

    assert Ops.transform(rows, "time_parts", %{field: "t", parts: [:day], time_zone: "Test/Other"}) ==
             {:error, [{[0, "time_zone"], {:unknown, :time_zone, "Test/Other"}}]}
  end
end
