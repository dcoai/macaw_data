defmodule Macaw.Data.Operations.Transforms.TimeParts do
  @moduledoc """
  `time_parts` (spec/04 §4.14): the named `parts` of each reading of the time `field`, each
  a new column of that name: `year`, `quarter`, `month`, `iso_week`, `week` (the week of
  the year, weeks starting on `week_start`, the week holding January 1 the first),
  `weekday` (`1` the `week_start` day, Monday by default, so ISO's), `day`, `day_of_year`
  and `hour`. Every kind of time is read as the instant
  `Macaw.Data.Source.Order.instant/1` places it (a `NaiveDateTime` its wall clock as UTC,
  a `Date` at its midnight), and its parts are its wall clock in `time_zone`: UTC by
  default, a fixed offset `"+HH:MM"` or `"-HH:MM"`, or a zone the host's time-zone
  database names. No clock is read. A `nil` reading's parts are `nil`.
  """
  @behaviour Macaw.Data.Transform

  alias Macaw.Data.Operations.{Option, Step, Transforms}
  alias Macaw.Data.Source.Order
  alias Macaw.Data.Table

  @parts [:year, :quarter, :month, :iso_week, :week, :weekday, :day, :day_of_year, :hour]
  @weekdays [:monday, :tuesday, :wednesday, :thursday, :friday, :saturday, :sunday]
  @epoch ~N[1970-01-01 00:00:00]

  @impl true
  def name, do: "time_parts"

  @impl true
  def options do
    [
      {"field", %Option{type: :field, required: true, doc: "the time column"}},
      {"parts", %Option{type: {:list, {:enum, @parts}, 1, 9}, required: true, doc: "the parts"}},
      {"time_zone",
       %Option{type: :name, default: "Etc/UTC", doc: "the zone the parts are read in"}},
      {"week_start",
       %Option{
         type: {:enum, @weekdays},
         default: :monday,
         doc: "the first day of a week and weekday 1"
       }}
    ]
  end

  @impl true
  def needs, do: []

  @impl true
  def outputs(%{"parts" => parts}, columns),
    do:
      Transforms.put_columns(
        columns,
        for(part <- Enum.uniq(parts), do: {Atom.to_string(part), :number})
      )

  @impl true
  def run(node, table, context), do: Step.answer(__MODULE__, node, table, context)

  # A per-row reshape (spec/04 §1.4): each chunk's rows kept in place, every column
  # carried, and the parts added from the chunk's own readings.
  @impl true
  def class(_node), do: :row

  @impl true
  def reads, do: []

  @impl true
  def bind(%{"field" => field, "time_zone" => time_zone}, table, _context) do
    name = Transforms.name_in(Table.names(table), field)

    with {:field, :ok} <- {:field, Transforms.readings(table, name, :instant)},
         {:ok, zone} <- zone(Transforms.spell(time_zone)) do
      %{field: name, zone: zone}
    else
      {:field, {:error, reason}} -> {:error, {"field", reason}}
      :error -> {:error, {"time_zone", {:unknown, :time_zone, Transforms.spell(time_zone)}}}
    end
  end

  # The zone as the step reads it: UTC, a fixed offset in seconds, or a zone the host's
  # time-zone database shifts an instant into; `:error` for any other.
  defp zone(utc) when utc in ["Etc/UTC", "UTC", "Z"], do: {:ok, {:offset, 0}}

  defp zone(<<sign, h1, h2, ?:, m1, m2>>)
       when sign in [?+, ?-] and h1 in ?0..?2 and h2 in ?0..?9 and m1 in ?0..?5 and m2 in ?0..?9 do
    hours = (h1 - ?0) * 10 + (h2 - ?0)
    seconds = hours * 3600 + ((m1 - ?0) * 10 + (m2 - ?0)) * 60

    cond do
      hours > 23 -> :error
      sign == ?- -> {:ok, {:offset, -seconds}}
      true -> {:ok, {:offset, seconds}}
    end
  end

  defp zone(name) do
    case DateTime.shift_zone(~U[2000-01-01 00:00:00Z], name) do
      {:ok, _shifted} -> {:ok, {:named, name}}
      {:error, _reason} -> :error
    end
  end

  @impl true
  # The bound context alone: a chunk's part depends not on where it sits (`:at`, `:rows`),
  # so its step key holds while other chunks come and go.
  def resolve(_node, _view, bound), do: Map.drop(bound, [:at, :rows])

  @impl true
  def chunk(%{"parts" => parts} = node, {_chunk, _first, count} = view, %{
        field: field,
        zone: zone
      }) do
    parts = Enum.uniq(parts)
    walls = view |> Transforms.view_values(field) |> Enum.map(&wall(&1, zone))
    start = Enum.find_index(@weekdays, &(&1 == node["week_start"])) + 1

    added =
      Map.new(parts, fn part ->
        {Atom.to_string(part), Enum.map(walls, &(&1 && part(part, &1, start)))}
      end)

    {:reshape, Enum.to_list(0..(count - 1)//1), added}
  end

  # A reading's wall clock in the zone, from its instant; `nil` for no reading, and for an
  # instant the host's database cannot shift.
  defp wall(reading, zone) do
    case Order.instant(reading) do
      nil -> nil
      instant -> shifted(NaiveDateTime.add(@epoch, instant, :microsecond), zone)
    end
  end

  defp shifted(utc, {:offset, seconds}), do: NaiveDateTime.add(utc, seconds, :second)

  defp shifted(utc, {:named, name}) do
    with {:ok, at} <- DateTime.from_naive(utc, "Etc/UTC"),
         {:ok, local} <- DateTime.shift_zone(at, name) do
      DateTime.to_naive(local)
    else
      _unshifted -> nil
    end
  end

  # A part of the wall clock, `start` the ISO weekday a week starts on (Monday `1`).
  defp part(:year, wall, _start), do: wall.year
  defp part(:quarter, wall, _start), do: div(wall.month - 1, 3) + 1
  defp part(:month, wall, _start), do: wall.month
  defp part(:day, wall, _start), do: wall.day
  defp part(:hour, wall, _start), do: wall.hour
  defp part(:weekday, wall, start), do: from(Date.day_of_week(wall), start) + 1
  defp part(:day_of_year, wall, _start), do: Date.day_of_year(wall)

  # The week of the year: weeks start on `start`, and the one holding January 1 is the
  # first, however few of its days are the year's.
  defp part(:week, wall, start) do
    january = Date.new!(wall.year, 1, 1)
    div(Date.day_of_year(wall) - 1 + from(Date.day_of_week(january), start), 7) + 1
  end

  # The ISO week holds its Thursday: the week's number is the Thursday's week of its year.
  defp part(:iso_week, wall, _start) do
    date = NaiveDateTime.to_date(wall)
    thursday = Date.add(date, 4 - Date.day_of_week(date))
    div(Date.day_of_year(thursday) - 1, 7) + 1
  end

  # The days from the week's start to an ISO weekday, `0` to `6`.
  defp from(weekday, start), do: rem(weekday - start + 7, 7)
end
