defmodule Macaw.Data.SchemaAtomsTest do
  # Checked on the document's own names, never the node's atom count (macaw_data#1).
  use ExUnit.Case, async: true

  import Macaw.Data.Test.Atoms
  alias Macaw.Data.Schema

  @tag verifies: "schema-json-read"
  test "reading a schema's JSON makes no atom, of a name, a state, a role or an unknown word" do
    [name, state, label, other, word, key] = names = for _ <- 1..6, do: fresh()

    Schema.from_json(
      ~s([["#{name}",{"type":"category","order":["#{state}"],"status":[["x","#{label}"]]}],) <>
        ~s(["#{other}",{"type":"#{word}","#{key}":1}]])
    )

    assert made(names) == []
  end

  @tag verifies: "schema-json-read"
  test "an entry's color is read as no color: refused at its path, making no atom" do
    [color, ramp, tag] = names = for _ <- 1..3, do: fresh()

    entries =
      [
        ~s({"value":"a","color":{"$color":"#{color}"}}),
        ~s({"value":"b","color":{"$ramp":["#{ramp}",0.5]}}),
        ~s({"value":"c","color":{"$#{tag}":"#{color}"}})
      ]
      |> Enum.join(",")

    # A schema holds no color (macaw_data#446): every entry's color is refused by name.
    assert {:error, faults} =
             Schema.from_json(~s([["s",{"type":"category","values":[#{entries}]}]]))

    assert Enum.map(faults, &elem(&1, 0)) == for(i <- 0..2, do: ["s", :values, i, "color"])
    assert made(names) == []
  end
end
