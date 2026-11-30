defmodule Macaw.Data.NoFormsTest do
  # macaw_data takes and gives plain values only (spec/00 §1, #449, #454): the definition
  # readers live in macaw (`Macaw.Definition`, macaw spec/15), and JSON is converted only at
  # the edge. So no module of macaw_data names the kernel's document form, its version line,
  # its tags, its limits or its URL policy, which only a reader of a document uses.
  use ExUnit.Case, async: true

  @kernel_forms ~w(Macaw.Layers.Form Macaw.Layers.Version Macaw.Layers.Tags Macaw.Layers.Limits Macaw.Layers.Url)

  # The kernel's form modules a file names, by its aliases' expansions too.
  defp named(text) do
    expanded =
      Regex.scan(~r/alias Macaw\.Layers\.\{([^}]*)\}/, text)
      |> Enum.flat_map(fn [_, names] -> String.split(names, [",", " ", "\n"], trim: true) end)
      |> Enum.map(&("Macaw.Layers." <> &1))

    for module <- @kernel_forms,
        String.contains?(text, module) or Enum.any?(expanded, &String.starts_with?(&1, module)),
        do: module
  end

  @tag verifies: "data-no-forms"
  test "no module of macaw_data names the kernel's document form, version, tags, limits or URL policy" do
    found =
      for file <- Path.wildcard("lib/**/*.ex"),
          module <- named(File.read!(file)),
          do: {file, module}

    assert found == []
  end

  @tag verifies: "data-no-forms"
  test "the readers and their functions are gone from macaw_data" do
    for module <- [Macaw.Data.Schema.Form, Macaw.Data.Derived.Form, Macaw.Data.Source.Static.Form],
        do: refute(Code.ensure_loaded?(module), inspect(module))

    # Every arity, the `!` twins too: none of the twelve functions nor their twins remain.
    gone = ~w(to_map to_json from_map from_map! from_json from_json!)a

    for module <- [Macaw.Data.Schema, Macaw.Data.Derived, Macaw.Data.Source.Static] do
      Code.ensure_loaded!(module)

      left = for {fun, arity} <- module.__info__(:functions), fun in gone, do: {fun, arity}
      assert left == [], "#{inspect(module)} still exports #{inspect(left)}"
    end
  end

  @tag verifies: "data-no-forms"
  test "the check sees a planted name and an aliased one" do
    assert named("alias Macaw.Layers.Form, as: Adapter") == ["Macaw.Layers.Form"]
    assert named("alias Macaw.Layers.{Fault, Version, Vocabulary}") == ["Macaw.Layers.Version"]
    assert named("alias Macaw.Layers.{Fault, Names}") == []
  end
end
