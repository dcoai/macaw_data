defmodule Macaw.Data.Operations.Transforms.Bucket do
  @moduledoc """
  `bucket` (spec/04 §4.18): each reading of the time `field` in a time bucket of `every`,
  the bucket's start added as the time column `as` (`"bucket"`), so `aggregate(by:
  "bucket")` groups by it: a candle's interval. `every` is a span of time, a number of
  seconds, `"<n><unit>"` (`"15m"`, `"1h"`, `"1d"`) or a duration, and the buckets are laid
  end to end from the Unix epoch in UTC: a reading's bucket starts at its instant's
  greatest multiple of `every` not after it. Every kind of time is read as the instant
  `Macaw.Data.Source.Order.instant/1` places it; a `nil` reading's bucket is `nil`, and a
  reading that is no time is `{:reads, :instant}` at `field`.

  A UTC column is bucketed where it lies, its microseconds matched from its buffer and the
  starts written as a packed UTC column, no time decoded.
  """
  @behaviour Macaw.Data.Transform

  alias Macaw.Data.Operations.{Option, Step, Transforms}
  alias Macaw.Data.Source.Order
  alias Macaw.Data.Table
  alias Macaw.Data.Table.{Bitmap, Chunk}

  # The longest span, in seconds: about 31,700 years.
  @longest 1.0e12

  @impl true
  def name, do: "bucket"

  @impl true
  def options do
    [
      Transforms.field_option(),
      {"every", %Option{type: :interval, required: true, doc: "the bucket's span"}},
      {"as", %Option{type: :name, default: "bucket", doc: "the bucket start's column"}}
    ]
  end

  @impl true
  def needs, do: []

  @impl true
  def outputs(%{"as" => as}, columns), do: Transforms.put_columns(columns, [{as, :time}])

  @impl true
  def run(node, table, context), do: Step.answer(__MODULE__, node, table, context)

  # A span of a whole microsecond at least, a bucket's start being a microsecond's
  # instant, and of 10^12 seconds at most, so every start of a time's instant is an
  # instant the packed column holds (spec/04 §3.1, §4.18).
  @impl true
  def check(%{"every" => every}) do
    if every >= 5.0e-7 and every <= @longest, do: [], else: [{"every", {:type, :interval}}]
  end

  # A per-row reshape (spec/04 §1.4): each chunk's rows kept in place, every column
  # carried, and the bucket's start added from the chunk's own readings.
  @impl true
  def class(_node), do: :row

  @impl true
  def reads, do: []

  @impl true
  def bind(%{"field" => field}, table, _context) do
    name = Transforms.name_in(Table.names(table), field)

    case Transforms.readings(table, name, :instant) do
      :ok -> %{field: name}
      {:error, reason} -> {:error, {"field", reason}}
    end
  end

  @impl true
  # The bound context alone: a chunk's part depends not on where it sits (`:at`, `:rows`),
  # so its step key holds while other chunks come and go.
  def resolve(_node, _view, bound), do: Map.drop(bound, [:at, :rows])

  @impl true
  def chunk(%{"every" => every, "as" => as}, {_chunk, _first, count} = view, %{field: field}) do
    span = round(every * 1_000_000)
    precision = if rem(span, 1_000_000) == 0, do: 0, else: 6
    {:reshape, Enum.to_list(0..(count - 1)//1), %{as => starts(view, field, span, precision)}}
  end

  # The buckets' starts as a packed UTC column: a UTC column's microseconds read from its
  # buffer, any other column's readings placed as instants.
  defp starts({_chunk, _first, count}, nil, _span, precision),
    do: {:utc, :binary.copy(<<0::64>>, count), :binary.copy(<<0>>, div(count + 7, 8)), precision}

  defp starts({chunk, first, count} = view, field, span, precision) do
    case Chunk.packed(chunk, field) do
      {:utc, us, validity, _p} ->
        data = binary_part(us, first * 8, count * 8)

        starts =
          for <<at::signed-little-64 <- data>>,
            into: <<>>,
            do: <<Integer.floor_div(at, span) * span::signed-little-64>>

        {:utc, starts, Bitmap.slice(validity, first, count), precision}

      _other ->
        {data, instants} =
          Transforms.fold_view(view, field, {<<>>, []}, fn reading, {data, instants} ->
            case Order.instant(reading) do
              nil ->
                {<<data::binary, 0::64>>, [nil | instants]}

              at ->
                start = Integer.floor_div(at, span) * span
                {<<data::binary, start::signed-little-64>>, [start | instants]}
            end
          end)

        {:utc, data, Bitmap.validity(Enum.reverse(instants)), precision}
    end
  end
end
