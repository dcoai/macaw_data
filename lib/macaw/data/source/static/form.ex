defmodule Macaw.Data.Source.Static.Form do
  @moduledoc false
  # A static source's map and JSON forms (spec/01 §10.4): an adapter at the edge, as the
  # schema's is (spec/01 §1.11). `Macaw.Data.Source.Static` holds the public functions and
  # judges what is read with `Static.assemble/3` and writes rows `Static.judge/2` packs: public
  # API only, as every reader's (macaw_data#453), so the readers can live in macaw.
  #
  # The delivery is written as the columns its rows pack into under the schema's types, its
  # served facts and its origin; the description beside it, its schema by `Schema.to_map/1`.
  # Values are written type-free, by the tags below, and read back by the same tags, each
  # word of a closed vocabulary through its table, so no atom is made from a document. The
  # JSON document is read through the kernel's gates (`Macaw.Layers.Form.gates/3`) on its own
  # version line.

  @behaviour Macaw.Layers.Version

  alias Macaw.Data.{Delivery, Parameter, Schema, Table}
  alias Macaw.Data.Source.{Description, Static}
  alias Macaw.Layers.{Fault, Version, Vocabulary}
  alias Macaw.Layers.Form, as: Adapter

  # A list a document gave, judged proper: an improper one fails the guard, never raises.
  # The reader's own, as it reads macaw_data through public API only (macaw_data#453).
  defguardp is_proper_list(term) when is_list(term) and length(term) >= 0

  @stamp Version.stamp()

  @impl Version
  def current, do: 1

  @impl Version
  def step(document, _from), do: {:ok, document}

  @keys ["captured", "delivery", "description"]
  @delivery_keys ["columns", "served", "origin", "schema"]

  @served_table Vocabulary.table([
                  :window,
                  :resolution,
                  :capped,
                  :stale,
                  :reduced_by,
                  :reduced_with,
                  :ordered,
                  :params,
                  :note,
                  :position,
                  :complete_until
                ])
  @origin_table Vocabulary.table([:source, :request, :as_of])
  @box_table Vocabulary.table([:west, :south, :east, :north])
  @enum_table Vocabulary.table([:source, :runtime, :sample])
  @resolution_table Vocabulary.table([:second, :minute, :hour, :day, :week])
  @description_table Vocabulary.table([
                       :schema,
                       :params,
                       :supports,
                       :viewer_independent,
                       :lateness,
                       :idle_after,
                       :chunk_span
                     ])
  @capability_table Vocabulary.table(Description.capabilities())
  @parameter_table Vocabulary.table(Parameter.keys())
  @type_table Vocabulary.table([:time, :number, :category, :text, :point, :term])
  @column_types Vocabulary.table([:time, :number, :category, :text, :point, :term])

  @tags ~w($time $naive $date $duration $point)

  # -- writing ------------------------------------------------------------------------------

  @doc false
  def to_map(%Static{delivery: delivery, description: description, captured: captured}) do
    results = [
      delivery(delivery, description.schema),
      description(description)
    ]

    case for({:error, faults} <- results, fault <- faults, do: fault) do
      [] ->
        [{:ok, d}, {:ok, s}] = results
        {:ok, %{"captured" => captured, "delivery" => d, "description" => s}}

      faults ->
        {:error, Fault.sort(faults)}
    end
  end

  @doc false
  def to_json(%Static{} = static) do
    with {:ok, map} <- to_map(static),
         do: {:ok, JSON.encode!(Map.put(map, @stamp, current()))}
  end

  defp delivery(%Delivery{} = d, schema) do
    with {:ok, table} <- Static.judge(d, schema) do
      columns =
        for name <- Table.names(table) do
          type = Table.column_type(table, name)
          spelled = to_string(name)

          {[spelled, Atom.to_string(type)],
           write(Table.column(table, name), [:delivery, :rows, spelled])}
        end

      served =
        d.served
        |> Map.update!(:reduced_with, &reducer/1)
        |> write([:delivery, :served])

      origin = write(d.origin, [:delivery, :origin])

      case for({_head, {:error, f}} <- columns, fault <- f, do: fault) ++
             faults(served) ++ faults(origin) do
        [] ->
          {:ok,
           %{
             "columns" => for({head, {:ok, values}} <- columns, do: head ++ [values]),
             "served" => elem(served, 1),
             "origin" => elem(origin, 1),
             "schema" => d.schema
           }}

        faults ->
          {:error, faults}
      end
    end
  end

  defp reducer({name, count}), do: [to_string(name), count]
  defp reducer(nil), do: nil

  defp description(%Description{} = d) do
    params =
      for {name, parameter} <- d.params,
          do: {name, write_parameter(parameter, [:description, :params, name])}

    rest =
      write(
        %{
          supports: d.supports,
          viewer_independent: d.viewer_independent,
          lateness: d.lateness,
          idle_after: d.idle_after,
          chunk_span: d.chunk_span
        },
        [:description]
      )

    case for({_name, {:error, f}} <- params, fault <- f, do: fault) ++ faults(rest) do
      [] ->
        {:ok, rest} = rest
        params = Map.new(for {name, {:ok, form}} <- params, do: {name, form})
        {:ok, Map.merge(rest, %{"schema" => Schema.to_map(d.schema), "params" => params})}

      faults ->
        {:error, faults}
    end
  end

  # A parameter's type is a word. A document type and a `legal_for` name atoms of an open
  # set, which a reader could only make from the document, so they have no form.
  defp write_parameter(parameter, path) do
    unformed =
      for {key, value} <- [
            type: Map.get(parameter, :type),
            legal_for: Map.get(parameter, :legal_for)
          ],
          match?({:document, _}, value) or (key == :legal_for and value != nil),
          do: {path ++ [key], {:type, :term}}

    case unformed do
      [] -> write(parameter, path)
      faults -> {:error, faults}
    end
  end

  defp faults({:ok, _value}), do: []
  defp faults({:error, faults}), do: faults

  @doc false
  # A term's form: `{:ok, form}`, or every value without one, by path.
  def write(term, path) do
    case encode(term, path, []) do
      {form, []} -> {:ok, form}
      {_form, faults} -> {:error, Enum.reverse(faults)}
    end
  end

  defp encode(term, _path, acc) when is_nil(term) or is_boolean(term) or is_number(term),
    do: {term, acc}

  defp encode(term, path, acc) when is_binary(term) do
    if String.valid?(term), do: {term, acc}, else: {nil, [{path, {:type, :term}} | acc]}
  end

  defp encode(term, _path, acc) when is_atom(term), do: {Atom.to_string(term), acc}

  defp encode(%DateTime{time_zone: "Etc/UTC"} = t, _path, acc),
    do: {%{"$time" => DateTime.to_iso8601(t)}, acc}

  defp encode(%NaiveDateTime{} = t, _path, acc),
    do: {%{"$naive" => NaiveDateTime.to_iso8601(t)}, acc}

  defp encode(%Date{} = d, _path, acc), do: {%{"$date" => Date.to_iso8601(d)}, acc}

  defp encode(%Duration{} = d, _path, acc),
    do: {%{"$duration" => Duration.to_iso8601(d)}, acc}

  defp encode({x, y}, _path, acc) when is_number(x) and is_number(y),
    do: {%{"$point" => [x, y]}, acc}

  defp encode(list, path, acc) when is_proper_list(list) do
    {forms, acc} =
      list
      |> Enum.with_index()
      |> Enum.map_reduce(acc, fn {item, i}, acc -> encode(item, path ++ [i], acc) end)

    {forms, acc}
  end

  defp encode(map, path, acc) when is_map(map) and not is_struct(map) do
    Enum.reduce(map, {%{}, acc}, fn {key, value}, {form, acc} ->
      case key(key) do
        {:ok, spelled} ->
          {value, acc} = encode(value, path ++ [key], acc)
          {Map.put(form, spelled, value), acc}

        :error ->
          {form, [{path ++ [key], {:type, :term}} | acc]}
      end
    end)
  end

  defp encode(_term, path, acc), do: {nil, [{path, {:type, :term}} | acc]}

  # A key as a string, one that starts with `$` written with a second, so no key reads as a
  # tag.
  defp key(key) when is_atom(key), do: key |> Atom.to_string() |> key()

  defp key("$" <> _ = key) do
    if String.valid?(key), do: {:ok, "$" <> key}, else: :error
  end

  defp key(key) when is_binary(key), do: if(String.valid?(key), do: {:ok, key}, else: :error)
  defp key(_other), do: :error

  # -- reading ------------------------------------------------------------------------------

  @doc false
  # A map form or a JSON document through the gates to a static source: `{:ok, static}`, or
  # the faults of the first gate that refuses it, else every fault of reading it.
  def read(input, opts) when is_map(input) or is_binary(input) do
    with {:ok, opts} <- options(opts),
         :ok <- limits(opts[:limits]),
         [] <- undocumented(input, []),
         {:ok, map} <- Adapter.gates(input, __MODULE__, opts) do
      map |> Map.delete(@stamp) |> document()
    else
      {:error, faults} -> {:error, faults}
      faults -> {:error, Fault.sort(faults)}
    end
  end

  def read(_input, _opts), do: {:error, [{[], {:type, :map}}]}

  # The reader's one option, `limits:` (`[]` by default), held here rather than through a
  # helper of macaw_data's that is not public API (macaw_data#453): a pair of another key
  # is `{[key], :unknown_key}`, and anything but a proper list of atom-keyed pairs
  # `{[], {:type, :keyword}}`.
  defp options(opts) when is_proper_list(opts) do
    case for(item <- opts, fault = option_fault(item), do: fault) do
      [] -> {:ok, Keyword.merge([limits: []], opts)}
      faults -> {:error, faults}
    end
  end

  defp options(_opts), do: {:error, [{[], {:type, :keyword}}]}

  defp option_fault({:limits, _value}), do: nil
  defp option_fault({key, _value}) when is_atom(key), do: {[key], :unknown_key}
  defp option_fault(_item), do: {[], {:type, :keyword}}

  # Limits as `Macaw.Layers.Limits.new/1` takes them, a keyword list or a map, its shape
  # judged here: the kernel reads a list it is given as proper.
  defp limits(limits) when is_map(limits) and not is_struct(limits), do: :ok

  defp limits(limits) when is_proper_list(limits) do
    if Enum.all?(limits, &match?({_key, _value}, &1)),
      do: :ok,
      else: {:error, [{[:limits], {:type, :keyword}}]}
  end

  defp limits(_other), do: {:error, [{[:limits], {:type, :keyword}}]}

  # A map form given as a term holds only what a decoded JSON document holds: no struct, no
  # tuple, no improper list, no key that is not a string. The kernel's walk takes a document
  # (macaw_layers#37), so anything else is refused here, by path, before it is walked.
  defp undocumented(term, _path)
       when is_binary(term) or is_number(term) or is_boolean(term) or is_nil(term),
       do: []

  defp undocumented(list, path) when is_proper_list(list) do
    list
    |> Enum.with_index()
    |> Enum.flat_map(fn {item, i} -> undocumented(item, path ++ [i]) end)
  end

  defp undocumented(map, path) when is_map(map) and not is_struct(map) do
    Enum.flat_map(map, fn
      {key, value} when is_binary(key) -> undocumented(value, path ++ [key])
      {key, _value} -> [{path ++ [key], {:type, :term}}]
    end)
  end

  defp undocumented(_term, path), do: [{path, {:type, :term}}]

  defp document(map) do
    shape =
      for(key <- Map.keys(map) -- @keys, do: {[key], :unknown_key}) ++
        for key <- @keys, not Map.has_key?(map, key), do: {[key], :required}

    captured =
      if is_boolean(map["captured"]), do: [], else: [{["captured"], {:type, :boolean}}]

    case shape do
      [] ->
        case {read_delivery(map["delivery"]), read_description(map["description"])} do
          {{:ok, delivery}, {:ok, description}} when captured == [] ->
            Static.assemble(delivery, description, captured: map["captured"])

          {delivery, description} ->
            {:error, Fault.sort(captured ++ faults(delivery) ++ faults(description))}
        end

      faults ->
        {:error, Fault.sort(faults)}
    end
  end

  defp read_delivery(%{} = map) do
    shape =
      for(key <- Map.keys(map) -- @delivery_keys, do: {[:delivery, key], :unknown_key}) ++
        for key <- ["columns", "served"],
            not Map.has_key?(map, key),
            do: {[:delivery, key], :required}

    with [] <- shape,
         {:ok, table} <- columns(map["columns"]),
         {:ok, served} <- served(map["served"]),
         {:ok, origin} <- origin(map["origin"]) do
      opts = [served: served, origin: origin, schema: map["schema"]]

      case Delivery.new(table, opts) do
        {:ok, delivery} -> {:ok, delivery}
        {:error, faults} -> {:error, for({path, r} <- faults, do: {[:delivery | path], r})}
      end
    else
      {:error, faults} -> {:error, faults}
      faults -> {:error, faults}
    end
  end

  defp read_delivery(_other), do: {:error, [{[:delivery], {:type, :map}}]}

  defp columns(columns) when is_proper_list(columns) do
    read =
      columns
      |> Enum.with_index()
      |> Enum.map(fn
        {[name, type, values], i} when is_binary(name) and is_binary(type) ->
          with {:ok, type} <- word(@column_types, type, [:delivery, :columns, i, 1]),
               {:ok, values} <- decode(values, [:delivery, :rows, name]),
               do: {:ok, {name, type, values}}

        {_other, i} ->
          {:error, [{[:delivery, :columns, i], {:type, :column_spec}}]}
      end)

    case for({:error, f} <- read, fault <- f, do: fault) do
      [] ->
        specs = for {:ok, spec} <- read, do: spec

        case Table.new(specs) do
          {:ok, table} ->
            {:ok, table}

          {:error, faults} ->
            {:error, for({path, r} <- faults, do: {[:delivery, :rows | path], r})}
        end

      faults ->
        {:error, faults}
    end
  end

  defp columns(_other), do: {:error, [{[:delivery, :columns], {:type, :columns}}]}

  # The served facts by their closed table; a key outside it stays its string, for
  # `Delivery.new/2` to refuse by name.
  defp served(%{} = served) do
    read =
      for {key, form} <- served do
        case Vocabulary.fetch(@served_table, key) do
          {:ok, fact} -> {fact, fact(fact, form, [:delivery, :served, fact])}
          :error -> {key, decode(form, [:delivery, :served, key])}
        end
      end

    collected(read)
  end

  defp served(_other), do: {:error, [{[:delivery, :served], {:type, :map}}]}

  defp fact(fact, form, path) when fact in [:reduced_by, :ordered] and is_binary(form),
    do: word(@enum_table, form, path)

  defp fact(:resolution, form, _path) when is_binary(form) do
    case Vocabulary.fetch(@resolution_table, form) do
      {:ok, name} -> {:ok, name}
      :error -> {:ok, form}
    end
  end

  defp fact(:reduced_with, [name, count], _path) when is_binary(name), do: {:ok, {name, count}}

  defp fact(:window, %{} = box, path) when map_size(box) == 4 and not is_map_key(box, "$point") do
    with {:ok, values} <- decode(box, path) do
      keyed =
        for {key, value} <- values, into: %{} do
          case Vocabulary.fetch(@box_table, key) do
            {:ok, word} -> {word, value}
            :error -> {key, value}
          end
        end

      {:ok, keyed}
    end
  end

  defp fact(_fact, form, path), do: decode(form, path)

  defp origin(nil), do: {:ok, nil}

  defp origin(%{} = origin) do
    read =
      for {key, form} <- origin do
        case Vocabulary.fetch(@origin_table, key) do
          {:ok, word} -> {word, decode(form, [:delivery, :origin, word])}
          :error -> {key, decode(form, [:delivery, :origin, key])}
        end
      end

    collected(read)
  end

  defp origin(_other), do: {:error, [{[:delivery, :origin], {:type, :origin}}]}

  defp collected(read) do
    case for({_key, {:error, f}} <- read, fault <- f, do: fault) do
      [] -> {:ok, Map.new(for {key, {:ok, value}} <- read, do: {key, value})}
      faults -> {:error, faults}
    end
  end

  defp read_description(%{} = map) do
    {schema, rest} = Map.pop(map, "schema", :absent)
    {params, rest} = Map.pop(rest, "params", %{})

    read =
      for {key, form} <- rest do
        case Vocabulary.fetch(@description_table, key) do
          {:ok, :supports} -> {:supports, supports(form)}
          {:ok, word} -> {word, decode(form, [:description, word])}
          :error -> {key, {:ok, form}}
        end
      end

    results = [
      {:schema, description_schema(schema)},
      {:params, read_params(params)} | read
    ]

    with {:ok, fields} <- collected(results) do
      case Description.new(fields) do
        {:ok, description} ->
          {:ok, description}

        {:error, faults} ->
          {:error, for({path, r} <- faults, do: {[:description | path], r})}
      end
    end
  end

  defp read_description(_other), do: {:error, [{[:description], {:type, :map}}]}

  defp description_schema(:absent), do: {:error, [{[:description, :schema], :required}]}

  defp description_schema(form) do
    case Schema.from_map(form) do
      {:ok, schema} ->
        {:ok, schema}

      {:error, faults} ->
        {:error, for({path, r} <- faults, do: {[:description, :schema | path], r})}
    end
  end

  defp supports(forms) when is_proper_list(forms) do
    {:ok,
     Enum.map(forms, fn
       form when is_binary(form) ->
         case Vocabulary.fetch(@capability_table, form) do
           {:ok, capability} -> capability
           :error -> form
         end

       form ->
         form
     end)}
  end

  defp supports(other), do: {:ok, other}

  defp read_params(%{} = params) do
    params
    |> Enum.map(fn {name, form} ->
      {name, read_parameter(form, [:description, :params, name])}
    end)
    |> collected()
  end

  defp read_params(_other), do: {:error, [{[:description, :params], {:type, :map}}]}

  defp read_parameter(%{} = form, path) do
    read =
      for {key, value} <- form do
        case Vocabulary.fetch(@parameter_table, key) do
          {:ok, :type} -> {:type, parameter_type(value, path ++ [:type])}
          {:ok, word} -> {word, decode(value, path ++ [word])}
          :error -> {key, {:ok, value}}
        end
      end

    collected(read)
  end

  defp read_parameter(_other, path), do: {:error, [{path, {:type, :parameter}}]}

  defp parameter_type(type, path) when is_binary(type), do: word(@type_table, type, path)
  defp parameter_type(other, _path), do: {:ok, other}

  # A word of a closed table, or the fault naming the words it takes.
  defp word(table, form, path) do
    case Vocabulary.fetch(table, form) do
      {:ok, word} -> {:ok, word}
      :error -> {:error, [{path, {:enum, table |> Map.values() |> Enum.sort()}}]}
    end
  end

  @doc false
  # A form's term: `{:ok, term}`, or every tag it does not read, by path.
  def decode(form, path) do
    case decoded(form, path, []) do
      {term, []} -> {:ok, term}
      {_term, faults} -> {:error, Enum.reverse(faults)}
    end
  end

  defp decoded(list, path, acc) when is_proper_list(list) do
    list
    |> Enum.with_index()
    |> Enum.map_reduce(acc, fn {item, i}, acc -> decoded(item, path ++ [i], acc) end)
  end

  defp decoded(%{} = form, path, acc) when map_size(form) == 1 do
    case Map.to_list(form) do
      [{"$$" <> _ = key, value}] ->
        map(%{key => value}, path, acc)

      [{"$" <> _ = tag, payload}] ->
        case tagged(tag, payload, path) do
          {:ok, term} -> {term, acc}
          :error -> {nil, [{path, {:unknown_tag, tag}} | acc]}
        end

      _named ->
        map(form, path, acc)
    end
  end

  defp decoded(%{} = form, path, acc), do: map(form, path, acc)
  defp decoded(form, _path, acc), do: {form, acc}

  defp map(form, path, acc) do
    Enum.reduce(form, {%{}, acc}, fn
      {"$$" <> rest, value}, {map, acc} ->
        {value, acc} = decoded(value, path ++ ["$" <> rest], acc)
        {Map.put(map, "$" <> rest, value), acc}

      {"$" <> _ = tag, _value}, {map, acc} ->
        {map, [{path ++ [tag], {:unknown_tag, tag}} | acc]}

      {key, value}, {map, acc} ->
        {value, acc} = decoded(value, path ++ [key], acc)
        {Map.put(map, key, value), acc}
    end)
  end

  defp tagged("$time", iso, _path) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, time, 0} -> {:ok, time}
      _other -> :error
    end
  end

  defp tagged("$naive", iso, _path) when is_binary(iso), do: ok(NaiveDateTime.from_iso8601(iso))
  defp tagged("$date", iso, _path) when is_binary(iso), do: ok(Date.from_iso8601(iso))
  defp tagged("$duration", iso, _path) when is_binary(iso), do: ok(Duration.from_iso8601(iso))

  defp tagged("$point", [x, y], _path) when is_number(x) and is_number(y), do: {:ok, {x, y}}

  defp tagged(_tag, _payload, _path), do: :error

  defp ok({:ok, value}), do: {:ok, value}
  defp ok({:error, _reason}), do: :error

  @doc false
  def tags, do: @tags
end
