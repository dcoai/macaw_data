defmodule Macaw.Data.ReadersNeverRaiseTest do
  @moduledoc """
  No reader of untrusted input raises (spec/00 §5, macaw_data#130, #159). Over generated
  malformed input, each answers `{:ok, value}` or `{:error, faults}`, and its `!` twin
  raises `Macaw.Data.Error` holding exactly those faults. The input is of the type the
  reader takes, a list or a map, a keyword list of options, a binary, with the wrong shape
  inside it: an argument of the wrong type is a programming error, outside the rule.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Derived, Error, Fault, Format, Schema, Stack, Table, Window}
  alias Macaw.Data.Source.{Description, Finish, Push, Request}
  alias Macaw.Data.Test.Gen

  # A leaf of any kind, small: the shapes are the generators' work, not the values'.
  defp leaf do
    one_of([
      integer(),
      float(),
      boolean(),
      constant(nil),
      atom(:alphanumeric),
      string(:printable, max_length: 6),
      constant(~U[2026-01-01 00:00:00Z]),
      constant(~D[2026-01-01]),
      constant(:category),
      constant(make_ref())
    ])
  end

  # A list of the type a reader takes, with the wrong tail: `is_list/1` passes it, and
  # `Enum` raises on it (#184, #169). `ReadersImproperListsTest` makes each list of a valid
  # input improper on every run; here one reaches the shapes the generators make.
  defp improper_list do
    map({nonempty(list_of(leaf(), max_length: 2)), leaf()}, fn {list, tail} ->
      tail = if is_list(tail), do: :tail, else: tail
      tail = if tail == nil, do: :tail, else: tail
      list |> Enum.reverse() |> Enum.reduce(tail, &[&1 | &2])
    end)
  end

  defp value do
    one_of([
      leaf(),
      list_of(leaf(), max_length: 3),
      improper_list(),
      map_of(leaf(), leaf(), max_length: 2)
    ])
  end

  # A map form's value: the terms a decoded document holds. A struct, a tuple or a
  # reference in a map form raises inside macaw_layers' `Form.from_map/3` today, the
  # kernel's to refuse as a fault (dco-tek/macaw/macaw_layers#37).
  defp document_value do
    doc_leaf =
      one_of([integer(), float(), boolean(), constant(nil), string(:printable, max_length: 6)])

    one_of([
      doc_leaf,
      list_of(doc_leaf, max_length: 3),
      map_of(string(:alphanumeric, max_length: 4), doc_leaf, max_length: 2)
    ])
  end

  # Structs of every kind a map test passes: one that enumerates, one that enumerates as
  # pairs, one with fields that read as a description's keys, and plain values.
  defp structs do
    [
      ~U[2026-01-01 00:00:00Z],
      ~D[2026-01-01],
      1..2,
      MapSet.new([{"type", "number"}]),
      %URI{path: "type"}
    ]
  end

  # The descriptions a key's struct sits beside: none, and each one whose cross-checks read
  # another key (order: against status:, values: against order: and status:), so a struct
  # reaches every check on every run (#236).
  defp struct_companions do
    [
      %{},
      %{order: []},
      %{order: ["x"]},
      %{type: :category, values: ["x"]},
      %{type: :category, values: ["x"], order: ["x"]},
      %{type: :category, status: %{"x" => :good}, order: ["x"]}
    ]
  end

  defp name,
    do: one_of([atom(:alphanumeric), string(:alphanumeric, min_length: 1, max_length: 4)])

  defp pairs(keys),
    do: list_of(tuple({one_of([member_of(keys), leaf()]), value()}), max_length: 4)

  # A list of options: pairs keyed by a known key or another, and now and then no pair.
  defp options(keys),
    do: list_of(one_of([tuple({member_of(keys), value()}), leaf()]), max_length: 3)

  # A ceiling limit `Finish.ceiling/2` takes, so its budget is judged and not only its
  # options (#199).
  defp sound_limit, do: tuple({member_of([:host, :page]), positive_integer()})

  # The value twin's answer, and the twin raising exactly its faults.
  defp answers(value, bang) do
    case value.() do
      {:ok, _value} = ok ->
        ok

      {:error, faults} ->
        assert is_binary(Fault.sentence(faults))
        error = assert_raise Error, bang
        assert error.reason == faults
        error
    end
  end

  @tag verifies: "data-errors-readers"
  property "Table.new/2 answers columns of any shape as a table or faults" do
    types = Table.types() ++ [:bogus]

    check all(
            columns <-
              list_of(
                one_of([
                  tuple(
                    {name(), member_of(types), one_of([list_of(leaf(), max_length: 3), leaf()])}
                  ),
                  map_of(atom(:alphanumeric), leaf(), max_length: 2),
                  tuple({name(), member_of(types)}),
                  leaf()
                ]),
                max_length: 4
              ),
            opts <- options([:origin])
          ) do
      answers(fn -> Table.new(columns, opts) end, fn -> Table.new!(columns, opts) end)
    end
  end

  @tag verifies: "data-errors-readers"
  property "Table.from/2 answers any source and any types: as a table or faults" do
    check all(
            source <-
              one_of([
                value(),
                list_of(map_of(name(), leaf(), max_length: 3), max_length: 3),
                map_of(name(), one_of([list_of(leaf(), max_length: 3), leaf()]), max_length: 3)
              ]),
            opts <- options([:types])
          ) do
      answers(fn -> Table.from(source, opts) end, fn -> Table.from!(source, opts) end)
    end
  end

  # A table's rows by index (#205): any list of indexes, of any term, or none.
  @tag verifies: "data-errors-readers"
  property "Table.rows_at/2 answers any indexes as rows or faults" do
    table = Table.new!([{"t", :number, [1, 2, 3]}, {"x", :term, [:a, {:b}, nil]}])

    check all(
            indexes <- one_of([list_of(one_of([integer(-2..5), leaf()]), max_length: 6), value()])
          ) do
      with {:ok, rows} <-
             answers(fn -> Table.rows_at(table, indexes) end, fn ->
               Table.rows_at!(table, indexes)
             end) do
        assert rows == Enum.map(indexes, &Table.row(table, &1))
      end
    end
  end

  # A column's packed readers (#318): any name and any range of any term. `window/4`
  # answers its pieces or the range's faults; the others, which take no range, answer a
  # value for any name, `nil` for one the table does not have.
  @tag verifies: "data-errors-readers"
  property "Table.window/4 answers any range as pieces or faults, the other packed readers any name" do
    table =
      Table.new!([
        {"t", :number, [1, nil, 3.5]},
        {"s", :text, ["a", nil, "b"]},
        {"x", :term, [:a, {:b}, nil]}
      ])

    check all(
            name <- one_of([member_of(["t", "s", "x"]), leaf()]),
            first <- one_of([integer(-2..5), leaf()]),
            count <- one_of([integer(-2..5), leaf()])
          ) do
      with {:ok, pieces} <-
             answers(fn -> Table.window(table, name, first, count) end, fn ->
               Table.window!(table, name, first, count)
             end) do
        assert pieces == nil == (Table.column(table, name) == nil)
      end

      case Table.column(table, name) do
        nil ->
          assert Table.packed(table, name) == nil
          assert Table.fold_column(table, name, [], &[&1 | &2]) == nil
          assert Table.count_valid(table, name) == nil
          assert Table.extent(table, name) == nil

        column ->
          assert [_ | _] = Table.packed(table, name)
          assert Table.fold_column(table, name, [], &[&1 | &2]) == Enum.reverse(column)
          assert Table.count_valid(table, name) == Enum.count(column, &(&1 != nil))
          extent = Table.extent(table, name)
          assert extent == nil or is_tuple(extent)
      end
    end
  end

  # A tensor of rank 1 to 3: rank 3 is refused.
  defp tensor do
    bind(integer(1..3), fn rank ->
      map(list_of(integer(1..2), length: rank), &Nx.iota(List.to_tuple(&1)))
    end)
  end

  # The readers of a caller's source besides from/2 (#161): each answers source/1's faults.
  @tag verifies: "data-errors-readers"
  property "column_types/1, time_columns/1 and Stack.generate/2 answer any source or faults" do
    stack = Stack.new() |> Stack.keys([:a, "b"])

    check all(
            source <-
              one_of([
                value(),
                list_of(one_of([map_of(name(), leaf(), max_length: 3), leaf()]), max_length: 3),
                list_of(tuple({leaf(), leaf()}), max_length: 3),
                map_of(name(), one_of([list_of(leaf(), max_length: 3), leaf()]), max_length: 3),
                tensor()
              ])
          ) do
      refused =
        case Table.source(source) do
          :ok -> nil
          {:error, faults} -> {:error, faults}
        end

      for {value, bang} <- [
            {fn -> Table.column_types(source) end, fn -> Table.column_types!(source) end},
            {fn -> Table.time_columns(source) end, fn -> Table.time_columns!(source) end},
            {fn -> Stack.generate(stack, source) end, fn -> Stack.generate!(stack, source) end}
          ] do
        answer = answers(value, bang)
        if refused, do: assert(match?(%Error{}, answer) and {:error, answer.reason} == refused)
      end
    end
  end

  # The stack's own keys, so a value reaches its arithmetic on every run (#178): a raise
  # here fails on every seed, where rows of generated names reached it now and then.
  defp reading do
    one_of([
      leaf(),
      integer(),
      float(),
      member_of([1.0e308, -1.0e308, 1.7976931348623157e308, 5.0e-324, 10 ** 400, -(10 ** 400)])
    ])
  end

  @tag verifies: "operations-stack-values"
  property "Stack.generate/2 answers any value under its own keys, whatever its order and offset" do
    orders = [:none, :reverse, :ascending, :descending, :insideout, {:keys, ["b"]}]
    offsets = [:none, :expand, :diverging, :silhouette, :wiggle]

    check all(
            keys <- member_of([[:a], [:a, "b"], [:a, "b", :c]]),
            order <- member_of(orders),
            offset <- member_of(offsets),
            own <- boolean(),
            rows <-
              list_of(fixed_map(%{:a => reading(), "b" => reading(), :c => reading()}),
                max_length: 3
              )
          ) do
      stack = Stack.new() |> Stack.keys(keys) |> Stack.order(order) |> Stack.offset(offset)
      stack = if own, do: Stack.value(stack, &Table.get(&1, &2)), else: stack

      answers(fn -> Stack.generate(stack, rows) end, fn -> Stack.generate!(stack, rows) end)
      answers(fn -> Stack.stacked(stack, rows) end, fn -> Stack.stacked!(stack, rows) end)
    end
  end

  @tag verifies: "data-errors-readers"
  property "Schema.new/1, from_map/1 and from_json/2 answer any document as a schema or faults" do
    keys = Schema.attributes()

    check all(
            fields <-
              map_of(
                name(),
                one_of([
                  Gen.map_of(one_of([member_of(keys), leaf()]), value(), max_length: 3),
                  leaf()
                ]),
                max_length: 3
              ),
            pairs <-
              list_of(one_of([tuple({leaf(), value()}), list_of(value(), max_length: 2), leaf()]),
                max_length: 3
              ),
            json <-
              one_of([
                string(:printable, max_length: 20),
                member_of([
                  ~s({"$version": 1, "fields": []}),
                  ~s({"fields": {"a": 1}}),
                  ~s([["a", {"type": 3}]]),
                  "[1, {",
                  "null"
                ])
              ]),
            named <- string(:alphanumeric, min_length: 1, max_length: 4),
            struct <- member_of(structs())
          ) do
      # On every run, not when a pair happens to be a binary name then a struct (#182).
      assert Schema.from_map([[named, struct]]) ==
               {:error, [{[named], {:type, :description}}]}

      assert {:error, [_ | _] = in_values} =
               Schema.from_map([[named, %{"type" => "category", "values" => [struct]}]])

      assert {[named, :values], {:type, :values}} in in_values

      # A struct at every key, beside the keys whose cross-checks read another (#236): the
      # generated descriptions draw a struct at :status about once in 40, and order: or
      # values: beside it rarer still, so seed 112837 was the first to reach it.
      for key <- keys, companion <- struct_companions() do
        description = Map.put(companion, key, struct)

        answers(fn -> Schema.new(%{named => description}) end, fn ->
          Schema.new!(%{named => description})
        end)

        answers(fn -> Schema.from_map([[named, description]]) end, fn ->
          Schema.from_map!([[named, description]])
        end)
      end

      answers(fn -> Schema.new(fields) end, fn -> Schema.new!(fields) end)

      answers(fn -> Schema.from_map(pairs) end, fn -> Schema.from_map!(pairs) end)
      answers(fn -> Schema.from_json(json) end, fn -> Schema.from_json!(json) end)
    end
  end

  @tag verifies: "data-errors-readers"
  property "Description.new/1 and Request.new/1 answer any fields as a value or faults" do
    description = [
      :schema,
      :params,
      :supports,
      :viewer_independent,
      :lateness,
      :idle_after,
      :chunk_span
    ]

    request = [
      :window,
      :box,
      :region,
      :latest,
      :order,
      :budget,
      :as_of,
      :viewer,
      :now,
      :subscription
    ]

    check all(
            d <-
              one_of([
                pairs(description),
                Gen.map_of(member_of(description), value(), max_length: 3)
              ]),
            r <-
              one_of([
                list_of(one_of([tuple({member_of(request), value()}), leaf()]), max_length: 4),
                Gen.map_of(member_of(request), value(), max_length: 3)
              ])
          ) do
      answers(fn -> Description.new(d) end, fn -> Description.new!(d) end)
      answers(fn -> Request.new(r) end, fn -> Request.new!(r) end)
    end
  end

  # The schemas a window is checked against: each kind of window field, none, and one
  # declaring an identity, so every axis reaches its checks (macaw_data#295).
  defp window_schemas do
    [
      Schema.new!(%{t: %{type: :number, window: true}, v: %{type: :number}}),
      Schema.new!(%{
        t: %{type: :time, window: true},
        id: %{type: :category, identity: true},
        v: %{type: :number}
      }),
      Schema.new!(%{p: %{type: :point, window: true}, v: %{type: :number}}),
      Schema.new!(%{v: %{type: :number}})
    ]
  end

  # A region of any shape: a map of names, or of other terms, to pairs or other values.
  defp region do
    one_of([
      value(),
      Gen.map_of(
        one_of([member_of([:t, :v, :id, :p, "t"]), name(), leaf()]),
        one_of([value(), list_of(leaf(), length: 2)]),
        max_length: 3
      )
    ])
  end

  @tag verifies: "data-errors-readers"
  property "Window.check/2 answers any axes or request as :ok or faults" do
    axes = [:window, :box, :region, :latest, :order]

    check all(
            schema <- member_of(window_schemas()),
            given <-
              Gen.map_of(
                one_of([member_of(axes), leaf()]),
                one_of([value(), region(), list_of(leaf(), length: 2)]),
                max_length: 4
              ),
            region <- region()
          ) do
      for axes <- [given, Map.put(given, :region, region)] do
        request = struct(Request, Map.take(axes, axes(axes)))

        for answer <- [Window.check(axes, schema), Window.check(request, schema)] do
          case answer do
            :ok -> :ok
            {:error, [_ | _] = faults} -> assert is_binary(Fault.sentence(faults))
          end
        end
      end
    end
  end

  defp axes(given),
    do: Enum.filter(Map.keys(given), &(&1 in [:window, :box, :region, :latest, :order]))

  @tag verifies: "data-errors-readers"
  property "Derived.new/1 and from_map/2 answer any source as a derived source or faults" do
    keys = [:id, :from, :schema, :elixir, :function, :per, :input]

    check all(
            source <- one_of([pairs(keys), Gen.map_of(member_of(keys), value(), max_length: 4)]),
            document <-
              Gen.map_of(
                member_of(["$version", "id", "from", "schema", "elixir", "per", "input", "x"]),
                document_value(),
                max_length: 4
              )
          ) do
      answers(fn -> Derived.new(source) end, fn -> Derived.new!(source) end)

      answers(fn -> Derived.from_map(document) end, fn -> Derived.from_map!(document) end)
    end
  end

  @tag verifies: ["data-errors-readers", "push-options"]
  property "Push.new/3 and Finish.ceiling/2 answer any options as a value or faults" do
    check all(
            name <- leaf(),
            push <- options([:cache, :limit, :lateness, :chunk_span]),
            budget <- leaf(),
            ceiling <- one_of([options([:host, :page]), list_of(sound_limit(), length: 1..2)])
          ) do
      answers(fn -> Push.new(name, make_ref(), push) end, fn ->
        Push.new!(name, make_ref(), push)
      end)

      # What new/3 accepts works: its options never raise from what uses them (#177).
      with {:ok, %Push{} = accepted} <- Push.new(name, make_ref(), push) do
        for fields <- [%{"t" => %{type: :number, window: true}}, %{"t" => %{type: :number}}] do
          schema = Schema.new!(fields)
          rows = [%{"t" => 1}, %{"t" => 2}]
          claim = [position: 0, complete_until: 1, resolution: 1]
          snapshot = Macaw.Data.Delivery.new!(rows, schema: schema.version, served: claim)

          increment =
            Macaw.Data.Delivery.new!([%{"t" => 3}],
              schema: schema.version,
              served: [resolution: 1]
            )

          pushed =
            accepted
            |> Push.snapshot(snapshot)
            |> Push.receive(Push.increment_message(accepted.ref, 1, increment))
            |> elem(1)
            |> Push.drain(fn _name -> {:ok, schema} end)

          assert {:ok, %Push{}} = Push.trim(pushed, 1)
        end
      end

      # What it answers is a budget: a positive integer at most the effective limit (#199).
      with {:ok, {answer, _clamped?}} <-
             answers(fn -> Finish.ceiling(budget, ceiling) end, fn ->
               Finish.ceiling!(budget, ceiling)
             end) do
        limit = min(ceiling[:host], ceiling[:page] || ceiling[:host])
        assert is_integer(answer) and answer > 0 and answer <= limit
      end
    end
  end

  # A specifier from the grammar's own characters, so most read and some do not (#251).
  @specifier_characters String.graphemes("<>=^+-( $#019,.~efgrs%pdboxXcnq*€")

  defp specifier do
    one_of([
      leaf(),
      map(list_of(member_of(@specifier_characters), max_length: 8), &Enum.join/1),
      map(
        list_of(member_of(~w(%Y %m %d %e %L %p %U %w %Z %z %Q % %% x é)), max_length: 6),
        &Enum.join/1
      )
    ])
  end

  @tag verifies: "data-errors-readers"
  property "Format.parse/2, parse_time/2 and Format.Locale.new/1 answer any text and fields as a value or faults" do
    keys =
      [:decimal, :thousands, :grouping, :currency, :minus, :nan, :percent, :symbols, :locale] ++
        [:periods, :days, :short_days, :months, :short_months]

    check all(
            text <- specifier(),
            opts <- options([:locale]),
            fields <- one_of([pairs(keys), Gen.map_of(member_of(keys), value(), max_length: 3)]),
            symbols <-
              Gen.map_of(one_of([member_of(~w(USD EUR ZZZ)), leaf()]), leaf(), max_length: 2)
          ) do
      with {:ok, format} <-
             answers(fn -> Format.parse(text, opts) end, fn -> Format.parse!(text, opts) end) do
        # What parse/2 accepts writes any value without raising.
        for value <- [1, -1.5, 0, 10 ** 400, nil, "x"],
            do: assert(is_binary(Format.number(format, value)))
      end

      answers(fn -> Format.Locale.new(fields) end, fn -> Format.Locale.new!(fields) end)

      measure_opts = [:precision, :system, :style, :notation, :domain, :format, :locale]

      for measure <- [%{unit: text}, %{quantity: text}, %{unit: "By"}, %{}, text] do
        with {:ok, format} <-
               answers(fn -> Format.for_measure(measure, options(measure_opts)) end, fn ->
                 Format.for_measure!(measure, options(measure_opts))
               end) do
          for value <- [0, -1.5, 10 ** 400, nil],
              do: assert(is_binary(Format.measure(format, value)))
        end
      end

      with {:ok, time} <-
             answers(fn -> Format.parse_time(text, opts) end, fn ->
               Format.parse_time!(text, opts)
             end) do
        # What parse_time/2 accepts writes any value without raising.
        for value <- [~U[2026-01-01 00:00:00Z], ~D[2026-01-01], -1, 10 ** 30, nil],
            do: assert(is_binary(Format.time(time, value)))
      end

      with {:ok, locale} <-
             answers(fn -> Format.Locale.new(symbols: symbols) end, fn ->
               Format.Locale.new!(symbols: symbols)
             end) do
        assert {:ok, %Format{}} = Format.parse(",.2f", locale: locale)
      end
    end
  end

  @tag verifies: "data-errors-readers"
  property "Source.Signal.new/3 answers any kind, fields and options as a value or faults" do
    alias Macaw.Data.Source.Signal

    keys = [:window, :period, :min, :max, :seed, :describe, :tick, :every, :origin, :limit]

    check all(
            kind <- one_of([member_of(Signal.kinds()), leaf()]),
            fields <-
              one_of([list_of(one_of([atom(:alphanumeric), leaf()]), max_length: 4), leaf()]),
            opts <- options(keys)
          ) do
      with {:ok, signal} <-
             answers(fn -> Signal.new(kind, fields, opts) end, fn ->
               Signal.new!(kind, fields, opts)
             end) do
        assert is_list(Signal.rows(signal, 3))
      end
    end
  end

  @tag verifies: "data-errors-readers"
  property "Source.Static.new/2 answers any rows and options as a value or faults" do
    alias Macaw.Data.Source.Static

    keys = [:schema, :names, :params, :viewer_independent, :lateness, :idle_after, :chunk_span]
    schema = Schema.new!(%{"t" => %{type: :number, window: true}, "v" => %{type: :number}})

    check all(
            rows <-
              one_of([
                list_of(Gen.map_of(member_of([:t, :v, "t", :w]), leaf(), max_length: 3),
                  max_length: 3
                ),
                list_of(tuple({leaf(), leaf()}), max_length: 3),
                Gen.map_of(member_of(["t", "v"]), list_of(leaf(), max_length: 3), max_length: 2),
                value()
              ]),
            opts <- options(keys),
            given <- member_of([schema, Schema.to_map(schema), schema.fields, nil])
          ) do
      opts = if is_list(opts) and given != nil, do: [{:schema, given} | opts], else: opts

      with {:ok, static} <-
             answers(fn -> Static.new(rows, opts) end, fn -> Static.new!(rows, opts) end) do
        assert {:ok, _description} = Macaw.Data.Source.describe(static, nil)
      end
    end
  end

  @tag verifies: "data-errors-readers"
  property "Source.Static.capture/2 answers any delivery and description as a value or faults" do
    alias Macaw.Data.{Delivery, Source}
    alias Macaw.Data.Source.{Signal, Static}

    signal = Signal.new!(:sine, [:t, :v], tick: 20)
    {:ok, description} = Source.describe(signal, nil)

    {:ok, delivery} =
      Source.fetch(signal, description, Request.new!(now: ~U[2026-01-01 00:00:00Z]))

    check all(
            d <-
              one_of([
                constant(delivery),
                map(
                  tuple({value(), value(), value(), value(), value(), value(), value()}),
                  fn {rows, served, names, types, schema, origin, retracted} ->
                    %Delivery{
                      rows: rows,
                      served: served,
                      names: names,
                      types: types,
                      schema: schema,
                      origin: origin,
                      retracted: retracted
                    }
                  end
                ),
                map(map_of(atom(:alphanumeric), leaf(), max_length: 2), fn served ->
                  %{delivery | served: Map.merge(delivery.served, served)}
                end),
                map(
                  list_of(Gen.map_of(member_of(["t", "v", "x"]), leaf(), max_length: 2),
                    max_length: 3
                  ),
                  fn rows ->
                    %{delivery | rows: rows}
                  end
                ),
                value()
              ]),
            desc <-
              one_of([
                constant(description),
                map(tuple({value(), value(), value()}), fn {schema, params, span} ->
                  %{description | params: params, chunk_span: span}
                  |> Map.put(:schema, if(is_map(schema), do: description.schema, else: schema))
                end),
                value()
              ])
          ) do
      with {:ok, static} <-
             answers(fn -> Static.capture(d, desc) end, fn -> Static.capture!(d, desc) end) do
        assert {:ok, _delivery} =
                 Source.fetch(
                   static,
                   static.description,
                   Request.new!(now: ~U[2026-01-01 00:00:00Z])
                 )
      end
    end
  end

  @tag verifies: "data-errors-readers"
  property "Source.Static.from_map/2 and from_json/2 answer any document as a source or faults" do
    alias Macaw.Data.Source.{Signal, Static}

    {:ok, rows} = Static.to_map(Static.new!([%{"t" => 1, "v" => 2.5}, %{"t" => 2, "v" => nil}]))

    signal = Signal.new!(:sine, [:t, :v], tick: 20)
    {:ok, description} = Macaw.Data.Source.describe(signal, nil)

    {:ok, delivery} =
      Macaw.Data.Source.fetch(signal, description, Request.new!(now: ~U[2026-01-01 00:00:00Z]))

    {:ok, captured} = Static.to_map(Static.capture!(delivery, description))

    paths = [
      ["captured"],
      ["delivery"],
      ["delivery", "columns"],
      ["delivery", "served"],
      ["delivery", "served", "window"],
      ["delivery", "served", "reduced_with"],
      ["delivery", "served", "resolution"],
      ["delivery", "origin"],
      ["delivery", "schema"],
      ["description"],
      ["description", "schema"],
      ["description", "params"],
      ["description", "supports"],
      ["description", "chunk_span"]
    ]

    tagged =
      map(
        tuple(
          {member_of(~w($time $naive $date $duration $point $rgb $color $nope $$x)),
           document_value()}
        ),
        fn {tag, payload} -> %{tag => payload} end
      )

    check all(
            base <- member_of([rows, captured]),
            path <- member_of(paths),
            replacement <- one_of([document_value(), tagged, list_of(tagged, max_length: 2)]),
            extra <-
              Gen.map_of(string(:alphanumeric, max_length: 3), document_value(), max_length: 2),
            json <-
              one_of([
                string(:printable, max_length: 20),
                member_of([
                  ~s({"$version": 1}),
                  ~s({"$version": 2, "captured": true}),
                  "[1, {",
                  "null"
                ])
              ])
          ) do
      map = put_in(base, path, replacement)
      answers(fn -> Static.from_map(map) end, fn -> Static.from_map!(map) end)

      merged = Map.merge(base, extra)
      answers(fn -> Static.from_map(merged) end, fn -> Static.from_map!(merged) end)

      written = JSON.encode!(map)
      answers(fn -> Static.from_json(written) end, fn -> Static.from_json!(written) end)
      answers(fn -> Static.from_json(json) end, fn -> Static.from_json!(json) end)
    end
  end

  @tag verifies: "data-errors-readers"
  property "Source.Combined.new/2 answers any parts and options as a value or faults" do
    alias Macaw.Data.Source.{Combined, Signal}

    signal = Signal.new!(:sine, [:t, :v])

    check all(
            parts <-
              one_of([
                list_of(one_of([constant(signal), tuple({constant(signal), leaf()}), leaf()]),
                  max_length: 3
                ),
                leaf()
              ]),
            opts <- options([:parts])
          ) do
      answers(fn -> Combined.new(parts, opts) end, fn -> Combined.new!(parts, opts) end)
    end
  end

  @tag verifies: "data-errors-readers"
  property "Source.Telemetry.start_link/1 answers any options and definitions as a value or faults" do
    alias Macaw.Data.Source.Telemetry

    definitions = [
      Elixir.Telemetry.Metrics.last_value("macaw_data_readers.gauge.value"),
      Elixir.Telemetry.Metrics.counter("macaw_data_readers.gauge.count",
        reporter_options: [macaw: []]
      )
    ]

    check all(
            metrics <-
              one_of([list_of(one_of([member_of(definitions), leaf()]), max_length: 3), leaf()]),
            opts <- options([:keep, :every, :clock, :facts_key])
          ) do
      opts = if is_list(opts), do: [{:metrics, metrics} | opts], else: opts

      case answers(fn -> Telemetry.start_link(opts) end, fn -> Telemetry.start_link!(opts) end) do
        {:ok, pid} -> GenServer.stop(pid)
        _error -> :ok
      end
    end
  end

  @tag verifies: "data-errors-readers"
  property "Monitor.new/3 answers any sources, readers and options as a value or faults" do
    alias Macaw.Data.Monitor
    alias Macaw.Data.Source.Signal

    signal = Signal.new!(:sine, [:t, :v])

    check all(
            sources <-
              one_of([
                Gen.map_of(
                  member_of([:a, :b]),
                  one_of([constant(signal), tuple({constant(signal), leaf()}), leaf()]),
                  max_length: 2
                ),
                leaf()
              ]),
            readers <-
              one_of([
                map_of(
                  leaf(),
                  one_of([
                    fixed_list([
                      tuple({constant(:source), member_of([:a, :b, :c])}),
                      tuple(
                        {constant(:ask), options([:window, :budget, :reduce, :latest, :nope])}
                      )
                    ]),
                    leaf()
                  ]),
                  max_length: 2
                ),
                leaf()
              ]),
            opts <- options([:every, :backoff_max, :stale_after, :limit])
          ) do
      with {:ok, monitor} <-
             answers(fn -> Monitor.new(sources, readers, opts) end, fn ->
               Monitor.new!(sources, readers, opts)
             end) do
        assert {:ok, _} = Monitor.tick(monitor, now: 0, at: ~U[2026-01-01 00:00:00Z])
      end
    end
  end

  # A reader's request for the monitor's pull and push sources: mostly fields they can
  # answer, each now and then of the wrong shape.
  defp monitor_ask do
    fields = [
      window: one_of([constant(nil), tuple({integer(0..40), integer(0..40)}), leaf()]),
      order: member_of([[{:v, :desc}], [{:t, :asc}], [{:v, :asc}], [{:w, :asc}], :v]),
      budget: one_of([constant(nil), integer(1..60), leaf()]),
      reduce: member_of([:none, {:m4, 5}, :nope]),
      latest: boolean()
    ]

    gen all(
          keys <- list_of(member_of(Keyword.keys(fields)), max_length: 3),
          values <- fixed_list(for key <- Enum.uniq(keys), do: fields[key])
        ) do
      Enum.zip(Enum.uniq(keys), values)
      |> Enum.map(fn
        {:window, {from, to}} -> {:window, [min(from, to), max(from, to)]}
        field -> field
      end)
    end
  end

  # One owner's call between turns: a reader put, dropped or moved to a new pool, a
  # budget moved, a refetch asked, a source failing or answering again, or a turn.
  defp monitor_call do
    reader = member_of([:a, :b, :c, :d])

    one_of([
      tuple({constant(:put), reader, member_of([:p, :q, :r, :z]), monitor_ask()}),
      tuple({constant(:remove), reader}),
      tuple({constant(:ask), Gen.map_of(reader, monitor_ask(), min_length: 1, max_length: 3)}),
      tuple(
        {constant(:budget), Gen.map_of(reader, one_of([integer(1..60), leaf()]), max_length: 2)}
      ),
      constant(:refetch),
      tuple({constant(:fail), member_of([:q, :r]), boolean()}),
      tuple({constant(:tick), integer(0..2_000)}),
      tuple({constant(:tick), integer(0..2_000)})
    ])
  end

  @tag verifies: "data-errors-readers"
  property "Monitor answers readers put, dropped, moved, sorted and re-windowed after the first description" do
    alias Macaw.Data.Monitor
    alias Macaw.Data.Source.Signal
    alias Macaw.Data.Test.Scripted

    schema = Schema.new!(%{t: %{type: :number, window: true}, v: %{type: :number}})
    rows = for t <- 0..40, do: %{t: t, v: rem(t * 7, 11)}
    at = ~U[2026-01-01 00:00:00Z]

    check all(
            calls <- list_of(monitor_call(), max_length: 12),
            first <-
              Gen.map_of(member_of([:a, :b, :c]), monitor_ask(), min_length: 1, max_length: 3)
          ) do
      {pushing, push_agent} = Scripted.new(schema: schema, supports: [:window, :push], rows: rows)
      {pulled, pull_agent} = Scripted.new(schema: schema, rows: rows)
      agents = %{q: push_agent, r: pull_agent}
      sources = %{p: Signal.new!(:sine, [:t, :v], tick: 40), q: pushing, r: pulled}
      sources_of = Stream.cycle([:p, :q, :r])

      readers =
        first
        |> Enum.zip(sources_of)
        |> Map.new(fn {{name, ask}, source} -> {name, [source: source, ask: ask]} end)

      monitor =
        case Monitor.new(sources, readers) do
          {:ok, monitor} -> monitor
          {:error, _faults} -> Monitor.new!(sources, %{})
        end

      monitor = monitor |> Monitor.tick!(now: 0, at: at) |> Scripted.drain()

      {monitor, _now} =
        Enum.reduce(calls, {monitor, 0}, fn call, {monitor, now} ->
          {monitor, now} = called(monitor, call, now, agents, at)
          assert_described_pools_hold(monitor)
          assert is_map(Monitor.deliveries(monitor))
          assert is_map(Monitor.held(monitor))
          assert is_map(Monitor.status(monitor))
          assert is_map(Monitor.errors(monitor))
          assert Monitor.share(monitor) == monitor
          {monitor, now}
        end)

      assert Monitor.stop(monitor) == :ok
    end
  end

  defp called(monitor, {:put, name, source, ask}, now, _agents, _at),
    do:
      {kept(Macaw.Data.Monitor.put_reader(monitor, name, source: source, ask: ask), monitor), now}

  defp called(monitor, {:remove, name}, now, _agents, _at),
    do: {Macaw.Data.Monitor.remove_reader(monitor, name), now}

  defp called(monitor, {:ask, asks}, now, _agents, _at),
    do: {kept(Macaw.Data.Monitor.ask(monitor, asks), monitor), now}

  defp called(monitor, {:budget, budgets}, now, _agents, _at),
    do: {kept(Macaw.Data.Monitor.budget(monitor, budgets), monitor), now}

  defp called(monitor, :refetch, now, _agents, _at),
    do: {Macaw.Data.Monitor.refetch(monitor), now}

  defp called(monitor, {:fail, source, failing?}, now, agents, _at) do
    Macaw.Data.Test.Scripted.set(agents[source], error: if(failing?, do: :unavailable))
    {monitor, now}
  end

  defp called(monitor, {:tick, step}, now, _agents, at) do
    now = now + step
    assert {:ok, monitor} = Macaw.Data.Monitor.tick(monitor, now: now, at: at)
    {Macaw.Data.Test.Scripted.drain(monitor), now}
  end

  defp kept({:ok, monitor}, _was), do: monitor

  defp kept({:error, faults}, was) do
    assert is_binary(Fault.sentence(faults))
    was
  end

  # The recurrence guard of #330: every pool of a described source holds a push merge,
  # whenever the pool was made.
  defp assert_described_pools_hold(monitor) do
    for {_key, pool} <- monitor.pools, monitor.sources[pool.source].description != nil do
      assert %Push{} = pool.push
    end
  end

  # The readers spec/00 §5 names, from the sentence itself, so neither can move alone
  # (#185): one that answers values has a twin at its arity, raising exactly its faults.
  defp named_readers do
    {:ok, spec} = File.read("spec/00-overview.md")
    [_before, rest] = String.split(spec, "**No reader of untrusted input raises**", parts: 2)
    [sentence, _after] = String.split(rest, "Each answers `{:ok, value}`", parts: 2)

    for [_all, module, name, arity] <- Regex.scan(~r/`([A-Z][\w.]*)\.(\w+)\/(\d)`/, sentence) do
      {Module.concat(Macaw.Data, module), String.to_atom(name), String.to_integer(arity)}
    end
  end

  @tag verifies: "data-errors-readers"
  test "every reader spec/00 §5 names exports its ! twin at its arity" do
    readers = named_readers()
    assert length(readers) == 37

    for {module, name, arity} <- readers do
      assert Code.ensure_loaded?(module), inspect(module)
      assert function_exported?(module, name, arity), inspect({module, name, arity})

      assert function_exported?(module, :"#{name}!", arity),
             "#{inspect(module)}.#{name}!/#{arity} is named by spec/00 §5 and is not exported"
    end
  end

  @tag verifies: "data-errors-readers"
  test "the four twins added raise the faults their readers answer" do
    bad = [[1 | 2]]

    assert_twin(Schema.from_map(bad), fn -> Schema.from_map!(bad) end)
    assert_twin(Schema.from_json("[1, {"), fn -> Schema.from_json!("[1, {") end)
    assert_twin(Table.from(:nope), fn -> Table.from!(:nope) end)
    assert_twin(Derived.from_map(%{"id" => 3}), fn -> Derived.from_map!(%{"id" => 3}) end)

    assert %Schema{} = Schema.from_map!([["a", %{"type" => "number"}]])

    assert %Schema{} =
             Schema.from_json!(~s({"$version": 1, "fields": [["a", {"type": "number"}]]}))

    assert %Table{} = Table.from!([%{"a" => 1}])
    assert %Table{} = table = Table.from!(%{"a" => [1, 2]}, types: %{"a" => :number})
    assert Table.size(table) == 2
    assert Table.from!(table) == table
  end

  defp assert_twin({:error, [_ | _] = faults}, bang) do
    error = assert_raise Error, bang
    assert error.reason == faults
    refute Exception.message(error) =~ "{:"
  end

  @tag verifies: "data-errors-readers"
  test "what the properties found answers its fault: non-pair fields, a struct, types: that is no map" do
    now = ~U[2026-01-01 00:00:00Z]
    assert Request.new([{:now, now}, :budget]) == {:error, [{[], {:type, :keyword}}]}
    assert Request.new(now) == {:error, [{[], {:type, :keyword}}]}
    assert Request.new(now: now, region: now) == {:error, [{[:region], {:type, :region}}]}
    assert Description.new([1, 2]) == {:error, [{[], {:type, :keyword}}]}
    assert Table.from([%{v: 1}], types: [v: :number]) == {:error, [{[:types], {:type, :map}}]}
    assert Table.from([%{v: 1}], typo: %{}) == {:error, [{[:typo], :unknown_key}]}

    delivery = Macaw.Data.Delivery.new!([%{v: 1}])

    assert Macaw.Data.Delivery.table(delivery, types: [v: :number]) ==
             {:error, [{[:types], {:type, :map}}]}

    assert Fault.sentence([{[make_ref()], :required}]) =~ ~r/^#Reference<.*>: is required$/
  end
end
