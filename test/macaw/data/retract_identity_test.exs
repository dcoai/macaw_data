defmodule Macaw.Data.RetractIdentityTest do
  @moduledoc """
  A retraction finds its identity without decoding a dictionary or a text column
  (macaw_data#361, spec/01 §4.2): a dictionary identity's key is found as a code in its
  strings where they lie, and every other form, and every identity of several fields, is
  answered from a lookup read once a chunk a drain. Every chunk `Table.apply/2` builds,
  through the holding's identity index or without it, is byte for byte the one
  `Macaw.Data.Test.ApplyReference` builds, its id, digest and read view alike, with the
  same faults and unheld count, over every identity form, single and several fields.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Table.{Chunk, Identity}
  alias Macaw.Data.Test.{ApplyReference, AsRead}

  # Each identity form: its fields' types and a generator of each field's value. Keys are
  # drawn from a few, so retractions find, miss and find several.
  @forms [
    :int,
    :float,
    :mixed,
    :category,
    :category_bools,
    :category_empty,
    :text,
    :binary,
    :pair,
    :text_pair
  ]

  defp identity(form) when form in [:pair, :text_pair], do: ["h", "id"]
  defp identity(_form), do: ["id"]

  defp types(:int), do: %{"id" => :number}
  defp types(:float), do: %{"id" => :number}
  defp types(:mixed), do: %{"id" => :number}

  defp types(form) when form in [:category, :category_bools, :category_empty],
    do: %{"id" => :category}

  defp types(form) when form in [:text, :binary], do: %{"id" => :text}
  defp types(:pair), do: %{"h" => :category, "id" => :number}
  defp types(:text_pair), do: %{"h" => :text, "id" => :number}

  # Strings each a prefix, suffix or part of another, so a match of one's bytes inside
  # another's is passed over.
  @strings ["e1", "e11", "1e1", "e", "11", "é1", "x"]

  defp value(:int, "id"), do: integer(0..9)
  defp value(:float, "id"), do: map(integer(0..9), &(&1 / 2))
  defp value(:mixed, "id"), do: one_of([integer(0..5), map(integer(0..5), &(&1 / 2))])
  defp value(:category, "id"), do: member_of(@strings)
  defp value(:category_bools, "id"), do: one_of([member_of(@strings), boolean()])
  defp value(:category_empty, "id"), do: member_of(["" | @strings])
  defp value(:text, "id"), do: member_of(@strings)
  defp value(:binary, "id"), do: member_of([<<255, 1>>, <<255>>, <<1, 255>>, "e1"])
  defp value(:pair, "h"), do: member_of(["a", "b", "ab"])
  defp value(:text_pair, "h"), do: member_of(["a", "b", "ab"])
  defp value(_form, "id"), do: integer(0..4)

  defp schema(form) do
    fields =
      Map.new(types(form), fn {name, type} -> {name, %{type: type, identity: true}} end)

    Schema.new!(
      Map.merge(fields, %{"t" => %{type: :number, window: true}, "v" => %{type: :number}})
    )
  end

  defp header(form),
    do: Enum.sort(Map.to_list(types(form))) ++ [{"t", :number}, {"v", :number}]

  defp row(form) do
    fixed_map(
      Map.merge(
        Map.new(types(form), fn {name, _type} -> {name, value(form, name)} end),
        %{"t" => integer(0..39), "v" => one_of([integer(0..3), constant(nil)])}
      )
    )
  end

  defp table(rows, form, span) do
    rows = Enum.sort_by(rows, & &1["t"])
    columns = for {name, type} <- header(form), do: {name, type, Enum.map(rows, & &1[name])}
    Table.new!(columns, origin: %{source: "s", resolution: 1, window: "t", span: span})
  end

  defp case_gen do
    gen all(
          form <- member_of(@forms),
          rows <- list_of(row(form), min_length: 1, max_length: 40),
          span <- member_of([10, nil]),
          settled <- member_of([nil, 10, 20, 40]),
          picks <-
            list_of(tuple({integer(0..1_000), member_of([:row, :identity, :absent, :other])}),
              max_length: 25
            ),
          others <- list_of(row(form), min_length: 1, max_length: 4),
          inserts <- list_of(row(form), max_length: 4)
        ) do
      %{
        form: form,
        rows: rows,
        span: span,
        settled: settled,
        picks: picks,
        others: others,
        inserts: inserts
      }
    end
  end

  # A held row, its identity and window alone, a held row under an identity none holds,
  # or a generated row, whose identity may be held elsewhere.
  defp retraction(c, {n, how}) do
    row = Enum.at(c.rows, rem(n, length(c.rows)))

    case how do
      :row -> row
      :identity -> Map.take(row, identity(c.form) ++ ["t"])
      :absent -> Map.put(row, "id", absent(c.form))
      :other -> Enum.at(c.others, rem(n, length(c.others)))
    end
  end

  defp absent(form) when form in [:int, :float, :mixed, :pair, :text_pair], do: 99
  defp absent(_form), do: "e111"

  defp whole(table),
    do: for({chunk, 0, n} <- Table.chunks(table), n == Chunk.size(chunk), do: chunk)

  defp sorted(index), do: Map.new(index, fn {key, ids} -> {key, Enum.sort(ids)} end)

  @tag verifies: "retract-identity"
  property "a retraction of every identity form withdraws the rows the reference does, every chunk byte for byte" do
    check all(c <- case_gen(), max_runs: 300) do
      schema = schema(c.form)
      held = table(c.rows, c.form, c.span)
      retract = Enum.map(c.picks, &retraction(c, &1))
      settled = if c.span, do: c.settled

      change = %{
        insert: c.inserts,
        retract: retract,
        replace: [],
        schema: schema,
        settled: settled,
        thinned: false
      }

      state = %{
        header: header(c.form),
        origin: Table.origin(held),
        chunks: whole(held),
        next: held.next
      }

      {chunks, _next, faults, unheld} = ApplyReference.run(state, change)
      chunks = Enum.reject(chunks, &(Chunk.size(&1) == 0))

      {applied, faults_now, unheld_now} = Table.apply(held, change)
      assert AsRead.chunks(whole(applied), chunks) == chunks
      assert faults_now == faults
      assert unheld_now == unheld

      # Through the holding's identity index, as a push drains it, where its chunks keep
      # their ids: laid by row count.
      if c.span == nil do
        index = Identity.build(held, identity(c.form))
        {indexed, faults_now, unheld_now, index} = Table.apply_indexed(held, change, index)
        assert AsRead.chunks(whole(indexed), chunks) == chunks
        assert faults_now == faults
        assert unheld_now == unheld
        assert sorted(index) == sorted(Identity.build(indexed, identity(c.form)))
      end
    end
  end
end
