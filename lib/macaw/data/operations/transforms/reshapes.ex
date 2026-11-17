defmodule Macaw.Data.Operations.Transforms.Reshapes do
  @moduledoc false
  # What `unpack` and `explode` share (spec/04 §4.16, §4.17): the types a column they add
  # may declare, and whether a value is of one, checked over the whole input in `bind/3`
  # before any chunk is read, so packing a column never meets a value of another type.

  alias Macaw.Data.Operations.Transforms
  alias Macaw.Data.Table
  alias Macaw.Data.Window

  @types [:number, :time, :category, :text, :term]

  @doc false
  @spec types() :: [atom()]
  def types, do: @types

  @doc false
  # The first value `values_of` answers for a row of the column `name` that is not of its
  # declared type, as the fault `{:reads, kind}` (spec/04 §3.1); a reading that is no
  # `shape` (`:map` or `:list`) as `{:reads, shape}` at the field. `:ok` when every value
  # is.
  @spec check(Table.t(), Table.name() | nil, :map | :list, (term() -> [{term(), atom()}])) ::
          :ok | {:error, {String.t(), term()}}
  def check(_table, nil, _shape, _values_of), do: :ok

  def check(table, name, shape, values_of) do
    case Transforms.readings(table, name, shape) do
      :ok ->
        found =
          Enum.reduce(Table.chunks(table), :ok, fn view, held ->
            Transforms.fold_view(view, name, held, fn
              _reading, {:error, _} = fault -> fault
              nil, held -> held
              reading, held -> typed(values_of.(reading), held)
            end)
          end)

        case found do
          :ok -> :ok
          {:error, kind} -> {:error, {"types", {:reads, kind}}}
        end

      {:error, reason} ->
        {:error, {"field", reason}}
    end
  end

  defp typed([], held), do: held

  defp typed([{value, type} | rest], held) do
    if value == nil or of?(value, type), do: typed(rest, held), else: {:error, kind(type)}
  end

  defp of?(value, :number), do: is_number(value)
  defp of?(value, :time), do: Window.instant?(value)
  defp of?(_value, _type), do: true

  defp kind(:number), do: :number
  defp kind(:time), do: :instant

  @doc false
  # The value under `key` in a map, by either spelling of the key, `nil` when it has none.
  @spec at(map(), Table.name()) :: term()
  def at(map, key) do
    spelled = Transforms.spell(key)

    case map do
      %{^spelled => value} ->
        value

      _ ->
        Enum.find_value(map, fn {k, value} ->
          if is_atom(k) and Atom.to_string(k) == spelled, do: value
        end)
    end
  end
end

defmodule Macaw.Data.Operations.Transforms.Unpack do
  @moduledoc """
  `unpack` (spec/04 §4.16): a map column split into columns, one for each of `keys`, each
  row's value under the key (an atom or a string, matched by spelling) in a column named by
  `as` (the keys by default) of the type `types` declares (`term` by default). A `nil`
  reading, and a key a map lacks, read `nil`. Every row and column is kept; a reading that
  is no map is `{:reads, :map}` at `field`, and a value that is not of its declared type
  `{:reads, kind}` at `types`.
  """
  @behaviour Macaw.Data.Transform

  alias Macaw.Data.Operations.{Option, Step, Transforms}
  alias Macaw.Data.Operations.Transforms.Reshapes
  alias Macaw.Data.Table

  @impl true
  def name, do: "unpack"

  @impl true
  def options do
    [
      Transforms.field_option(),
      {"keys", %Option{type: {:list, :name, 1, 64}, required: true, doc: "the keys unpacked"}},
      {"as", %Option{type: {:list, :name}, default: nil, doc: "each key's column; its key"}},
      {"types",
       %Option{
         type: {:list, {:enum, Reshapes.types()}},
         default: nil,
         doc: "each key's column's type; term"
       }}
    ]
  end

  @impl true
  def needs, do: []

  @impl true
  def outputs(node, columns), do: Transforms.put_columns(columns, added(node))

  # Each key's column name and type, in `keys`' order.
  defp added(%{"keys" => keys, "as" => as, "types" => types}) do
    Enum.zip(as || keys, types || List.duplicate(:term, length(keys)))
  end

  @impl true
  def run(node, table, context), do: Step.answer(__MODULE__, node, table, context)

  # As many names in `as`, and types in `types`, as `keys` (spec/04 §3.1).
  @impl true
  def check(%{"keys" => keys} = node) do
    for {key, list} <- [{"as", node["as"]}, {"types", node["types"]}],
        is_list(list) and length(list) != length(keys),
        do: {key, {:length, length(keys)}}
  end

  # A per-row reshape (spec/04 §1.4): each chunk's rows kept in place, every column
  # carried, and each key's column added from the chunk's own readings.
  @impl true
  def class(_node), do: :row

  @impl true
  def reads, do: []

  @impl true
  def bind(%{"field" => field, "keys" => keys} = node, table, _context) do
    name = Transforms.name_in(Table.names(table), field)
    types = Enum.map(added(node), &elem(&1, 1))

    values_of = fn map -> Enum.zip(Enum.map(keys, &Reshapes.at(map, &1)), types) end

    case Reshapes.check(table, name, :map, values_of) do
      :ok -> %{field: name}
      fault -> fault
    end
  end

  @impl true
  # The bound context alone: a chunk's part depends not on where it sits (`:at`, `:rows`),
  # so its step key holds while other chunks come and go.
  def resolve(_node, _view, bound), do: Map.drop(bound, [:at, :rows])

  @impl true
  def chunk(%{"keys" => keys} = node, {_chunk, _first, count} = view, %{field: field}) do
    maps = Transforms.fold_view(view, field, [], &[&1 | &2])

    added =
      node
      |> added()
      |> Enum.zip(keys)
      |> Map.new(fn {{name, _type}, key} ->
        {name, Enum.reduce(maps, [], &[&1 && Reshapes.at(&1, key) | &2])}
      end)

    {:reshape, Enum.to_list(0..(count - 1)//1), added}
  end
end

defmodule Macaw.Data.Operations.Transforms.Explode do
  @moduledoc """
  `explode` (spec/04 §4.17): a list column turned into rows, one for each element of each
  row's list, in row then list order, carrying the row's other columns; the element under
  `as` (the field's own name by default, replacing the list) of the type `type` declares
  (`term` by default). A `nil` reading and an empty list yield no row. A reading that is
  no list is `{:reads, :list}` at `field`, and an element that is not of `type`
  `{:reads, kind}` at `type`.
  """
  @behaviour Macaw.Data.Transform

  alias Macaw.Data.Operations.{Option, Step, Transforms}
  alias Macaw.Data.Operations.Transforms.Reshapes
  alias Macaw.Data.Table

  @impl true
  def name, do: "explode"

  @impl true
  def options do
    [
      Transforms.field_option(),
      {"as", %Option{type: :name, default: nil, doc: "the element's column; the field's"}},
      {"type",
       %Option{type: {:enum, Reshapes.types()}, default: :term, doc: "the element's type"}}
    ]
  end

  @impl true
  def needs, do: []

  @impl true
  def outputs(%{"field" => field, "as" => as, "type" => type}, columns),
    do: Transforms.put_columns(columns, [{as || field, type}])

  @impl true
  def run(node, table, context), do: Step.answer(__MODULE__, node, table, context)

  # A per-row reshape (spec/04 §1.4): each row repeated once an element, the carried
  # columns gathered at the repeated indexes and the element's column added.
  @impl true
  def class(_node), do: :row

  @impl true
  def reads, do: []

  @impl true
  def bind(%{"field" => field, "type" => type}, table, _context) do
    name = Transforms.name_in(Table.names(table), field)

    case Reshapes.check(table, name, :list, fn list -> Enum.map(list, &{&1, type}) end) do
      :ok -> %{field: name}
      {:error, {"types", reason}} -> {:error, {"type", reason}}
      fault -> fault
    end
  end

  @impl true
  # The bound context alone: a chunk's part depends not on where it sits (`:at`, `:rows`),
  # so its step key holds while other chunks come and go.
  def resolve(_node, _view, bound), do: Map.drop(bound, [:at, :rows])

  @impl true
  def chunk(%{"field" => field, "as" => as}, view, %{field: name}) do
    {_i, indexes, elements} =
      Transforms.fold_view(view, name, {0, [], []}, fn
        nil, {i, indexes, elements} ->
          {i + 1, indexes, elements}

        list, {i, indexes, elements} ->
          Enum.reduce(list, {i + 1, indexes, elements}, fn element, {next, is, es} ->
            {next, [i | is], [element | es]}
          end)
      end)

    {:reshape, Enum.reverse(indexes), %{(as || field) => Enum.reverse(elements)}}
  end
end
