defmodule Macaw.Data.OnBaseTest do
  # macaw_data stands on macaw_base, not macaw_layers (spec/00 §3, macaw_data#466, #467,
  # dco-tek/macaw/macaw#478 step 3). The family's encoding moved there byte for byte, so
  # every identity this library computes is the one it computed on macaw_layers: the values
  # below were computed at 48a956a, on macaw_layers 0.5.0, before the move, and a drift in
  # `Macaw.Base.Encoding` fails here. The sentences are pinned the same way.
  use ExUnit.Case, async: true

  alias Macaw.Data.{Error, Monitor, Operations, Schema, Table}
  alias Macaw.Data.Source.Static
  alias Macaw.Data.Table.Chunk

  defp table(:numbers_and_text),
    do: Table.new!([{"x", :number, [1, 2.5, nil, -3]}, {"s", :text, ["a", "b", nil, "dé"]}])

  defp table(:times_categories_terms),
    do:
      Table.new!([
        {"t", :time, [~U[2026-01-01 00:00:00Z], ~U[2026-06-01 12:30:00.123456Z]]},
        {"c", :category, [:a, "b"]},
        {"z", :term, [%{"k" => [1, 2]}, {:a, 1}]}
      ])

  defp table(:empty), do: Table.new!([{"x", :number, []}])

  defp chunks(table),
    do: for({c, _, _} <- Table.chunks(table), do: {Chunk.id(c), Chunk.version(c)})

  describe "the bytes" do
    @tag verifies: "data-on-base-bytes"
    test "schema versions are the ones macaw_layers' encoding gave" do
      {:ok, measured} =
        Schema.new(%{
          "t" => %{type: :time, window: true},
          "v" => %{type: :number, label: "Value", unit: "Cel"}
        })

      {:ok, keyed} =
        Schema.new(%{
          "id" => %{type: :number, identity: true},
          "s" => %{type: :category},
          "x" => %{type: :text}
        })

      assert Schema.version(measured) ==
               "48b3979af8906afd40b2f38103c3614a4404de90027ac339ce8b472072aa43f9"

      assert Schema.version(keyed) ==
               "e194aac601c515d6320b047ede71331015c215d2803d486b6dd6b49961b1950d"
    end

    @tag verifies: "data-on-base-bytes"
    test "table digests, and the kernel digest of a term holding a table, are unchanged" do
      assert Table.digest(table(:numbers_and_text)) ==
               "1adbe7968ec474750fc9da9543931389ff8fc8eb46e6e0b461c32e2a990981df"

      assert Table.digest(table(:times_categories_terms)) ==
               "093f645e85dfbede10ce6ccfae4569deecd5424d4c47087e69e4d2da6b399c44"

      assert Table.digest(table(:empty)) ==
               "557ef6ff4b081233ad9b283f155656adfa772f6cfe264e21c67b3c0b9f806cc7"

      assert Macaw.Base.Encoding.digest(%{"table" => table(:numbers_and_text), "n" => 1}) ==
               {:ok, "567e264ecfabc478bada552d22ed49401ff513c0c888a11d7f0f549c01da6158"}

      assert Operations.digest(Operations.registry()) ==
               "8654f02d6880d253b3b24a983b1d0e9e03433efad6daca49b1224ead8862150f"
    end

    @tag verifies: "data-on-base-bytes"
    test "chunk ids and versions, a source's and a step's output's, are unchanged" do
      source = table(:numbers_and_text)
      registry = Operations.registry()

      assert chunks(source) == [
               {"1adbe7968ec474750fc9da9543931389ff8fc8eb46e6e0b461c32e2a990981df",
                "1adbe7968ec474750fc9da9543931389ff8fc8eb46e6e0b461c32e2a990981df"}
             ]

      # A step's output is named by its step key, which macaw_data#486 changed on purpose:
      # the parts' keys are digested once into it, no longer held whole, so these two moved
      # then (from 6fd11435…/cb9f34fd… and a6a08962…/6947992…), the encoding unchanged.
      {:ok, sorted} = Operations.apply(registry, [%{op: "sort", field: "x"}], source)

      assert chunks(sorted) == [
               {{:combined, "86b85d591248ee9c39f6dd6df799ec18832eac7dab3b026e65c653a3b9af4fff"},
                "94c6af5870523dbc107eb4ff14d4d5144c1d43fdb788f325de8f9e109ce28628"}
             ]

      {:ok, summed} = Operations.apply(registry, [%{op: "cumulative", field: "x"}], source)

      assert chunks(summed) == [
               {{:combined, "05706d8b404ebce11e596bcb6a90acea513334d6ef3ae39a9f63d487810ae116"},
                "127566b4b7710c3a18d5d83df9c7d52f5aba92054d82d14a150fd811e0276ddd"}
             ]
    end

    @tag verifies: "data-on-base-bytes"
    test "fault sentences read as they did on macaw_layers" do
      message = &Exception.message(Error.exception(&1))

      assert message.(reason: [{[:temp], {:length, 3}}, {[:at, 1], {:type, :time}}]) ==
               "temp: must hold 3 values, as the first column does; at[1]: must be a time: a DateTime, a NaiveDateTime or a Date"

      assert message.(reason: [{[:readers, String], :unknown_key}, {[], :required}]) ==
               "readers.String: is not a key it takes; value: is required"

      assert message.(
               reason: [{[:a, 0], {:type, {:list, :time}}}, {["k"], {:enum, [:asc, :desc]}}]
             ) ==
               "a[0]: must be a list of an ISO 8601 time in UTC; k: must be one of :asc, :desc"

      assert message.(
               reason: [{[:x], {:newer_schema, 4, 3}}, {[:y], {:odd, 1}}, {[{:t, 1}], :not_data}]
             ) ==
               "x: needs schema v4, this is v3; y: {:odd, 1}; {:t, 1}: is not data: a function, a PID, a reference or a port has no table form"

      assert message.(reason: :key_spelling) ==
               "is a name spelled like a key of this document; it would read back as the key"

      assert message.(reason: []) == "[]"

      assert message.(
               reason: [{[:x], :mine}, {[], :unknown_key}],
               root: "opts",
               words: &if(&1 == :mine, do: "is mine")
             ) == "x: is mine; opts: is not a key it takes"

      assert Static.format_error([{[], {:type, :rows}}]) ==
               "static source: must be rows: a list of maps, or a list of tuples"

      assert Monitor.format_error([{[:sources, 0], :required}]) == "sources[0]: is required"
    end
  end

  describe "the dependency" do
    @tag verifies: "data-on-base-guard"
    test "macaw_layers is no dependency, and no file of lib names Macaw.Layers" do
      deps = for dep <- Mix.Project.config()[:deps], do: elem(dep, 0)
      assert :macaw_base in deps
      refute :macaw_layers in deps

      named =
        for file <- Path.wildcard("lib/**/*.{ex,exs}"),
            File.read!(file) =~ "Macaw.Layers",
            do: file

      assert named == []
    end
  end
end
