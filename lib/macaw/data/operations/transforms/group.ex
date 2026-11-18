defmodule Macaw.Data.Operations.Transforms.Aggregate do
  @moduledoc """
  `aggregate` (spec/04 §4.10): one row per distinct value of `by`, in order of first
  appearance (a list of fields groups by every one, a `nil` value a group of its own),
  holding `by`'s columns and, under `as`, the named aggregate (`fn`) of the group's
  readings of `field`, `nil`s dropped; without `by`, one row of `as` alone. A pair field
  `[x, y]` reads each row as the point `[x, y]`, `x` in seconds when it is a time.

  **Several aggregates in one step:** `fn` a list, each of `field` or of its own field in
  `fields`, each under its own name in `as`, one column each beside the others in the
  group's one row (an OHLC candle's `first`, `max`, `min` and `last`). Each has its
  combining form where it has one: the step is a combine when every one has.

  **A statistic of several numbers** (`box`) is written as one float column per number
  (`q1`, `median`, `q3`, `low`, `high`, or the names `as` lists), packed directly, never
  a column of terms.

  The columns are read from the table's own storage, a packed numeric column without
  building a row list.
  """
  @behaviour Macaw.Data.Transform

  import Bitwise

  alias Macaw.Data.{Native, Operations, Table}
  alias Macaw.Data.Operations.{Aggregates, Option, Step, Transforms}
  alias Macaw.Data.Operations.Aggregates.Packed
  alias Macaw.Data.Table.{Bitmap, Chunk, Column}

  # The aggregates whose state the native exact sum by group builds.
  @exact [Aggregates.Sum, Aggregates.Mean, Aggregates.Count]

  @impl true
  def name, do: "aggregate"

  @impl true
  def options do
    [
      {"field",
       %Option{
         type: {:one_of, [:field, {:pair, :field}]},
         default: nil,
         doc: "the column, or [x, y]; every aggregate's, unless fields is given"
       }},
      {"fields",
       %Option{
         type: {:list, {:one_of, [:field, {:pair, :field}]}},
         default: nil,
         doc: "a column (or [x, y]) for each aggregate of fn, in its order"
       }},
      {"fn", %Option{type: :aggregates, required: true, doc: "the aggregate, or a list of them"}},
      {"by", %Option{type: {:one_of, [:field, {:list, :field}]}, default: nil, doc: "the group"}},
      {"as",
       %Option{
         type: {:one_of, [:name, {:list, {:one_of, [:name, {:list, :name}]}}]},
         default: nil,
         doc: "the value's column, one for each aggregate; each aggregate's names by default"
       }}
    ]
  end

  @impl true
  def needs, do: []

  @impl true
  def outputs(node, columns) do
    by_columns = for name <- by_list(node["by"]), do: {name, Transforms.type_of(columns, name)}
    by_columns ++ Enum.flat_map(measures(node), &measure_outputs(&1, columns))
  end

  @impl true
  def run(node, table, context), do: Step.answer(__MODULE__, node, table, context)

  # `field` or `fields`, never both; as many fields as aggregates; and `as` naming every
  # column the aggregates write, each once (spec/04 §3.1, §4.10).
  @impl true
  def check(%{"field" => nil, "fields" => nil}), do: [{"field", :required}]

  def check(%{"field" => field, "fields" => fields}) when field != nil and fields != nil,
    do: [{"fields", {:conflicts, "field"}}]

  def check(%{"fn" => fns, "fields" => fields})
      when is_list(fns) and is_list(fields) and length(fns) != length(fields),
      do: [{"fields", {:length, length(fns)}}]

  def check(%{"as" => as} = node) do
    measures = measures(node)

    cond do
      many?(node) and as != nil and (not is_list(as) or length(as) != length(measures)) ->
        [{"as", {:length, length(measures)}}]

      bad = Enum.find(measures, &(not named?(&1))) ->
        [{"as", {:type, as_type(bad.fn)}}]

      true ->
        names = Enum.flat_map(measures, & &1.names)

        case names -- Enum.uniq_by(names, &Transforms.spell/1) do
          [] -> []
          [twice | _] -> [{"as", {:duplicate, twice}}]
        end
    end
  end

  # A measure's names hold its aggregate's columns: one name for one value, as many as a
  # statistic of several numbers writes.
  defp named?(%{fn: aggregate, names: names}) do
    case Macaw.Data.Aggregate.columns(aggregate) do
      nil -> match?([name] when not is_list(name), names)
      columns -> length(names) == length(columns) and not Enum.any?(names, &is_list/1)
    end
  end

  defp as_type(aggregate) do
    case Macaw.Data.Aggregate.columns(aggregate) do
      nil -> :name
      columns -> {:list, :name, length(columns), length(columns)}
    end
  end

  # A combine (spec/04 §1.4) when every aggregate has the combining form; with any other
  # (median, quantile, distinct, …), a global step: each chunk's part is its keys and
  # readings, and the merge reduces every group's readings at once.
  @impl true
  def class(node) do
    if Enum.all?(measures(node), &(group_class(&1.fn) == :combine)),
      do: :combine,
      else: :global
  end

  @impl true
  def reads, do: []

  @impl true
  def bind(node, table, _context) do
    if many?(node) do
      node
      |> measures()
      |> Enum.reduce_while([], fn measure, bound ->
        case group_bind(measure.node, measure.fn, table) do
          {:error, {_field, reason}} -> {:halt, {:error, {measure.key, reason}}}
          one -> {:cont, bound ++ [one]}
        end
      end)
      |> case do
        {:error, _} = fault -> fault
        bound -> %{measures: bound}
      end
    else
      group_bind(node, node["fn"], table)
    end
  end

  @impl true
  # The bound context alone: a chunk's part depends not on where it sits (`:at`, `:rows`),
  # so its step key holds while other chunks come and go.
  def resolve(_node, _view, bound), do: Map.drop(bound, [:at, :rows])

  @impl true
  def chunk(node, view, %{measures: bound}) do
    class = class(node)
    Enum.zip_with(measures(node), bound, &measure_chunk(&1, view, &2, class))
  end

  def chunk(node, view, bound), do: measure_chunk(hd(measures(node)), view, bound, class(node))

  # One aggregate's part of a chunk: its groups and states in a combine; in a global step,
  # its groups and states still where it has the combining form, else the chunk's keys and
  # readings, or none where the merge folds the field where it lies.
  defp measure_chunk(%{node: node, fn: aggregate}, view, bound, class) do
    cond do
      group_class(aggregate) == :combine -> group_chunk(node, aggregate, view, bound, name())
      class == :global and streamed?(node) -> :streamed
      true -> group_chunk(node, __MODULE__.Readings, view, bound, name())
    end
  end

  @impl true
  def combine(node, a, b) do
    if many?(node) do
      [measures(node), a, b]
      |> Enum.zip()
      |> Enum.map(fn {measure, a, b} -> group_combine(measure.fn, measure.node, a, b) end)
    else
      group_combine(node["fn"], node, a, b)
    end
  end

  # An inverse update, where every aggregate's is exact: count, and a sum of integers.
  @impl true
  def update(node, partial, change, _bound) do
    case {class(node), many?(node)} do
      {:global, _many} ->
        :recompute

      {:combine, false} ->
        group_update(node["fn"], node, partial, change)

      {:combine, true} ->
        node
        |> measures()
        |> Enum.with_index()
        |> Enum.reduce_while({:ok, []}, fn {measure, j}, {:ok, parts} ->
          one = %{
            change
            | removed: Enum.at(change.removed, j),
              inserted: Enum.at(change.inserted, j)
          }

          case group_update(measure.fn, measure.node, Enum.at(partial, j), one) do
            {:ok, part} -> {:cont, {:ok, parts ++ [part]}}
            :recompute -> {:halt, :recompute}
          end
        end)
    end
  end

  @impl true
  def finish(node, partial, at) do
    class = class(node)
    measures = measures(node)

    # Each aggregate's own partial: a combine's merged one, or every chunk's, in order.
    partials =
      cond do
        not many?(node) -> [partial]
        class == :combine and partial == nil -> Enum.map(measures, fn _ -> nil end)
        class == :combine -> partial
        partial == [] -> Enum.map(measures, fn _ -> [] end)
        true -> partial |> Enum.zip() |> Enum.map(&Tuple.to_list/1)
      end

    measures
    |> Enum.zip_with(partials, &measure_values(&1, &2, class, at))
    |> finished(node, measures, at)
  end

  # One aggregate's groups in order of first appearance and its value of each.
  defp measure_values(%{node: node, fn: aggregate}, partial, class, at) do
    case {class, group_class(aggregate)} do
      {:combine, :combine} ->
        merged_values(node, aggregate, partial)

      {:global, :combine} ->
        merged =
          case partial do
            [] -> nil
            [first | rest] -> Enum.reduce(rest, first, &group_combine(aggregate, node, &2, &1))
          end

        merged_values(node, aggregate, merged)

      {:global, :global} ->
        if streamed?(node),
          do: streamed_values(node, aggregate, at),
          else: global_values(node, aggregate, partial)
    end
  end

  # The step's table from each aggregate's groups and values: `by`'s columns in the first
  # one's order, then each aggregate's columns, a statistic of several numbers written as
  # float columns; or the first value no column holds, as the fault at its field.
  defp finished(results, node, measures, %{input: input, key: key}) do
    [{order, _values} | _] = results
    columns = outputs(node, Operations.columns(input))
    by_count = length(by_list(node["by"]))
    {by_columns, _value_columns} = Enum.split(columns, by_count)

    by_values =
      Enum.with_index(by_columns, fn _column, i -> Enum.map(order, &Enum.at(&1, i)) end)

    written =
      Enum.zip_with(measures, results, fn measure, {measure_order, values} ->
        values = in_order(order, measure_order, values)

        # A value no column holds, or a statistic's number no float holds, is the
        # aggregate's fault at its field (spec/04 §4.10, macaw_data#351).
        with nil <- Enum.find(values, &match?({:error, _}, &1)),
             {:ok, columns} <- written(measure, values) do
          columns
        else
          {:error, reason} -> {:error, {measure.key, reason}}
        end
      end)

    case Enum.find(written, &match?({:error, _}, &1)) do
      nil ->
        values = by_values ++ Enum.concat(written)
        Step.output(input, key, Enum.zip_with(columns, values, fn {n, t}, v -> {n, t, v} end))

      fault ->
        fault
    end
  end

  # An aggregate's values in the first aggregate's order of groups, which is its own: every
  # aggregate reads every row's group.
  defp in_order(order, order, values), do: values

  defp in_order(order, measure_order, values) do
    by_key = measure_order |> Enum.zip(values) |> Map.new()
    Enum.map(order, &Map.get(by_key, &1))
  end

  # An aggregate's columns' values: `{:ok, [its values]}`, or a statistic of several
  # numbers' as one packed float column a number; `{:error, :overflow}` for a number past a
  # float's range, the caller's to key at the aggregate's field.
  defp written(%{fn: aggregate}, values) do
    case Macaw.Data.Aggregate.columns(aggregate) do
      nil ->
        {:ok, [values]}

      columns ->
        written =
          for i <- 0..(length(columns) - 1) do
            Transforms.floats(Enum.map(values, &(&1 && elem(&1, i))))
          end

        case Enum.find(written, &match?({:error, _}, &1)) do
          nil -> {:ok, Enum.map(written, fn {:ok, column} -> column end)}
          {:error, _reason} = fault -> fault
        end
    end
  end

  # The aggregates the node names, each of one field under its names, with the node it is
  # run as (the node's own, `field` and `fn` its) and the key its faults are answered at.
  defp measures(%{"fn" => fns} = node) do
    if many?(node) do
      {fields, key} =
        case node["fields"] do
          nil -> {List.duplicate(node["field"], length(fns)), "field"}
          fields -> {fields, "fields"}
        end

      fns = if is_list(fns), do: fns, else: List.duplicate(fns, length(fields))
      as = if is_list(node["as"]), do: node["as"], else: []

      fns
      |> Enum.zip(fields)
      |> Enum.with_index()
      |> Enum.map(fn {{aggregate, field}, j} ->
        names = names(aggregate, Enum.at(as, j))
        measure(node, aggregate, field, names, key)
      end)
    else
      [measure(node, fns, node["field"], names(fns, node["as"]), "field")]
    end
  end

  defp measure(node, aggregate, field, names, key) do
    as = if Macaw.Data.Aggregate.columns(aggregate), do: nil, else: hd(names)
    sub = Map.merge(node, %{"field" => field, "fn" => aggregate, "fields" => nil, "as" => as})
    %{node: sub, fn: aggregate, field: field, names: names, key: key}
  end

  defp names(aggregate, nil), do: Macaw.Data.Aggregate.columns(aggregate) || [aggregate.name()]
  defp names(_aggregate, names) when is_list(names), do: names
  defp names(_aggregate, name), do: [name]

  # Whether the node names several aggregates, or one over several fields.
  defp many?(node), do: is_list(node["fn"]) or node["fields"] != nil

  defp measure_outputs(%{fn: aggregate, field: field, names: names}, columns) do
    case Macaw.Data.Aggregate.columns(aggregate) do
      nil ->
        input = if is_list(field), do: :term, else: Transforms.type_of(columns, field)
        [{hd(names), aggregate.output(input, %{})}]

      _columns ->
        for name <- names, do: {name, :number}
    end
  end

  # -- the grouping, a combine --------------------------------------------------------------

  @doc false
  def group_class(aggregate) do
    Code.ensure_loaded!(aggregate)
    if function_exported?(aggregate, :merge, 3), do: :combine, else: :global
  end

  @doc false
  # The columns the step reads, by the names the table spells them with: the field (or the
  # pair's two) and `by`'s. Every reading is checked once, as `aggregate` reads it
  # (`Macaw.Data.Aggregate.reads/1`), before any chunk is: a pair's are points, `[x, y]`
  # with `x` read as seconds and `y` a number, so only an aggregate that reads points (or
  # anything) takes a pair (spec/04 §3.1).
  def group_bind(%{"field" => field, "by" => by}, aggregate, table) do
    names = Table.names(table)
    found = &Transforms.name_in(names, &1)
    reads = Macaw.Data.Aggregate.reads(aggregate)

    field =
      if is_list(field), do: Enum.map(field, &{&1, found.(&1)}), else: {field, found.(field)}

    case readings(field, reads, table) do
      :ok -> %{field: field, by: Enum.map(by_list(by), found)}
      {:error, reason} -> {:error, {"field", reason}}
    end
  end

  defp readings({_field, name}, reads, table), do: Transforms.readings(table, name, reads)

  defp readings([{_x, x_name}, {_y, y_name}], reads, table) when reads in [:point, :any] do
    with :ok <- Transforms.readings(table, x_name, :time),
         do: Transforms.readings(table, y_name, if(reads == :point, do: :number, else: :any))
  end

  defp readings(_pair, reads, _table), do: {:error, {:reads, reads}}

  @doc false
  # One chunk's groups: their keys in order of first appearance, each one's state of the
  # aggregate's streaming form over its readings, `nil`s dropped, and each one's first row
  # in the view and its count of rows, which an inverse update reads (spec/04 §1.5).
  def group_chunk(node, aggregate, view, bound, op) do
    case group_native(aggregate, view, bound) do
      :fallback -> group_chunk_elixir(node, aggregate, view, bound, op)
      groups -> groups
    end
  end

  @doc false
  # One chunk's groups by the Elixir fold alone, whatever the kernels: the path a build
  # without them runs, and the reference the native kernel is held equal to.
  def group_chunk_elixir(node, aggregate, view, bound, op) do
    options = options(node, aggregate)

    case {bound.field, bound.by} do
      {{_field, name}, []} ->
        view |> over(aggregate, name, options) |> one_group()

      # A `by` column the rows lack reads `nil` throughout (spec/04 §4): every row is the
      # one `nil` group, its state the field's packed run's, as without `by`. No slot of
      # it is read, since it has none (macaw_data#348).
      {{_field, name}, [nil]} ->
        view |> over(aggregate, name, options) |> one_group([nil])

      {{_field, name}, [by]} when name != nil ->
        case dictionary(view, by) do
          {_codes, _validity, strings} = dictionary ->
            step = &aggregate.step(&1, &2, options)

            view
            |> coded_groups(name, dictionary, aggregate.init(options), step)
            |> named(&[if(&1 == nil, do: nil, else: elem(strings, &1))])

          :values ->
            case slots(view, by) do
              {_form, _data, _validity} = slots ->
                slotted(
                  view,
                  name,
                  by,
                  slots,
                  aggregate.init(options),
                  &aggregate.step(&1, &2, options)
                )

              :values ->
                listed(view, bound, aggregate, options, op)
            end
        end

      _pair_or_keys ->
        listed(view, bound, aggregate, options, op)
    end
  end

  # One group of every row of the view: the aggregate's state over the field's packed run
  # (`Aggregates.Packed.over/6`), its first row and its count of rows. A column the rows
  # lack reads `nil` throughout, so its state is the first.
  defp over({_chunk, _first, count}, aggregate, nil, options),
    do: {aggregate.init(options), 0, count}

  defp over({chunk, first, count}, aggregate, name, options) do
    column = Chunk.packed(chunk, name)
    {Packed.over(aggregate, column, first, count, aggregate.init(options), options), 0, count}
  end

  # Grouped by one dictionary column, each row's code read from the codes at its slot by
  # its bytes, and one map update a row, as `fold/7` makes it. A number column's buffer is
  # matched slot by slot beside them, so no buffer is cut a row; a column of another form
  # is folded where it lies (`Transforms.fold_view/4`).
  defp coded_groups({chunk, first, count} = view, name, {codes, validity, strings}, init, step) do
    held = %{
      codes: codes,
      code_bits: if(Bitmap.count(validity, first, count) < count, do: validity),
      narrow: tuple_size(strings) <= 256,
      first: first,
      init: init,
      step: step
    }

    {groups, order} =
      case Chunk.packed(chunk, name) do
        {form, data, data_validity} when form in [:int64, :float64] ->
          bits = if Bitmap.count(data_validity, first, count) < count, do: data_validity
          data = binary_part(data, first * 8, count * 8)
          held = Map.put(held, :data_bits, bits)

          if form == :int64,
            do: int64_rows(data, held, first, %{}, []),
            else: float64_rows(data, held, first, %{}, [])

        _other ->
          {_i, groups, order} =
            Transforms.fold_view(view, name, {first, %{}, []}, fn reading, {i, groups, order} ->
              key = if Bitmap.at(validity, i) == 1, do: code(held, i * 4)
              {i + 1, grouped(groups, key, reading, i, held), new(groups, key, order)}
            end)

          {groups, order}
      end

    {Enum.reverse(order), groups}
  end

  # Each loop's row inlines its code, its reading and its group's update: a call a row
  # is a reduction a row (spec/04 §4.10's 16 a row).
  defp int64_rows(<<v::signed-little-64, ds::binary>>, held, i, groups, order) do
    key = if held.code_bits == nil or bit(held.code_bits, i) == 1, do: code(held, i * 4)
    reading = if held.data_bits == nil or bit(held.data_bits, i) == 1, do: v

    case groups do
      %{^key => {state, at, n}} ->
        groups = %{groups | key => {read(held.step, state, reading), at, n + 1}}
        int64_rows(ds, held, i + 1, groups, order)

      _ ->
        groups = Map.put(groups, key, {read(held.step, held.init, reading), i - held.first, 1})
        int64_rows(ds, held, i + 1, groups, [key | order])
    end
  end

  defp int64_rows(<<>>, _held, _i, groups, order), do: {groups, order}

  defp float64_rows(<<v::float-little-64, ds::binary>>, held, i, groups, order) do
    key = if held.code_bits == nil or bit(held.code_bits, i) == 1, do: code(held, i * 4)
    reading = if held.data_bits == nil or bit(held.data_bits, i) == 1, do: v

    case groups do
      %{^key => {state, at, n}} ->
        groups = %{groups | key => {read(held.step, state, reading), at, n + 1}}
        float64_rows(ds, held, i + 1, groups, order)

      _ ->
        groups = Map.put(groups, key, {read(held.step, held.init, reading), i - held.first, 1})
        float64_rows(ds, held, i + 1, groups, [key | order])
    end
  end

  defp float64_rows(<<>>, _held, _i, groups, order), do: {groups, order}

  # The groups with row `i`'s reading under its key: the key's state stepped, its first
  # row kept and its count of rows one more; a new key's first state, at this row.
  defp grouped(groups, key, reading, i, %{step: step} = held) do
    case groups do
      %{^key => {state, at, n}} -> %{groups | key => {read(step, state, reading), at, n + 1}}
      _ -> Map.put(groups, key, {read(step, held.init, reading), i - held.first, 1})
    end
  end

  # The keys in order of first appearance, newest first, with `key` if it is new.
  defp new(groups, key, order) when is_map_key(groups, key), do: order
  defp new(_groups, key, order), do: [key | order]

  # The code at byte `j` of the codes: its low byte alone when the dictionary holds at
  # most 256 strings, so every code fits one, else its four bytes.
  defp code(%{codes: codes, narrow: true}, j), do: :binary.at(codes, j)

  defp code(%{codes: codes}, j) do
    :binary.at(codes, j) ||| :binary.at(codes, j + 1) <<< 8 ||| :binary.at(codes, j + 2) <<< 16 |||
      :binary.at(codes, j + 3) <<< 24
  end

  defp bit(bitmap, i), do: :binary.at(bitmap, i >>> 3) >>> (i &&& 7) &&& 1

  # A dictionary column's codes, their validity and its strings by code, unsliced, read by
  # slot; a column of another form is read as its values.
  defp dictionary({chunk, _first, _count}, name) do
    case Chunk.packed(chunk, name) do
      {:dictionary, codes, validity, dictionary, nil} ->
        {codes, validity, dictionary |> Column.dictionary_strings() |> List.to_tuple()}

      _other ->
        :values
    end
  end

  # A number or a UTC or naive time `by` column's 64-bit slots and their validity,
  # unsliced, which group the rows by their bits; a column of another form `:values`.
  defp slots({chunk, _first, _count}, by) do
    case Chunk.packed(chunk, by) do
      {form, data, validity} when form in [:int64, :float64] -> {form, data, validity}
      {form, us, validity, _p} when form in [:utc, :naive] -> {:int64, us, validity}
      _other -> :values
    end
  end

  # Grouped by one number or time column, each row's key read from its slot by its bits,
  # no time decoded a row, and the field folded where it lies beside them; each group
  # named once, by its first row's value as the column reads it (a time a `DateTime`).
  defp slotted({chunk, first, count} = view, name, by, {form, data, validity}, init, step) do
    held = %{init: init, step: step, first: first}

    {groups, order} =
      case {form, Chunk.packed(chunk, name)} do
        {:int64, {values, value_data, value_validity}} when values in [:int64, :float64] ->
          held =
            Map.merge(held, %{
              keys: if(Bitmap.count(validity, first, count) < count, do: validity),
              values: if(Bitmap.count(value_validity, first, count) < count, do: value_validity)
            })

          value_data = binary_part(value_data, first * 8, count * 8)
          key_data = binary_part(data, first * 8, count * 8)

          if values == :int64,
            do: int64_runs(value_data, key_data, first, held, :none, nil, 0, 0, %{}, []),
            else: float64_runs(value_data, key_data, first, held, :none, nil, 0, 0, %{}, [])

        _other ->
          {_i, groups, order} =
            Transforms.fold_view(view, name, {first, %{}, []}, fn reading, {i, groups, order} ->
              key = if Bitmap.at(validity, i) == 1, do: slot(form, data, i)
              {i + 1, grouped(groups, key, reading, i, held), new(groups, key, order)}
            end)

          {groups, order}
      end

    names =
      Map.new(groups, fn
        {nil, _group} -> {nil, [nil]}
        {key, {_state, at, _n}} -> {key, Chunk.values(chunk, by, first + at, 1)}
      end)

    named({Enum.reverse(order), groups}, &Map.fetch!(names, &1))
  end

  # A run of rows of one key is stepped in the loop's own arguments, and its group put in
  # the map once, when the key changes: a time bucket's rows lie in runs, so a row is a
  # reading's step and no map update (spec/04 §4.18). A group met again takes up its state.
  defp int64_runs(
         <<v::signed-little-64, vs::binary>>,
         keys,
         i,
         held,
         run,
         state,
         at,
         n,
         groups,
         order
       ) do
    key = if held.keys == nil or bit(held.keys, i) == 1, do: slot(:int64, keys, i - held.first)
    reading = if held.values == nil or bit(held.values, i) == 1, do: v

    if key === run do
      int64_runs(
        vs,
        keys,
        i + 1,
        held,
        run,
        read(held.step, state, reading),
        at,
        n + 1,
        groups,
        order
      )
    else
      {groups, order, state, at, n} = rerun(held, groups, order, run, state, at, n, key, i)

      int64_runs(
        vs,
        keys,
        i + 1,
        held,
        key,
        read(held.step, state, reading),
        at,
        n,
        groups,
        order
      )
    end
  end

  defp int64_runs(<<>>, _keys, _i, _held, run, state, at, n, groups, order),
    do: ran(groups, order, run, state, at, n)

  defp float64_runs(
         <<v::float-little-64, vs::binary>>,
         keys,
         i,
         held,
         run,
         state,
         at,
         n,
         groups,
         order
       ) do
    key = if held.keys == nil or bit(held.keys, i) == 1, do: slot(:int64, keys, i - held.first)
    reading = if held.values == nil or bit(held.values, i) == 1, do: v

    if key === run do
      float64_runs(
        vs,
        keys,
        i + 1,
        held,
        run,
        read(held.step, state, reading),
        at,
        n + 1,
        groups,
        order
      )
    else
      {groups, order, state, at, n} = rerun(held, groups, order, run, state, at, n, key, i)

      float64_runs(
        vs,
        keys,
        i + 1,
        held,
        key,
        read(held.step, state, reading),
        at,
        n,
        groups,
        order
      )
    end
  end

  defp float64_runs(<<>>, _keys, _i, _held, run, state, at, n, groups, order),
    do: ran(groups, order, run, state, at, n)

  # The run ended put in the map, and the next key's run begun: its group's state, first
  # row and count of rows so far, or a new group's at row `i`, its count this row's.
  defp rerun(held, groups, order, run, state, at, n, key, i) do
    {groups, order} = ran(groups, order, run, state, at, n)

    case groups do
      %{^key => {state, at, n}} -> {groups, order, state, at, n + 1}
      _ -> {groups, [key | order], held.init, i - held.first, 1}
    end
  end

  defp ran(groups, order, :none, _state, _at, _n), do: {groups, order}
  defp ran(groups, order, run, state, at, n), do: {Map.put(groups, run, {state, at, n}), order}

  defp slot(:int64, data, i) do
    skip = i * 8
    <<_::binary-size(^skip), v::signed-little-64, _::binary>> = data
    v
  end

  defp slot(:float64, data, i) do
    skip = i * 8
    <<_::binary-size(^skip), v::float-little-64, _::binary>> = data
    v
  end

  # The groups by the readings and the keys as lists: a pair's points, which read two
  # columns at a row, and keys of any form but one dictionary column.
  defp listed(view, bound, aggregate, options, op) do
    readings = view_readings(view, bound.field, op)
    step = &aggregate.step(&1, &2, options)
    init = aggregate.init(options)

    case bound.by do
      [] ->
        readings |> fold_all(step, init, 0, nil) |> one_group()

      [name] ->
        view
        |> Transforms.view_values(name)
        |> fold(readings, step, init, 0, %{}, [])
        |> named(&[&1])

      by ->
        by
        |> Enum.map(&Transforms.view_values(view, &1))
        |> Enum.zip()
        |> Enum.map(&Tuple.to_list/1)
        |> fold(readings, step, init, 0, %{}, [])
        |> named(& &1)
    end
  end

  # Each row's group by its key, one map update a row: the map holds a key's state, its
  # first row and its count of rows together, and the keys in order of first appearance
  # are kept newest first.
  defp fold([key | keys], [reading | readings], step, init, i, groups, order) do
    case groups do
      %{^key => {state, first, n}} ->
        state = if reading == nil, do: state, else: step.(state, reading)
        fold(keys, readings, step, init, i + 1, %{groups | key => {state, first, n + 1}}, order)

      _ ->
        state = if reading == nil, do: init, else: step.(init, reading)

        fold(keys, readings, step, init, i + 1, Map.put(groups, key, {state, i, 1}), [key | order])
    end
  end

  defp fold([], [], _step, _init, _i, groups, order), do: {Enum.reverse(order), groups}

  # Without `by`: one group, every row's.
  defp fold_all([reading | readings], step, state, n, _first) when n == 0,
    do: fold_all(readings, step, read(step, state, reading), 1, 0)

  defp fold_all([reading | readings], step, state, n, first),
    do: fold_all(readings, step, read(step, state, reading), n + 1, first)

  defp fold_all([], _step, state, n, first), do: {state, first, n}

  defp read(_step, state, nil), do: state
  defp read(step, state, reading), do: step.(state, reading)

  # One group of every row under `key`: `[]` without `by`, `[nil]` by a column the rows lack.
  defp one_group(run, key \\ [])
  defp one_group({_state, _first, 0}, _key), do: {[], %{}, %{}}
  defp one_group({state, first, n}, key), do: {[key], %{key => state}, %{key => {first, n}}}

  # The groups under their keys as the step names them, `name` a fold key's.
  defp named({order, groups}, name) do
    {groups, rows} =
      Enum.reduce(groups, {%{}, %{}}, fn {key, {state, first, n}}, {gs, rs} ->
        key = name.(key)
        {Map.put(gs, key, state), Map.put(rs, key, {first, n})}
      end)

    {Enum.map(order, name), groups, rows}
  end

  # -- the native exact sum by group (spec/04 §5.1) -----------------------------------------

  # The groups by the native kernel, for an aggregate whose state is an exact sum or a
  # count (sum, mean, count) of an int64 or float64 column, grouped by one dictionary
  # column or not at all, where the kernels are loaded; else, or where the kernel hands
  # the view back, `:fallback`. The kernel answers each group's code, first row, rows,
  # readings and exact sum; the states and names are built here, a group at a time.
  @doc false
  def group_native(aggregate, {chunk, first, count}, %{field: {_field, name}, by: by})
      when aggregate in @exact and name != nil and length(by) <= 1 do
    with true <- Native.active?(),
         {vf, vd, vv} <- value_buffers(Chunk.packed(chunk, name)),
         {grouped, cd, cv, dictionary} <- code_buffers(chunk, by) do
      ncodes = if grouped, do: div(byte_size(elem(dictionary, 0)), 4) - 1, else: 0

      args = [vf, vd, vv, grouped, cd, cv, ncodes, first, count]
      call = &Native.kernel(:group_sum, args ++ [&1], :normal)
      dirty = &Native.kernel(:group_sum, args ++ [&1], :dirty)

      # Past `sync_rows/0` rows the call is dirty; past `sync_entries/0` entries the normal
      # call answers `:dirty` before building any term, and is made dirty.
      answer =
        case Native.scheduler(count) do
          :normal ->
            case call.(Native.entry_limit()) do
              :dirty -> dirty.(0)
              answer -> answer
            end

          :dirty ->
            dirty.(0)
        end

      native_groups(answer, aggregate, grouped, dictionary)
    else
      _ -> :fallback
    end
  end

  def group_native(_aggregate, _view, _bound), do: :fallback

  defp native_groups(:fallback, _aggregate, _grouped, _dictionary), do: :fallback

  defp native_groups([], _aggregate, false, _dictionary), do: one_group({nil, 0, 0})

  defp native_groups([{_code, first, rows, readings, ints, floats}], aggregate, false, _dict),
    do: one_group({state(aggregate, ints, floats, readings), first, rows})

  defp native_groups(list, aggregate, true, {offsets, data}) do
    groups =
      Map.new(list, fn {code, first, rows, readings, ints, floats} ->
        {code, {state(aggregate, ints, floats, readings), first, rows}}
      end)

    named({Enum.map(list, &elem(&1, 0)), groups}, fn
      nil -> [nil]
      code -> [dictionary_string(offsets, data, code)]
    end)
  end

  # The aggregate's state of a group's exact sum (`Macaw.Data.Exact`) and readings.
  defp state(Aggregates.Sum, ints, floats, _readings), do: {ints, floats}
  defp state(Aggregates.Mean, ints, floats, readings), do: {{ints, floats}, readings}
  defp state(Aggregates.Count, _ints, _floats, readings), do: readings

  defp value_buffers({:int64, data, validity}), do: {0, data, validity}
  defp value_buffers({:float64, data, validity}), do: {1, data, validity}
  defp value_buffers(_column), do: :elixir

  # The `by` column's codes, their validity and its dictionary, unsliced; ungrouped, empty
  # buffers the kernel doesn't read.
  defp code_buffers(_chunk, []), do: {false, <<>>, <<>>, nil}
  # A `by` column the rows lack: every row's key is `nil`, the Elixir fold's to read.
  defp code_buffers(_chunk, [nil]), do: :elixir

  defp code_buffers(chunk, [name]) do
    case Chunk.packed(chunk, name) do
      {:dictionary, codes, validity, dictionary, nil} -> {true, codes, validity, dictionary}
      _other -> :elixir
    end
  end

  # The dictionary's string of `code`, as `Column.codes/2` reads it.
  defp dictionary_string(offsets, data, code) do
    skip = code * 4
    <<_::binary-size(^skip), a::signed-little-32, b::signed-little-32, _::binary>> = offsets
    binary_part(data, a, b - a)
  end

  @doc false
  # Two runs' groups, the first's before the second's: keys in order of first appearance,
  # each key's states merged by the aggregate's combining form. The rows are a chunk's
  # alone, so a merged partial has none.
  def group_combine(aggregate, node, {order_a, groups_a, _rows_a}, {order_b, groups_b, _rows_b}) do
    options = options(node, aggregate)

    groups =
      Map.merge(groups_a, groups_b, fn _key, a, b -> aggregate.merge(a, b, options) end)

    {order_a ++ Enum.reject(order_b, &Map.has_key?(groups_a, &1)), groups, nil}
  end

  @doc false
  # An inverse update of one chunk's groups (spec/04 §1.5): the base's partial, less the
  # removed rows' states and plus the inserted rows', where the aggregate's `retract/3` is
  # exact. A group none of whose rows remain is gone; the groups are in order of first
  # appearance in the chunk as read, each first row placed where it reads. A group whose
  # first row was removed has its next first row unknown here, so it recomputes, as does
  # an aggregate without an exact inverse.
  def group_update(aggregate, node, {_order, groups, rows}, change) when is_map(rows) do
    Code.ensure_loaded!(aggregate)
    options = options(node, aggregate)
    {_r_order, r_groups, r_rows} = change.removed
    {i_order, i_groups, i_rows} = change.inserted

    with true <- function_exported?(aggregate, :retract, 3),
         {:ok, groups, rows} <-
           retracted(aggregate, options, groups, rows, r_groups, r_rows, change) do
      firsts =
        Map.new(rows, fn {key, {first, n}} -> {key, {elem(change.base, first), n}} end)

      {groups, firsts} =
        Enum.reduce(i_order, {groups, firsts}, fn key, {groups, firsts} ->
          {j, n} = Map.fetch!(i_rows, key)
          at = elem(change.side, j)
          state = Map.fetch!(i_groups, key)

          case firsts do
            %{^key => {first, m}} ->
              {Map.update!(groups, key, &aggregate.merge(&1, state, options)),
               Map.put(firsts, key, {min(first, at), m + n})}

            _ ->
              {Map.put(groups, key, state), Map.put(firsts, key, {at, n})}
          end
        end)

      order =
        firsts |> Enum.sort_by(fn {_key, {first, _n}} -> first end) |> Enum.map(&elem(&1, 0))

      {:ok, {order, groups, firsts}}
    else
      _inexact -> :recompute
    end
  end

  def group_update(_aggregate, _node, _merged, _change), do: :recompute

  defp retracted(aggregate, options, groups, rows, r_groups, r_rows, change) do
    Enum.reduce_while(r_rows, {:ok, groups, rows}, fn {key, {_j, n}}, {:ok, groups, rows} ->
      {first, m} = Map.fetch!(rows, key)

      cond do
        m == n ->
          {:cont, {:ok, Map.delete(groups, key), Map.delete(rows, key)}}

        MapSet.member?(change.gone, first) ->
          {:halt, :inexact}

        true ->
          case aggregate.retract(Map.fetch!(groups, key), Map.fetch!(r_groups, key), options) do
            {:ok, state} ->
              {:cont, {:ok, Map.put(groups, key, state), Map.put(rows, key, {first, m - n})}}

            :inexact ->
              {:halt, :inexact}
          end
      end
    end)
  end

  @doc false
  # A combine's table from its merged groups, as `sum` finishes it.
  def group_finish(node, aggregate, merged, at) do
    node = Map.merge(node, %{"fn" => aggregate, "fields" => nil})
    finished([merged_values(node, aggregate, merged)], node, measures(node), at)
  end

  # The groups in order of first appearance and each one's state finished.
  defp merged_values(%{"by" => by} = node, aggregate, merged) do
    options = options(node, aggregate)
    {order, groups, _rows} = merged || {[], %{}, nil}
    order = if order == [] and by_list(by) == [], do: [[]], else: order
    states = Enum.map(order, &Map.get_lazy(groups, &1, fn -> aggregate.init(options) end))
    {order, Enum.map(states, &aggregate.finish(&1, options))}
  end

  defp options(node, aggregate), do: Map.take(node, Enum.map(aggregate.options(), &elem(&1, 0)))

  # A view's readings of the field, or of the pair as points `[x, y]`, `nil` where either
  # is `nil`.
  defp view_readings(view, {_field, name}, _op), do: Transforms.view_values(view, name)

  defp view_readings(view, [{x, x_name}, {_y, y_name}], op) do
    Enum.zip_with(Transforms.view_values(view, x_name), Transforms.view_values(view, y_name), fn
      nil, _y -> nil
      _x, nil -> nil
      x_reading, y_reading -> [Transforms.seconds!(x_reading, x, op), y_reading]
    end)
  end

  @doc false
  # The columns of a grouping step: `by`'s, with their types, then the value's.
  def group_outputs(%{"field" => field, "by" => by, "as" => as}, aggregate, columns) do
    by_columns = for name <- by_list(by), do: {name, Transforms.type_of(columns, name)}
    input = if is_list(field), do: :term, else: Transforms.type_of(columns, field)
    by_columns ++ [{as || aggregate.name(), aggregate.output(input, %{})}]
  end

  # Whether a global aggregate runs over the input where it lies: one with the streaming
  # form but no combining one (`variance`, `deviation`, `slope`, `delta`, `distinct`) of one
  # field, ungrouped. Its value is `reduce/2`'s, the streaming form folded over every
  # reading in order, so its merge folds each chunk's packed run in turn
  # (`Aggregates.Packed.over/6`), and a chunk's part is none.
  defp streamed?(%{"fn" => aggregate, "field" => field, "by" => by}) do
    Code.ensure_loaded!(aggregate)
    by in [nil, []] and not is_list(field) and function_exported?(aggregate, :step, 3)
  end

  # The one group of a streamed global aggregate: the state folded over every chunk's run
  # of the field, in order, finished.
  defp streamed_values(%{"field" => field} = node, aggregate, %{input: input}) do
    options = options(node, aggregate)
    name = Transforms.name_in(Table.names(input), field)

    state =
      Enum.reduce(Table.chunks(input), aggregate.init(options), fn
        _view, state when name == nil ->
          state

        {chunk, first, count}, state ->
          Packed.over(aggregate, Chunk.packed(chunk, name), first, count, state, options)
      end)

    {[[]], [aggregate.finish(state, options)]}
  end

  @doc false
  # One chunk's keys and readings, in row order: a global grouping's part.
  def global_chunk({_chunk, _first, count} = view, bound, op) do
    keys =
      case bound.by do
        [] -> List.duplicate([], count)
        by -> by |> Enum.map(&Transforms.view_values(view, &1)) |> Enum.zip_with(& &1)
      end

    {keys, view_readings(view, bound.field, op)}
  end

  # Every chunk's groups of readings merged in chunk order: the groups in order of first
  # appearance, each one's readings reduced at once, `nil`s dropped; a statistic of
  # several numbers' summary.
  defp global_values(%{"by" => by} = node, aggregate, partials) do
    options = options(node, aggregate)
    readings = __MODULE__.Readings

    reduce =
      if Macaw.Data.Aggregate.columns(aggregate),
        do: &aggregate.summary(&1, options),
        else: &aggregate.reduce(&1, options)

    merged =
      case partials do
        [] -> nil
        [first | rest] -> Enum.reduce(rest, first, &group_combine(readings, node, &2, &1))
      end

    {order, groups, _rows} = merged || {[], %{}, nil}
    order = if order == [] and by_list(by) == [], do: [[]], else: order
    {order, Enum.map(order, &(groups |> Map.get(&1, []) |> Enum.reverse() |> reduce.()))}
  end

  defp by_list(nil), do: []
  defp by_list(by) when is_list(by), do: by
  defp by_list(by), do: [by]
end

defmodule Macaw.Data.Operations.Transforms.Aggregate.Readings do
  @moduledoc false
  # A global aggregate's part of a chunk, grouped as a combine's is (spec/04 §1.4): each
  # group's readings, `nil`s dropped, newest first, so a reading costs a cell and the
  # grouping is the combine's own, by a dictionary's codes where it has them. Two runs'
  # readings merge with the first's before the second's; the merge reduces each group's
  # readings at once.
  def options, do: []
  def init(_options), do: []
  def step(readings, reading, _options), do: [reading | readings]
  def merge(first, second, _options), do: second ++ first
end
