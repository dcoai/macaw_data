defmodule Macaw.Data.SourceStaticTest do
  @moduledoc "A source of fixed data (spec/01 §10.4): rows written once and served as they are."
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Schema, Source, Table}
  alias Macaw.Data.Source.{Conformance, Finish, Request, Static}

  doctest Static

  @now ~U[2026-11-16 00:00:00Z]

  @rows [
    %{t: ~U[2026-11-16 00:00:00Z], host: "a", load: 0.5},
    %{t: ~U[2026-11-16 00:01:00Z], host: "b", load: 0.75},
    %{t: ~U[2026-11-16 00:02:00Z], host: "a", load: nil},
    %{t: ~U[2026-11-16 00:03:00Z], host: "b", load: 1.25}
  ]

  use Conformance,
    name: "Static rows, inferred",
    source: Macaw.Data.Source.Static.new!(@rows),
    requests: [
      [],
      [window: [~U[2026-11-16 00:01:00Z], ~U[2026-11-16 00:02:00Z]]],
      [window: [nil, ~U[2026-11-16 00:01:00Z]], order: [{"load", :desc}]]
    ]

  use Conformance,
    name: "Static tuples with names",
    source: Macaw.Data.Source.Static.new!([{1, 10}, {2, 20}, {3, nil}], names: ["x", "y"])

  use Conformance,
    name: "Static columns under a schema, with parameters",
    source:
      Macaw.Data.Source.Static.new!(%{"x" => [1, 2, 3], "k" => ["a", "b", "a"]},
        schema: %{
          "x" => %{type: :number, window: true},
          "k" => %{type: :category, identity: true}
        },
        params: %{"unit" => %{type: :text, default: nil}},
        chunk_span: 100
      ),
    requests: [[], [window: [2, 3]], [latest: true], [params: %{"unit" => "s"}]]

  use Conformance,
    name: "Static table",
    source:
      Macaw.Data.Source.Static.new!(
        Macaw.Data.Table.new!([{"t", :number, [1, 2, 3, 4]}, {"v", :number, [4, 3, nil, 1]}]),
        schema: [["t", %{"type" => "number", "window" => true}], ["v", %{"type" => "number"}]]
      ),
    requests: [[], [window: [2, nil]]]

  defp request(fields), do: Request.new!(Keyword.put_new(fields, :now, @now))

  defp fetched(static, fields \\ []) do
    {:ok, description} = Source.describe(static, nil)
    Source.fetch(static, description, request(fields))
  end

  @tag verifies: "static-new"
  test "rows of every shape a delivery takes, under a schema given or inferred" do
    columns = %{"t" => [1, 2], "v" => [3.5, nil]}
    keyword = [t: [1, 2], v: [3.5, nil]]
    table = Table.from!(columns)
    tuples = [{1, 3.5}, {2, nil}]
    schema = Schema.new!(%{"t" => %{type: :number, window: true}, "v" => %{type: :number}})

    for {rows, opts} <- [
          {[%{t: 1, v: 3.5}, %{t: 2, v: nil}], []},
          {columns, []},
          {keyword, []},
          {table, []},
          {tuples, [names: [:t, :v]]}
        ],
        given <- [schema, Schema.to_map(schema), schema.fields] do
      static = Static.new!(rows, [schema: given] ++ opts)
      assert static.description.schema == schema
      assert {:ok, %Delivery{rows: ^rows} = delivery} = fetched(static)
      assert delivery.schema == Schema.version(schema)
      assert delivery |> Delivery.named_rows!() |> Enum.map(&Table.get(&1, "v")) == [3.5, nil]
    end

    # Inferred: column_types/1's types, a mixed or empty column text, one time the window.
    inferred = Static.new!([%{t: ~D[2026-01-01], v: 1, k: :a, m: 1, e: nil}, %{m: "x"}])

    assert inferred.description.schema.fields == %{
             "t" => %{type: :time, window: true},
             "v" => %{type: :number},
             "k" => %{type: :category},
             "m" => %{type: :text},
             "e" => %{type: :text}
           }

    two_times = Static.new!([%{a: ~D[2026-01-01], b: ~D[2026-01-02]}])
    assert Schema.window_field(two_times.description.schema) == nil
    assert Schema.window_field(Static.new!(tuples, names: ["t", "v"]).description.schema) == nil
  end

  @tag verifies: "static-new"
  test "the description's options are a description's, and supports is empty" do
    static =
      Static.new!(@rows,
        params: %{"unit" => %{type: :category, values: ["s", "ms"], default: "s"}},
        lateness: Duration.new!(minute: 5),
        idle_after: 1_000,
        chunk_span: Duration.new!(hour: 1),
        viewer_independent: false
      )

    d = static.description
    assert d.supports == []

    assert {d.lateness, d.idle_after, d.chunk_span} ==
             {Duration.new!(minute: 5), 1_000, Duration.new!(hour: 1)}

    assert d.viewer_independent == false
    assert Map.keys(d.params) == ["unit"]
    assert Static.new!(@rows).description.viewer_independent == true
  end

  @tag verifies: "static-source"
  test "pull only, describe reads the value alone, and no clock: one answer for every now" do
    static = Static.new!(@rows)
    assert Source.subscribe(static, self()) == {:error, :no_push}
    assert Source.unsubscribe(static, make_ref()) == :ok
    assert Source.describe(static, :any_context) == Source.describe(static, nil)

    {:ok, early} = fetched(static, now: ~U[2000-01-01 00:00:00Z])
    {:ok, late} = fetched(static, now: ~U[2100-01-01 00:00:00Z], viewer: :someone)
    assert early == late
    assert Delivery.rows(early) == {:ok, @rows}

    assert early.served == %{
             window: nil,
             resolution: nil,
             capped: false,
             stale: false,
             reduced_by: nil,
             reduced_with: nil,
             ordered: nil,
             params: %{},
             note: nil,
             position: nil,
             complete_until: nil
           }

    # A plain value: no process, and it survives the external term format whole.
    assert static |> :erlang.term_to_binary() |> :erlang.binary_to_term() == static
    refute inspect(static, limit: :infinity) =~ "#PID<"
  end

  @tag verifies: "static-source"
  test "the request's parameters are served, defaults filled in" do
    static = Static.new!(@rows, params: %{"unit" => %{type: :text, default: "s"}})
    assert {:ok, %{served: %{params: %{"unit" => "s"}}}} = fetched(static)

    assert {:ok, %{served: %{params: %{"unit" => "ms"}}}} =
             fetched(static, params: %{"unit" => "ms"})

    assert {:error, {:params, _}} = fetched(static, params: %{"other" => 1})
  end

  @tag verifies: "static-source"
  test "a window, an order and a budget are finished by the runtime, the source's rows untouched" do
    static = Static.new!(@rows)
    {:ok, description} = Source.describe(static, nil)

    finish = fn fields ->
      r = request(fields)
      {:ok, delivery} = Source.fetch(static, description, r)
      {:ok, finished} = Finish.finish(delivery, description, r)
      {:ok, rows} = Delivery.named_rows(finished)
      {Enum.map(rows, &Table.get(&1, :load)), finished.served}
    end

    window = [~U[2026-11-16 00:01:00Z], ~U[2026-11-16 00:02:00Z]]
    assert {[0.75, nil], %{window: ^window}} = finish.(window: window)

    assert {[1.25, 0.75, 0.5, nil], %{ordered: :runtime}} =
             finish.(order: [{"load", :desc}])

    assert {[1.25, 0.75], %{ordered: :runtime, reduced_by: :runtime}} =
             finish.(order: [{"load", :desc}], budget: 2)

    assert Delivery.rows(static.delivery) == {:ok, @rows}
    assert {:ok, %{rows: @rows}} = fetched(static, order: [{"load", :desc}], budget: 2)
  end

  @tag verifies: "static-source"
  property "for generated rows and requests, the rows come back as given, whatever the now" do
    check all(
            values <- list_of(one_of([integer(), float(), constant(nil)]), max_length: 12),
            budget <- one_of([constant(nil), positive_integer()]),
            seconds <- integer(-1_000_000..1_000_000)
          ) do
      rows = values |> Enum.with_index() |> Enum.map(fn {v, i} -> %{"i" => i, "v" => v} end)

      static =
        Static.new!(rows,
          schema: %{"i" => %{type: :number, window: true}, "v" => %{type: :number}}
        )

      assert {:ok, delivery} =
               fetched(static, budget: budget, now: DateTime.add(@now, seconds), window: [1, 5])

      assert Delivery.rows(delivery) == {:ok, rows}
    end
  end

  @tag verifies: "static-faults"
  test "options, rows and a schema each answer their fault; new!/2 raises them in words" do
    assert Static.new(@rows, span: 1) == {:error, [{[:span], :unknown_key}]}
    assert Static.new(@rows, [:schema]) == {:error, [{[], {:type, :keyword}}]}

    assert Static.new(:nope, schema: 3) ==
             {:error, [{[:rows], {:type, :rows}}, {[:schema], {:type, :schema}}]}

    assert Static.new([{1, 2}]) == {:error, [{[:names], :required}]}

    assert {:error, [{[:schema, "a", :type], {:enum, _}}]} =
             Static.new([%{a: 1}], schema: %{"a" => %{type: :wat}})

    assert Static.new([%{a: 1}], schema: [["a", 3]]) == {:error, [{[:schema], {:type, :schema}}]}

    assert Static.new([%{a: 1, x: 2}], schema: %{a: %{type: :number}}) ==
             {:error, [{[:rows, :x], :undescribed}]}

    assert Static.new([%{a: 1}, %{a: "two"}], schema: %{a: %{type: :number}}) ==
             {:error, [{[:rows, :a, 1], {:type, :number}}]}

    table = Table.new!([{"a", :text, ["x"]}])

    assert Static.new(table, schema: %{a: %{type: :number}}) ==
             {:error, [{[:rows, "a"], {:type, :number}}]}

    assert Static.new([%{k: "a"}, %{k: nil}], schema: %{k: %{type: :category, identity: true}}) ==
             {:error, [{[:rows, "k"], :no_identity}]}

    assert Static.new([%{n: 1}], schema: %{n: %{type: :number}}, chunk_span: 5, idle_after: 0) ==
             {:error, [{[:chunk_span], :no_window_field}, {[:idle_after], {:type, :pos_integer}}]}

    error =
      assert_raise Macaw.Data.Error, fn ->
        Static.new!([%{a: 1, x: 2}], schema: %{a: %{type: :number, label: 3}})
      end

    assert error.reason == [{[:schema, :a, :label], {:type, :string}}]
    assert error.message == "not a static source: schema.a.label: must be a string"

    error =
      assert_raise Macaw.Data.Error, fn ->
        Static.new!([%{a: 1, x: 2}], schema: %{a: %{type: :number}})
      end

    assert error.message ==
             "not a static source: rows.x: is a column the schema does not describe"
  end
end
