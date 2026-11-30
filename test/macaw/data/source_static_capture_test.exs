defmodule Macaw.Data.SourceStaticCaptureTest do
  @moduledoc """
  A captured answer served back (spec/01 §10.4): `Source.Static.capture/2` answers the same
  delivery, served facts included, and its map and JSON forms round-trip.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Schema, Source, Table}
  alias Macaw.Data.Source.{Combined, Conformance, Description, Finish, Request, Signal, Static}

  @now ~U[2026-11-16 00:00:00Z]

  @signal Signal.new!(:sine, [:t, :v], tick: 40)

  # A source's own answer, captured, as a printout would take it.
  defp answer(source, fields) do
    {:ok, description} = Source.describe(source, nil)
    request = Request.new!(Keyword.put_new(fields, :now, @now))
    {:ok, delivery} = Source.fetch(source, description, request)
    {delivery, description, request}
  end

  defp captured(source, fields) do
    {delivery, description, _request} = answer(source, fields)
    Static.capture!(delivery, description)
  end

  use Conformance,
    name: "Static, a captured signal",
    source: Macaw.Data.SourceStaticCaptureTest.captured_signal()

  use Conformance,
    name: "Static, a captured stale combination",
    source: Macaw.Data.SourceStaticCaptureTest.captured_stale()

  @doc false
  def captured_signal, do: captured(@signal, window: [3, 30])

  @doc false
  def captured_stale do
    {delivery, description, _request} = answer(@signal, window: [10, 40])
    stale = %{delivery | served: %{delivery.served | stale: true, note: "upstream down"}}
    Static.capture!(stale, %{description | supports: [:window, :push]})
  end

  # The drawn state macaw's fetch picks from an answer (macaw_component 02 §2).
  defp drawn(%Delivery{served: %{stale: true}}), do: :stale
  defp drawn(%Delivery{served: %{capped: true}}), do: :capped
  defp drawn(%Delivery{}), do: :live

  defp fetched(static, fields \\ []) do
    Source.fetch(static, static.description, Request.new!(Keyword.put_new(fields, :now, @now)))
  end

  @tag verifies: "static-capture"
  test "a signal's, a combination's and a stale answer come back the same delivery" do
    combined = Combined.new!([Signal.new!(:sine, [:t, :v], tick: 60, limit: 20), @signal])

    for {source, fields} <- [
          {@signal, [window: [3, 30]]},
          {@signal, [window: [nil, 10]]},
          {combined, [window: [0, 60]]}
        ] do
      {delivery, description, request} = answer(source, fields)
      static = Static.capture!(delivery, description)

      assert {:ok, ^delivery} = fetched(static, now: ~U[2100-01-01 00:00:00Z], viewer: :anyone)

      # Finished for the request it answered, it draws as the original does.
      {:ok, original} = Finish.finish(delivery, description, request)
      {:ok, again} = Finish.finish(delivery, static.description, request)
      assert again.rows == original.rows
      assert drawn(again) == drawn(original)
    end

    stale = captured_stale()
    assert {:ok, %{served: %{stale: true, note: "upstream down"}} = d} = fetched(stale)
    assert drawn(d) == :stale
  end

  @tag verifies: "static-capture"
  test "the captured description keeps the parameters and spans, supports nothing, and is viewer independent" do
    {delivery, description, _request} = answer(@signal, window: [3, 30])

    description = %{
      description
      | params: %{"unit" => %{type: :text, default: nil}},
        chunk_span: 64,
        idle_after: 500,
        viewer_independent: false
    }

    static = Static.capture!(delivery, description)
    d = static.description
    assert {d.supports, d.viewer_independent} == {[], true}
    assert {d.params, d.chunk_span, d.idle_after} == {description.params, 64, 500}
    assert d.schema == description.schema
    assert Source.subscribe(static, self()) == {:error, :no_push}
  end

  @tag verifies: "static-capture"
  test "another window, order or budget is finished by the runtime, the stored rows untouched" do
    {delivery, description, _request} = answer(@signal, window: [3, 30])
    static = Static.capture!(delivery, description)

    request = Request.new!(now: @now, window: [10, 20], order: [{"v", :desc}], budget: 4)
    {:ok, answered} = Source.fetch(static, static.description, request)
    assert answered == delivery

    {:ok, finished} = Finish.finish(answered, static.description, request)
    assert Table.size(finished.rows) == 4
    assert finished.served.window == [10, 20]
    assert finished.served.ordered == :runtime
    assert Enum.all?(Table.column(finished.rows, "t"), &(&1 in 10..20))
    assert static.delivery == delivery
  end

  # A delivery as a source answers one: rows of a window field `t`, a value and a category,
  # as rows or a table, and every served fact a source may state.
  defp delivery_gen do
    gen all(
          ts <- uniq_list_of(integer(0..200), max_length: 12),
          values <- list_of(one_of([float(), integer(), constant(nil)]), length: length(ts)),
          hosts <- list_of(member_of(["a", "b"]), length: length(ts)),
          table? <- boolean(),
          pad <- integer(0..5),
          resolution <- one_of([constant(nil), positive_integer(), constant(:minute)]),
          capped <- boolean(),
          stale <- boolean(),
          reduced <- member_of([nil, :source, :source_with]),
          ordered <- member_of([nil, :source]),
          note <- one_of([constant(nil), string(:printable, max_length: 8)]),
          complete_until <- one_of([constant(nil), integer(0..200)]),
          as_of <- one_of([constant(nil), constant(~U[2026-11-01 12:00:00.250Z])]),
          origin? <- boolean()
        ) do
      ts = Enum.sort(ts)

      rows =
        [ts, values, hosts]
        |> Enum.zip()
        |> Enum.map(fn {t, v, h} -> %{"t" => t, "v" => v, "host" => h} end)

      window =
        case ts do
          [] -> nil
          _ -> [Enum.min(ts) - pad, Enum.max(ts) + pad]
        end

      {reduced_by, reduced_with} =
        case reduced do
          :source_with -> {:source, {"m4", 50}}
          other -> {other, nil}
        end

      served = [
        window: window,
        resolution: resolution,
        capped: capped,
        stale: stale,
        reduced_by: reduced_by,
        reduced_with: reduced_with,
        ordered: ordered,
        params: %{"unit" => "s"},
        note: note,
        complete_until: complete_until
      ]

      origin = if origin?, do: %{source: "metrics", request: "d1g35t", as_of: as_of}

      rows =
        if table?,
          do:
            Table.new!([
              {"host", :category, hosts_of(rows)},
              {"t", :number, Enum.map(rows, & &1["t"])},
              {"v", :number, Enum.map(rows, & &1["v"])}
            ]),
          else: rows

      Delivery.new!(rows, served: served, origin: origin, schema: Schema.version(schema()))
    end
  end

  defp hosts_of(rows), do: Enum.map(rows, & &1["host"])

  defp schema do
    Schema.new!(%{
      "t" => %{type: :number, window: true},
      "v" => %{type: :number},
      "host" => %{type: :category}
    })
  end

  defp description do
    Description.new!(
      schema: schema(),
      params: %{"unit" => %{type: :text, default: "s"}},
      supports: [:window, :budget]
    )
  end

  @tag verifies: "static-capture"
  property "for generated deliveries, capture then fetch answers an equal delivery, drawn alike" do
    check all(delivery <- delivery_gen()) do
      static = Static.capture!(delivery, description())
      {:ok, again} = fetched(static, params: %{"unit" => "ms"}, window: [0, 1])
      assert again == delivery
      assert drawn(again) == drawn(delivery)
    end
  end

  @tag verifies: "static-capture"
  test "what is no snapshot of the description's schema is refused, every fault at once" do
    {delivery, description, _request} = answer(@signal, window: [3, 30])

    assert Static.capture(:nope, %{}) ==
             {:error,
              [{[:delivery], {:type, :delivery}}, {[:description], {:type, :description}}]}

    increment = %{delivery | retracted: [%{"t" => 3}]}

    assert Static.capture(increment, description) ==
             {:error, [{[:delivery, :retracted], :increment}]}

    other = Schema.new!(%{"t" => %{type: :number, window: true}})

    assert Static.capture(delivery, %{description | schema: other}) ==
             {:error,
              [{[:delivery, :schema], {:version, delivery.schema, Schema.version(other)}}]}

    built_by_hand = %Delivery{
      rows: [%{"t" => 1, "x" => 2}],
      served: %{capped: 3},
      schema: delivery.schema
    }

    assert Static.capture(built_by_hand, %{description | params: 3}) ==
             {:error,
              [
                {[:delivery, :served, :capped], {:type, :boolean}},
                {[:description, :params], {:type, :map}}
              ]}

    undescribed = %Delivery{built_by_hand | served: %{}}

    assert Static.capture(undescribed, description) ==
             {:error, [{[:delivery, :rows, "x"], :undescribed}]}

    error = assert_raise Macaw.Data.Error, fn -> Static.capture!(increment, description) end

    assert error.message ==
             "not a static source: delivery.retracted: holds a pushed increment's changes; a captured answer is a snapshot"
  end
end
