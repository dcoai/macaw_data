defmodule Macaw.Data.SourceStaticPartsTest do
  @moduledoc """
  A static source from its parts (spec/01 §10.4): `Static.assemble/3` and `Static.judge/2`,
  public so that a reader of a document builds the source it read (macaw_data#453).
  """
  use ExUnit.Case, async: true

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Source.{Description, Static}

  @schema Schema.new!(%{
            t: %{type: :time},
            host: %{type: :category, identity: true},
            v: %{type: :number, unit: "ms"}
          })

  @rows [
    %{t: ~U[2026-11-30 00:00:00Z], host: "a", v: 1.5},
    %{t: ~U[2026-11-30 00:00:10Z], host: "b", v: 2.0}
  ]

  defp parts do
    static = Static.new!(@rows, schema: @schema)
    {static.delivery, static.description}
  end

  @tag verifies: "static-assemble"
  test "assemble/3 builds the source its parts make, captured or not" do
    {delivery, description} = parts()

    assert {:ok, %Static{captured: false} = static} = Static.assemble(delivery, description)
    assert static == Static.new!(@rows, schema: @schema)

    assert {:ok, %Static{captured: true}} =
             Static.assemble(delivery, description, captured: true)
  end

  @tag verifies: "static-assemble"
  test "assemble/3 answers what does not hold together, every fault at once" do
    {delivery, description} = parts()

    assert Static.assemble(%{delivery | schema: "elsewhere"}, %{description | supports: [:window]}) ==
             {:error,
              [
                {[:delivery, :schema], {:version, "elsewhere", Schema.version(@schema)}},
                {[:description, :supports], :static}
              ]}

    # A row the schema doesn't describe, under the delivery.
    {:ok, extra} = Delivery.new([%{t: ~U[2026-11-30 00:00:00Z], host: "a", v: 1, x: 2}])
    extra = %{extra | schema: Schema.version(@schema)}

    assert Static.assemble(extra, description) ==
             {:error, [{[:delivery, :rows, :x], :undescribed}]}
  end

  @tag verifies: "static-assemble"
  test "assemble/3 answers parts and options that are none, never raising" do
    {delivery, description} = parts()

    assert Static.assemble(:delivery, "description", :options) ==
             {:error,
              [
                {[:delivery], {:type, :delivery}},
                {[:description], {:type, :description}},
                {[], {:type, :keyword}}
              ]}

    assert Static.assemble(delivery, description, captured: "yes", cached: true) ==
             {:error, [{[:captured], {:type, :boolean}}, {[:cached], :unknown_key}]}

    assert Static.format_error({[:captured], {:type, :boolean}}) =~ "must be true or false"
  end

  @tag verifies: "static-judge"
  test "judge/2 packs the rows under the schema's types, or answers their faults" do
    {delivery, _description} = parts()

    assert {:ok, %Table{} = table} = Static.judge(delivery, @schema)
    assert Table.column_type(table, :host) == :category
    assert Table.size(table) == 2

    # The checks in order: a value its type doesn't pack is answered before the identity.
    {:ok, unpacked} = Delivery.new([%{t: ~U[2026-11-30 00:00:00Z], host: nil, v: "fast"}])
    assert Static.judge(unpacked, @schema) == {:error, [{[:rows, :v, 0], {:type, :number}}]}

    {:ok, unnamed} = Delivery.new([%{t: ~U[2026-11-30 00:00:00Z], host: nil, v: 1}])
    assert Static.judge(unnamed, @schema) == {:error, [{[:rows, "host"], :no_identity}]}
  end

  @tag verifies: "static-judge"
  test "judge/2 answers a delivery or a schema that is none, never raising" do
    assert Static.judge(:rows, %{}) ==
             {:error, [{[:delivery], {:type, :delivery}}, {[:schema], {:type, :schema}}]}

    {delivery, %Description{} = description} = parts()
    assert Static.judge(delivery, :schema) == {:error, [{[:schema], {:type, :schema}}]}
    assert Static.judge(description, @schema) == {:error, [{[:delivery], {:type, :delivery}}]}
  end
end
