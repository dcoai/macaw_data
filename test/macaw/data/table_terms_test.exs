defmodule Macaw.Data.TableTermsTest do
  @moduledoc """
  A `:term` column's packed form (spec/01 §1.1, macaw_data#235, #447): a tuple of its
  distinct terms in first-appearance order, an int32 code per value and a validity bitmap,
  under a tag of its own. Every operation a form supports answers what the list form of
  the same values answers, and its canonical streams are the list form's byte for byte,
  so no digest moves. A color is no type of data's: a column of colors is a `:term` column
  (dco-tek/macaw/macaw#478).
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.Table
  alias Macaw.Data.Table.{Canonical, Chunk, Column}
  alias Macaw.Data.Table.Column.Append

  import Macaw.Data.Test.Storage, only: [storage: 2, chunked: 2]

  # Terms of every shape: atoms and strings, tuples (at positions a map key tells apart and
  # `==` does not: 1 and 1.0, 0.0 and -0.0), lists, maps, a struct, and the color terms a
  # host keeps in a column.
  @pool [
    :ok,
    "text",
    {:ramp, :viridis, 0.5},
    {:ramp, :viridis, 1},
    {:ramp, :viridis, 1.0},
    {:ramp, :viridis, 0.0},
    {:ramp, :viridis, -0.0},
    {:blend, [{:color, :red}, {:color, :blue}]},
    [1, [2, 3]],
    %{"a" => 1, b: [true, nil]},
    ~D[2026-11-30],
    {:series, 3}
  ]

  # A column draws from a few of the pool, so pieces share some terms and not others.
  defp terms(max \\ 40) do
    bind(list_of(member_of(@pool), min_length: 1, max_length: 4), fn few ->
      list_of(one_of([member_of(few), constant(nil)]), max_length: max)
    end)
  end

  defp packed(values) do
    {:ok, column} = Column.pack(:term, values, "k")
    column
  end

  defp flat({tags, words, bytes}),
    do: {IO.iodata_to_binary(tags), IO.iodata_to_binary(words), IO.iodata_to_binary(bytes)}

  defp same_streams?(column, values) do
    n = length(values)
    flat(Canonical.streams(column, n)) == flat(Canonical.streams({:list, values}, n))
  end

  # -- the form ---------------------------------------------------------------------------

  @tag verifies: "table-terms"
  test "a term column is its distinct terms, a code per value and a validity bitmap" do
    values = [{:color, :red}, nil, {:ramp, :viridis, 1}, {:color, :red}, {:ramp, :viridis, 1.0}]
    table = Table.new!([{:k, :term, values}])

    assert {:terms, codes, <<0b11101>>, terms} = storage(table, :k)
    assert codes == <<0::32-little, 0::32, 1::32-little, 0::32-little, 2::32-little>>
    # 1 and 1.0 are two terms, as a map key tells them; so are 0.0 and -0.0.
    assert terms == {{:color, :red}, {:ramp, :viridis, 1}, {:ramp, :viridis, 1.0}}
    assert Table.column(table, :k) === values

    zeros = Table.new!([{:k, :term, [{:ramp, :viridis, 0.0}, {:ramp, :viridis, -0.0}]}])
    assert {:terms, _, _, {{:ramp, :viridis, +0.0}, {:ramp, :viridis, -0.0}}} = storage(zeros, :k)

    # Its own tag: no reader of a text dictionary mistakes it for one.
    refute match?({:dictionary, _, _, _, _}, storage(table, :k))
  end

  @tag verifies: "table-terms"
  test "a color is no type of data's: a :color column is refused, and colors are a :term column" do
    assert {:error, [{[:k], {:enum, types}}]} = Table.new([{:k, :color, [{:color, :red}]}])
    refute :color in types
    refute :color in Table.types()

    table = Table.new!([{:k, :term, ["#ff0000", {:color, "good"}, nil]}])
    assert Table.column(table, :k) === ["#ff0000", {:color, "good"}, nil]
  end

  @tag verifies: "table-terms"
  property "a term column reads back every value as given, through every operation" do
    check all(
            values <- terms(),
            first <- integer(0..max(length(values) - 1, 0)),
            count <- integer(0..max(length(values) - first, 0)),
            indexes <- list_of(integer(0..max(length(values) - 1, 0)), max_length: 20)
          ) do
      n = length(values)
      column = packed(values)
      assert Column.values(column, n) === values
      assert same_streams?(column, values)

      sliced = Column.slice(column, first, count)
      assert Column.values(sliced, count) === Enum.slice(values, first, count)
      assert same_streams?(sliced, Enum.slice(values, first, count))

      if n > 0 do
        gathered = Column.gather(column, indexes)
        expected = Enum.map(indexes, &Enum.at(values, &1))
        assert Column.values(gathered, length(indexes)) === expected
        assert same_streams?(gathered, expected)
      end
    end
  end

  @tag verifies: "table-terms"
  property "pieces of a term column join end to end as their values, an open chunk's join exactly" do
    check all(pieces <- list_of(terms(12), min_length: 1, max_length: 4)) do
      all = Enum.concat(pieces)
      assert {:ok, joined} = Column.concat(for p <- pieces, do: {packed(p), length(p)})
      assert Column.values(joined, length(all)) === all
      assert same_streams?(joined, all)

      # The held values as they lie, cut to the terms they hold, and the added ones
      # packed by themselves: the join is the column packing every value gives.
      [held | added] = pieces
      added = Enum.concat(added)
      at = length(held)
      whole = held ++ added
      tail = {packed(added), length(added)}

      assert Append.append({Append.head(packed(whole), at), at}, tail) == {:ok, packed(whole)}
      assert Append.append({packed(held), at}, tail) == {:ok, packed(whole)}
    end
  end

  @tag verifies: "table-terms"
  test "a value that is not data is refused at its path, in any piece" do
    bad = {:blend, [{:color, :red}, self()]}

    assert Column.piece(:term, [{:color, :red}, bad, nil, bad], "k", 10) ==
             {:error, [{["k", 11], :not_data}, {["k", 13], :not_data}]}
  end

  @tag verifies: "table-terms"
  property "a table with a term column has the digest of the same values held as a list" do
    check all(values <- terms(60), size <- integer(1..25)) do
      table =
        Table.new!([{"k", :term, values}, {"i", :number, Enum.to_list(1..length(values)//1)}])

      header = [{"k", :term}, {"i", :number}]

      for {chunk, 0, n} <- Table.chunks(table) do
        listed = Map.update!(chunk.columns, "k", &{:list, Column.values(&1, n)})
        assert Chunk.digest(Chunk.build(header, listed, n)) == Chunk.digest(chunk)
      end

      assert Table.digest(table) == Table.digest(chunked(table, size))
    end
  end
end
