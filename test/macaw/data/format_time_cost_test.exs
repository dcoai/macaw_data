defmodule Macaw.Data.FormatTimeCostTest do
  @moduledoc """
  A time's pattern is compiled once (spec/05 §5, #335): what a value writes is what
  `Calendar.strftime/3` writes, and writing it walks the compiled parts, never the
  pattern.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Macaw.Data.Format
  alias Macaw.Data.Format.Locale
  alias Macaw.Data.Test.Work

  # Reductions for writing 1,000 times by `%Y-%m-%d %H:%M`: measured 48,007 for UTC
  # `DateTime`s and 52,007 for integer microseconds in #335, against 89,745 and 127,745
  # when each value handed the pattern to `Calendar.strftime/3`.
  @budgets %{datetime: 56_000, microseconds: 60_000}

  # The directives strftime has, each with the pattern strftime writes it by.
  @strftime %{
    "%Y" => "%Y",
    "%y" => "%y",
    "%m" => "%m",
    "%d" => "%d",
    "%e" => "%_d",
    "%j" => "%j",
    "%H" => "%H",
    "%I" => "%I",
    "%M" => "%M",
    "%S" => "%S",
    "%a" => "%a",
    "%A" => "%A",
    "%b" => "%b",
    "%B" => "%B",
    "%%" => "%%"
  }
  @own ~w(%L %p %U %w %Z %z)

  defp locales do
    [
      Locale.english(),
      Locale.new!(
        periods: ["vorm.", "nachm."],
        days: ~w(Sonntag Montag Dienstag Mittwoch Donnerstag Freitag Samstag),
        short_days: ~w(So. Mo. Di. Mi. Do. Fr. Sa.),
        months:
          ~w(Januar Februar März April Mai Juni Juli August September Oktober November Dezember),
        short_months: ~w(Jän. Feb. März Apr. Mai Juni Juli Aug. Sep. Okt. Nov. Dez.)
      ),
      Locale.new!(
        periods: ["午前", "午後"],
        days: ~w(日曜日 月曜日 火曜日 水曜日 木曜日 金曜日 土曜日),
        short_days: ~w(日 月 火 水 木 金 土),
        months: Enum.map(1..12, &"#{&1}月"),
        short_months: Enum.map(1..12, &"#{&1}")
      )
    ]
  end

  # A pattern's tokens: strftime's directives, this module's, text with no `%`, and a `%`
  # before a character that is no directive.
  defp token do
    one_of([
      member_of(Map.keys(@strftime)),
      member_of(@own),
      string(:printable, max_length: 4) |> map(&String.replace(&1, "%", "")),
      member_of(["%q", "%-", "%_", "%0", "%4", "%é", "% "])
    ])
  end

  defp zone do
    one_of([
      constant({"Etc/UTC", "UTC", 0, 0}),
      tuple({
        constant("Test/Zone"),
        member_of(~w(EST EDT CET CEST IST +0530 X)),
        integer(-50_400..50_400),
        member_of([0, 1800, 3600])
      })
    ])
  end

  defp time do
    gen all(
          year <- integer(-9999..9999),
          month <- integer(1..12),
          day <- integer(1..Calendar.ISO.days_in_month(year, month)),
          hour <- integer(0..23),
          minute <- integer(0..59),
          second <- integer(0..59),
          us <- integer(0..999_999),
          precision <- integer(0..6),
          {name, abbr, utc, std} <- zone(),
          kind <- member_of([:datetime, :naive, :date, :microseconds])
        ) do
      naive = NaiveDateTime.new!(year, month, day, hour, minute, second, {us, precision})

      case kind do
        :naive ->
          naive

        :date ->
          NaiveDateTime.to_date(naive)

        :microseconds ->
          naive |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:microsecond)

        :datetime ->
          %DateTime{
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second,
            microsecond: {us, precision},
            time_zone: name,
            zone_abbr: abbr,
            utc_offset: utc,
            std_offset: std
          }
      end
    end
  end

  # What strftime reads for a value: a `Date` at midnight, an integer as UTC.
  defp reference_time(%Date{} = date), do: NaiveDateTime.new!(date, ~T[00:00:00])
  defp reference_time(us) when is_integer(us), do: DateTime.from_unix!(us, :microsecond)
  defp reference_time(time), do: time

  # Each token as strftime writes it, given the locale's names, or as visualize writes the
  # directives strftime lacks; text as it stands, and a stray `%` as text.
  defp reference(token, time, locale) when is_map_key(@strftime, token),
    do: Calendar.strftime(time, Map.fetch!(@strftime, token), names(locale))

  defp reference("%L", %{microsecond: {us, _}}, _locale),
    do: us |> div(1000) |> Integer.to_string() |> String.pad_leading(3, "0")

  defp reference("%p", %{hour: hour}, locale), do: Enum.at(locale.periods, div(hour, 12))

  defp reference("%U", time, _locale) do
    sunday = rem(Date.day_of_week(time), 7)

    div(Date.day_of_year(time) + 6 - sunday, 7)
    |> Integer.to_string()
    |> String.pad_leading(2, "0")
  end

  defp reference("%w", time, _locale), do: Integer.to_string(rem(Date.day_of_week(time), 7))
  defp reference("%Z", %DateTime{zone_abbr: abbr}, _locale), do: abbr
  defp reference("%z", %DateTime{} = time, _locale), do: Calendar.strftime(time, "%z")
  defp reference(zone, _time, _locale) when zone in ["%Z", "%z"], do: ""
  defp reference(text, _time, _locale), do: text

  defp names(locale) do
    [
      day_of_week_names: &Enum.at(locale.days, rem(&1, 7)),
      abbreviated_day_of_week_names: &Enum.at(locale.short_days, rem(&1, 7)),
      month_names: &Enum.at(locale.months, &1 - 1),
      abbreviated_month_names: &Enum.at(locale.short_months, &1 - 1),
      am_pm_names: &Enum.at(locale.periods, if(&1 == :am, do: 0, else: 1))
    ]
  end

  @tag verifies: "format-time-identical"
  property "a compiled pattern writes what Calendar.strftime writes" do
    locales = locales()

    check all(
            tokens <- list_of(token(), max_length: 12),
            trailing <- member_of(["", "%"]),
            values <- list_of(time(), min_length: 1, max_length: 6),
            max_runs: 400
          ) do
      pattern = Enum.join(tokens) <> trailing

      for locale <- locales, value <- values do
        time = reference_time(value)
        expected = Enum.map_join(tokens ++ [trailing], &reference(&1, time, locale))

        assert Format.time(Format.parse_time!(pattern, locale: locale), value) == expected,
               "#{inspect(pattern)} of #{inspect(value)}"
      end
    end
  end

  @tag verifies: "format-time-identical"
  test "an integer at either end of a DateTime's range, and either side of year 0" do
    format = Format.parse_time!("%Y-%m-%d %H:%M:%S.%L %j %U %w %Z%z")

    for us <- [
          -377_705_116_800_000_000,
          -62_167_219_200_000_001,
          -62_167_219_200_000_000,
          -86_400_000_001,
          -1,
          0,
          253_402_300_799_999_999
        ] do
      time = DateTime.from_unix!(us, :microsecond)
      assert Format.time(format, us) == Format.time(format, time), inspect(us)
    end

    assert Format.time(format, -377_705_116_800_000_001) == "NaN"
    assert Format.time(format, 253_402_300_800_000_000) == "NaN"
  end

  @tag verifies: "format-time-cost"
  test "1,000 times by %Y-%m-%d %H:%M cost at most their budget" do
    :rand.seed(:exsss, {3, 3, 5})
    base = DateTime.to_unix(~U[2026-01-01 00:00:00Z], :microsecond)
    microseconds = for _ <- 1..1000, do: base + :rand.uniform(30_000_000_000_000)
    values = %{datetime: Enum.map(microseconds, &DateTime.from_unix!(&1, :microsecond))}
    values = Map.put(values, :microseconds, microseconds)
    format = Format.parse_time!("%Y-%m-%d %H:%M")

    counts =
      for {kind, budget} <- @budgets do
        list = Map.fetch!(values, kind)
        {work, :ok} = Work.reductions(fn -> Enum.each(list, &Format.time(format, &1)) end)
        {kind, work, budget}
      end

    assert Enum.filter(counts, fn {_k, work, budget} -> work > budget end) == [], inspect(counts)
  end

  @tag verifies: "format-time-cost"
  test "a pattern's text costs the same whatever its length" do
    times = for d <- 1..200, do: DateTime.add(~U[2026-01-01 00:00:00Z], d * 86_399, :second)
    short = Format.parse_time!("%Y-%m-%d %H:%M")
    long = Format.parse_time!("%Y year, month -- %m of the year, day %d at %H hours and :%M")

    [{short_work, :ok}, {long_work, :ok}] =
      for format <- [short, long],
          do: Work.reductions(fn -> Enum.each(times, &Format.time(format, &1)) end)

    assert long_work == short_work
  end
end
