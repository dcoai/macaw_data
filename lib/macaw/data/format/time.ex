defmodule Macaw.Data.Format.Time do
  @moduledoc """
  A time's format (spec/05 §5): a strftime pattern read once into data, written by
  `Macaw.Data.Format.time/2`.

  The pattern is compiled when the format is made, into its parts: each run of text
  between directives as one binary, and each directive as an atom, or a tuple carrying
  the locale's names it writes. Writing a value walks the parts, so a value never reads
  the pattern again (#335). A `%` before a character that is no directive is text, as is
  a `%` that ends the pattern.

      iex> {:ok, format} = Macaw.Data.Format.parse_time("%H:%M:%S.%L %Z")
      iex> format.parts
      [:H, ":", :M, ":", :S, ".", :L, " ", :Z]

  The directives `Calendar.strftime/3` has are written as it writes them, given the
  locale's names, byte for byte; `%L`, `%U`, `%w`, `%Z`, `%z` and `%p` as visualize does.
  """

  alias Macaw.Data.Format.Locale

  @enforce_keys [:pattern]
  defstruct pattern: nil, parts: [], locale: %Locale{}

  @typedoc """
  A part of the compiled pattern: its text, a directive, or a directive with the
  locale's names it writes (weekdays from Sunday, months from January, the two periods).
  """
  @type part ::
          String.t()
          | :Y
          | :y
          | :m
          | :d
          | :e
          | :j
          | :H
          | :I
          | :M
          | :S
          | :L
          | :U
          | :w
          | :Z
          | :z
          | {:a | :A | :b | :B, tuple()}
          | {:p, String.t(), String.t()}

  @type t :: %__MODULE__{pattern: String.t(), parts: [part()], locale: Locale.t()}

  @plain %{
    ?Y => :Y,
    ?y => :y,
    ?m => :m,
    ?d => :d,
    ?e => :e,
    ?j => :j,
    ?H => :H,
    ?I => :I,
    ?M => :M,
    ?S => :S,
    ?L => :L,
    ?U => :U,
    ?w => :w,
    ?Z => :Z,
    ?z => :z
  }
  @names %{
    ?a => {:a, :short_days},
    ?A => {:A, :days},
    ?b => {:b, :short_months},
    ?B => {:B, :months}
  }

  @doc false
  @spec read(String.t(), Locale.t()) :: t()
  def read(pattern, locale),
    do: %__MODULE__{pattern: pattern, parts: compile(pattern, locale), locale: locale}

  # -- compiling -----------------------------------------------------------------------

  # The pattern's tokens, with each run of text joined into one binary.
  defp compile(pattern, locale) do
    pattern
    |> tokens(locale, [])
    |> Enum.chunk_by(&is_integer/1)
    |> Enum.flat_map(fn
      [byte | _] = run when is_integer(byte) -> [:erlang.list_to_binary(run)]
      directives -> directives
    end)
  end

  # Text is kept as its bytes, each directive as one part.
  defp tokens("", _locale, acc), do: Enum.reverse(acc)

  defp tokens(<<?%, c, rest::binary>>, locale, acc) when is_map_key(@plain, c),
    do: tokens(rest, locale, [Map.fetch!(@plain, c) | acc])

  defp tokens(<<?%, c, rest::binary>>, locale, acc) when is_map_key(@names, c) do
    {directive, field} = Map.fetch!(@names, c)
    tokens(rest, locale, [{directive, locale |> Map.fetch!(field) |> List.to_tuple()} | acc])
  end

  defp tokens(<<?%, ?p, rest::binary>>, %Locale{periods: [am, pm]} = locale, acc),
    do: tokens(rest, locale, [{:p, am, pm} | acc])

  defp tokens(<<?%, ?%, rest::binary>>, locale, acc), do: tokens(rest, locale, [?% | acc])

  # A `%` before anything else, or at the end, is text.
  defp tokens(<<?%, rest::binary>>, locale, acc), do: tokens(rest, locale, [?% | acc])
  defp tokens(<<c, rest::binary>>, locale, acc), do: tokens(rest, locale, [c | acc])

  # -- writing -------------------------------------------------------------------------

  @doc false
  @spec write(t(), term()) :: String.t()
  def write(%__MODULE__{} = format, value) do
    case fields(value) do
      {:ok, time} -> format.parts |> parts(time) |> IO.iodata_to_binary()
      :error -> format.locale.nan
    end
  end

  # What a time is written by, for each kind: a `DateTime` and a `NaiveDateTime` as they
  # are, a `Date` at midnight, integer Unix microseconds as UTC.
  @day 86_400_000_000
  # 0000-01-01 and 9999-12-31 23:59:59.999999 in Unix microseconds, and the Unix epoch's
  # day in `:calendar`'s count from year 0.
  @year_zero -62_167_219_200_000_000
  @last_unix 253_402_300_799_999_999
  @epoch_days 719_528

  defp fields(%DateTime{} = time), do: {:ok, time}
  defp fields(%NaiveDateTime{} = time), do: {:ok, time}

  defp fields(%Date{} = date),
    do: {:ok, Map.merge(date, %{hour: 0, minute: 0, second: 0, microsecond: {0, 0}})}

  # From year 0 to 9999, the fields of the UTC `DateTime` `DateTime.from_unix/2` makes,
  # read by Erlang's day count; before year 0, by `DateTime.from_unix/2` itself.
  defp fields(microseconds) when microseconds in @year_zero..@last_unix//1 do
    days = Integer.floor_div(microseconds, @day)
    of_day = microseconds - days * @day
    {year, month, day} = :calendar.gregorian_days_to_date(days + @epoch_days)
    second = div(of_day, 1_000_000)

    {:ok,
     %DateTime{
       year: year,
       month: month,
       day: day,
       hour: div(second, 3600),
       minute: rem(div(second, 60), 60),
       second: rem(second, 60),
       microsecond: {rem(of_day, 1_000_000), 6},
       time_zone: "Etc/UTC",
       zone_abbr: "UTC",
       utc_offset: 0,
       std_offset: 0
     }}
  end

  defp fields(microseconds) when is_integer(microseconds) do
    case DateTime.from_unix(microseconds, :microsecond) do
      {:ok, time} -> {:ok, time}
      {:error, _reason} -> :error
    end
  end

  defp fields(_value), do: :error

  defp parts([], _time), do: []
  defp parts([text | rest], time) when is_binary(text), do: [text | parts(rest, time)]
  defp parts([part | rest], time), do: [part(part, time) | parts(rest, time)]

  # Each as `Calendar.strftime/3` writes it: its default width and padding, by bytes.
  defp part(:Y, %{year: year}) when year < 0, do: [?- | pad(Integer.to_string(-year), 4, ?0)]
  defp part(:Y, %{year: year}), do: pad(Integer.to_string(year), 4, ?0)
  defp part(:y, %{year: year}), do: two(rem(year, 100))
  defp part(:m, %{month: month}), do: two(month)
  defp part(:d, %{day: day}), do: two(day)
  defp part(:e, %{day: day}), do: pad(Integer.to_string(day), 2, ?\s)
  defp part(:j, time), do: pad(Integer.to_string(day_of_year(time)), 3, ?0)
  defp part(:H, %{hour: hour}), do: two(hour)
  defp part(:I, %{hour: hour}), do: two(rem(hour + 23, 12) + 1)
  defp part(:M, %{minute: minute}), do: two(minute)
  defp part(:S, %{second: second}), do: two(second)
  # strftime's weekday is from Monday, 1; the locale's names are from Sunday.
  defp part({day, names}, time) when day in [:a, :A], do: elem(names, sunday_weekday(time))
  defp part({_month, names}, %{month: month}), do: elem(names, month - 1)

  defp part(:L, %{microsecond: {us, _precision}}),
    do: pad(Integer.to_string(div(us, 1000)), 3, ?0)

  # strftime upper-cases its period names; the locale's are written as they are.
  defp part({:p, am, _pm}, %{hour: hour}) when hour < 12, do: am
  defp part({:p, _am, pm}, _time), do: pm

  defp part(:U, time),
    do: two(div(day_of_year(time) + 6 - sunday_weekday(time), 7))

  defp part(:w, time), do: Integer.to_string(sunday_weekday(time))
  defp part(:Z, %DateTime{zone_abbr: abbr}), do: abbr
  defp part(:z, %DateTime{} = time), do: offset(time.utc_offset + time.std_offset)
  defp part(zone, _time) when zone in [:Z, :z], do: ""

  defp day_of_year(%{calendar: calendar, year: y, month: m, day: d}),
    do: calendar.day_of_year(y, m, d)

  # Sunday is 0, as in strftime.
  defp sunday_weekday(%{calendar: calendar, year: y, month: m, day: d}) do
    {day, _first, _last} = calendar.day_of_week(y, m, d, :sunday)
    day - 1
  end

  defp offset(seconds) do
    sign = if seconds < 0, do: ?-, else: ?+
    minutes = div(abs(seconds), 60)
    [sign, two(div(minutes, 60)), two(rem(minutes, 60))]
  end

  # Two digits at least, from a table for the common 0 to 99.
  @two List.to_tuple(for n <- 0..99, do: n |> Integer.to_string() |> String.pad_leading(2, "0"))
  defp two(n) when n in 0..99, do: elem(@two, n)
  defp two(n), do: pad(Integer.to_string(n), 2, ?0)

  # strftime's padding: to a width in bytes.
  defp pad(string, width, _with) when byte_size(string) >= width, do: string
  defp pad(string, width, with), do: [:binary.copy(<<with>>, width - byte_size(string)), string]
end
