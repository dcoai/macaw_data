defmodule Macaw.Data.Operations.Transforms do
  @moduledoc """
  The table operations of `macaw_data`'s package (spec/04 §4), each a transform
  (`Macaw.Data.Transform`) ported from visualize's `Chart.Transform.Data`, and what they
  share: finding a column by either spelling of its name, reading a chunk's view of one,
  a reading as seconds, and a per-row selection. Each is a column-native step
  (`Macaw.Data.Operations.Step`, spec/04 §1.4); none reads rows.

  | Op | Options (`*` required) |
  |---|---|
  | `filter` | `field*`, `test`, `value` |
  | `take` | `n*`, `side` |
  | `window` | `field*`, `from`, `to`, `latest` |
  | `lttb` | `fields*`, `n*` |
  | `m4` | `fields*`, `width*` |
  | `sort` | `field*`, `order` |
  | `fold` | `fields*`, `as` |
  | `stack` | `fields*`, `order`, `offset` |
  | `bin` | `field*`, `thresholds`, `as`, `fn` |
  | `aggregate` | `field` or `fields`, `fn*` (one or a list), `by`, `as` |
  | `sum` | `field*`, `by`, `as` |
  | `spectrum` | `field*`, `time`, `every`, `samples`, `window`, `detrend`, `as` |
  | `density` | `field*`, `by`, `extent`, `n`, `kernel`, `bandwidth`, `as` |
  | `cumulative` | `field*`, `fn`, `order`, `by`, `as`, `before` |
  | `time_parts` | `field*`, `parts*`, `time_zone`, `week_start` |
  | `outliers` | `field*`, `by`, `whisker` |
  | `unpack` | `field*`, `keys*`, `as`, `types` |
  | `explode` | `field*`, `as`, `type` |
  | `bucket` | `field*`, `every*`, `as` |
  """

  alias Macaw.Data.{Table, Window}
  alias Macaw.Data.Table.{Bitmap, Chunk, Column}

  # The largest float: an integer past it has no float.
  @largest 1.7976931348623157e308
  alias Macaw.Data.Operations.Option

  @doc "The modules of the table operations, in spec/04 §4's order."
  @spec all() :: [module()]
  def all do
    [
      __MODULE__.Filter,
      __MODULE__.Take,
      __MODULE__.Window,
      __MODULE__.Lttb,
      __MODULE__.M4,
      __MODULE__.Sort,
      __MODULE__.Fold,
      __MODULE__.Stack,
      __MODULE__.Bin,
      __MODULE__.Aggregate,
      __MODULE__.Sum,
      __MODULE__.Spectrum,
      __MODULE__.Density,
      __MODULE__.Cumulative,
      __MODULE__.TimeParts,
      __MODULE__.Outliers,
      __MODULE__.Unpack,
      __MODULE__.Explode,
      __MODULE__.Bucket
    ]
  end

  @doc false
  # Columns with `added` put last, any column spelling an added name dropped first.
  @spec put_columns(Macaw.Data.Transform.columns(), Macaw.Data.Transform.columns()) ::
          Macaw.Data.Transform.columns()
  def put_columns(columns, added) do
    names = MapSet.new(added, fn {name, _type} -> spell(name) end)
    Enum.reject(columns, fn {name, _type} -> MapSet.member?(names, spell(name)) end) ++ added
  end

  @doc false
  # The type of the column spelled `name`, `:term` when there is none.
  @spec type_of(Macaw.Data.Transform.columns(), Table.name()) :: Table.type()
  def type_of(columns, name) do
    Enum.find_value(columns, :term, fn {column, type} ->
      if spell(column) == spell(name), do: type
    end)
  end

  @doc false
  # The name among `names` that spells `field`, `nil` when none does.
  @spec name_in([Table.name()], Table.name()) :: Table.name() | nil
  def name_in(names, field), do: Enum.find(names, &(spell(&1) == spell(field)))

  @doc false
  # The values of the column named `name` in a chunk's view, all `nil` for no column.
  @spec view_values(Table.view(), Table.name() | nil) :: [term()]
  def view_values({_chunk, _first, count}, nil), do: List.duplicate(nil, count)

  def view_values({chunk, first, count}, name),
    do: Macaw.Data.Table.Chunk.values(chunk, name, first, count)

  @doc false
  # `fun.(value, acc)` over the values of the column named `name` in a chunk's view, in
  # row order, `nil` where a value is missing and throughout for no column: read where
  # they lie, by matching the chunk's buffers, and no list built (spec/04 §1.4,
  # macaw_data#319). The step that computes over a column reads it so; `view_values/2` is
  # for the one whose part is the values themselves.
  @spec fold_view(Table.view(), Table.name() | nil, acc, (term(), acc -> acc)) :: acc
        when acc: term()
  def fold_view({_chunk, _first, count}, nil, acc, fun), do: nils(count, acc, fun)

  def fold_view({chunk, first, count}, name, acc, fun),
    do: Column.Read.fold(Chunk.packed(chunk, name), first, count, acc, fun)

  defp nils(0, acc, _fun), do: acc
  defp nils(n, acc, fun), do: nils(n - 1, fun.(nil, acc), fun)

  @doc false
  # A per-row selection of a view of `count` rows from the indexes kept (spec/04 §1.4).
  @spec selection([non_neg_integer()], non_neg_integer()) ::
          Macaw.Data.Operations.Step.selection()
  def selection([], _count), do: :none
  def selection(kept, count) when length(kept) == count, do: :all
  def selection(kept, _count), do: {:rows, kept}

  @doc false
  # Numbers, or `nil`s, written as one packed float64 column (`Column.written/4`), each a
  # float of its value: `{:ok, column}`, or `{:error, :overflow}` for an integer past a
  # float's range, which no float holds (spec/04 §5).
  @spec floats([number() | nil]) :: {:ok, Column.t()} | {:error, :overflow}
  def floats(values) do
    if Enum.all?(values, &(&1 == nil or is_float(&1) or abs(&1) <= @largest)),
      do: {:ok, {:float64, float_data(values, <<>>), Bitmap.validity(values)}},
      else: {:error, :overflow}
  end

  defp float_data([nil | rest], acc), do: float_data(rest, <<acc::binary, 0.0::float-little-64>>)

  defp float_data([v | rest], acc),
    do: float_data(rest, <<acc::binary, v / 1::float-little-64>>)

  defp float_data([], acc), do: acc

  @doc false
  @spec spell(Table.name()) :: String.t()
  def spell(name) when is_atom(name), do: Atom.to_string(name)
  def spell(name), do: name

  @doc false
  # A reading as seconds from the epoch (spec/04 §4.3): an instant by its time, an ISO
  # 8601 string as `Table.temporal?/1` reads one, a number as it is; else ArgumentError
  # naming the step and the field.
  @spec seconds!(term(), Table.name(), String.t()) :: number()
  def seconds!(%DateTime{} = at, _field, _op), do: DateTime.to_unix(at, :microsecond) / 1_000_000

  def seconds!(%NaiveDateTime{} = at, _field, _op),
    do: NaiveDateTime.diff(at, ~N[1970-01-01 00:00:00], :microsecond) / 1_000_000

  def seconds!(%Date{} = at, _field, _op), do: Date.diff(at, ~D[1970-01-01]) * 86_400.0
  def seconds!(n, _field, _op) when is_number(n), do: n

  def seconds!(string, field, op) when is_binary(string) do
    parsed =
      with :error <- iso(DateTime.from_iso8601(string)),
           :error <- iso(NaiveDateTime.from_iso8601(string)),
           do: iso(Date.from_iso8601(string))

    case parsed do
      {:ok, at} -> seconds!(at, field, op)
      :error -> not_a!(string, field, op, "a time")
    end
  end

  def seconds!(other, field, op), do: not_a!(other, field, op, "a time")

  defp iso({:ok, at}), do: {:ok, at}
  defp iso({:ok, at, _offset}), do: {:ok, at}
  defp iso(_error), do: :error

  @doc false
  @spec not_a!(term(), Table.name(), String.t(), String.t()) :: no_return()
  def not_a!(value, field, op, kind) do
    raise ArgumentError,
          "transform #{inspect(op)}: #{inspect(field)} reads #{inspect(value)}, which is not " <>
            "#{kind} (spec/04 §4)"
  end

  @doc false
  @spec number!(term(), Table.name(), String.t()) :: number()
  def number!(n, _field, _op) when is_number(n), do: n
  def number!(other, field, op), do: not_a!(other, field, op, "a number")

  @typedoc """
  What a step reads a column's values as (spec/04 §3.1): `:number`; `:time`, a time or a
  number as seconds (`seconds!/3`); `:positive`, a number above zero (a log scale's x);
  `:comparable`, numbers, or times of any kinds, not both; `:point`, a number or a point `[x, y]`;
  `:instant`, a time of any kind and never a number (`Macaw.Data.Source.Order.instant/1`);
  `:map`, a map that is no struct (`unpack`); `:list`, a list (`explode`); `:any`, anything.
  """
  @type reading ::
          :number | :time | :positive | :comparable | :point | :instant | :map | :list | :any

  @doc false
  # Whether every reading of the column `name` reads as `kind` (spec/04 §3.1): checked
  # once over the input, in a step's `bind/3`, before any chunk is read, so the step's
  # readers never meet another. A typed column answers by its type alone, at no cost to a
  # run; any other is read value by value. `nil` is a gap, and passes. A column the
  # table lacks reads `nil` throughout.
  @spec readings(Table.t(), Table.name() | nil, reading()) :: :ok | {:error, {:reads, reading()}}
  def readings(_table, nil, _kind), do: :ok
  def readings(_table, _name, :any), do: :ok

  def readings(%Table{} = table, name, kind) do
    if typed?(Table.column_type(table, name), kind) or read_as?(table, name, kind),
      do: :ok,
      else: {:error, {:reads, kind}}
  end

  # Whether every value of an untyped column reads as `kind`, folded over its chunks where
  # they lie: the first value that does not is held, and the rest passed over.
  defp read_as?(table, name, kind) do
    Enum.reduce(Table.chunks(table), :none, fn view, held ->
      fold_view(view, name, held, &reading(&1, &2, kind))
    end) != :refused
  end

  defp reading(_value, :refused, _kind), do: :refused
  defp reading(nil, held, _kind), do: held

  defp reading(value, :none, :comparable),
    do: if(read_as?([value], :comparable), do: {:first, value}, else: :refused)

  defp reading(value, {:first, first} = held, :comparable),
    do: if(same_kind?(value, first), do: held, else: :refused)

  defp reading(value, held, kind), do: if(read_as?([value], kind), do: held, else: :refused)

  defp typed?(:number, kind) when kind in [:number, :time, :comparable, :point], do: true
  defp typed?(:time, kind) when kind in [:time, :comparable, :instant], do: true
  defp typed?(_type, _kind), do: false

  @doc false
  # Whether every value of `values` reads as `kind`, `nil` passing (`readings/3`).
  @spec read_as?([term()], reading()) :: boolean()
  def read_as?(_values, :any), do: true

  def read_as?(values, :comparable) do
    case Enum.find(values, &(&1 != nil)) do
      nil -> true
      first -> Enum.all?(values, &(&1 == nil or same_kind?(&1, first)))
    end
  end

  def read_as?(values, kind), do: Enum.all?(values, &(&1 == nil or reads?(&1, kind)))

  defp reads?(n, :number), do: is_number(n)
  defp reads?(n, :positive), do: is_number(n) and n > 0
  defp reads?(n, :point) when is_number(n), do: true
  defp reads?([x, y], :point), do: is_number(x) and is_number(y)
  defp reads?({x, y}, :point), do: is_number(x) and is_number(y)
  defp reads?(_other, :point), do: false
  defp reads?(n, :time) when is_number(n), do: true
  defp reads?(%kind{}, :time) when kind in [DateTime, NaiveDateTime, Date], do: true

  defp reads?(string, :time) when is_binary(string),
    do:
      match?({:ok, _}, iso(DateTime.from_iso8601(string))) or
        match?({:ok, _}, iso(NaiveDateTime.from_iso8601(string))) or
        match?({:ok, _}, iso(Date.from_iso8601(string)))

  defp reads?(_other, :time), do: false
  defp reads?(at, :instant), do: Window.instant?(at)
  defp reads?(map, :map), do: is_map(map) and not is_struct(map)
  defp reads?(list, :list), do: is_list(list)

  # Numbers with numbers, times of any kinds with times: the scale `Window.compare/2`
  # orders them on (macaw_data#141).
  defp same_kind?(a, b), do: Window.comparable?(a, b)

  @doc false
  # The option every aggregate-naming step shares (spec/04 §4.9, §4.10).
  @spec field_option() :: {String.t(), Option.t()}
  def field_option,
    do: {"field", %Option{type: :field, required: true, doc: "the column read"}}
end
