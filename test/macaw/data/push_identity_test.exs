defmodule Macaw.Data.PushIdentityTest do
  @moduledoc """
  A retraction found by its identity (spec/01 §4, §4.2, macaw_data#324): the holding keeps
  an index from each identity to the chunks holding it, and a chunk's rows of an identity
  are found in its identity columns where they lie, so a retraction is a lookup, not a
  scan. What a drain answers is unchanged: every chunk it holds is byte for byte the one
  `Macaw.Data.Test.ApplyReference` (`Table.Apply` before macaw_data#204, which reads every
  row) builds from the same change, and its errors and counts are the same.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Source.Push
  alias Macaw.Data.Source.Push.Changes
  alias Macaw.Data.Table.{Chunk, Identity}
  alias Macaw.Data.Test.{ApplyReference, AsRead}

  # Holdings of each layout: no window field (identity one number, a number and a
  # category, a category); a number window laid in slots of 10, and one laid by row count;
  # and a schema with no identity, whose retractions are matched by the whole row.
  @kinds [:none, :pair, :name, :slots, :count, :plain]

  defp schema(kind) do
    fields =
      case kind do
        :none -> %{"id" => id(), "v" => num(), "c" => cat()}
        :pair -> %{"id" => id(), "h" => %{type: :category, identity: true}, "v" => num()}
        :name -> %{"c" => %{type: :category, identity: true}, "v" => num()}
        :slots -> %{"t" => %{type: :number, window: true}, "id" => id(), "v" => num()}
        :count -> %{"t" => %{type: :number, window: true}, "id" => id(), "v" => num()}
        :plain -> %{"id" => num(), "v" => num()}
      end

    Schema.new!(fields)
  end

  defp id, do: %{type: :number, identity: true}
  defp num, do: %{type: :number}
  defp cat, do: %{type: :category}

  defp window?(kind), do: kind in [:slots, :count]
  defp served(:slots), do: [resolution: 1]
  defp served(_kind), do: []
  defp chunk_span(:slots), do: [chunk_span: 10]
  defp chunk_span(_kind), do: []

  defp describe(_name), do: {:error, :pushed}

  # -- generators -------------------------------------------------------------------------

  # An identity's value, mostly an integer from a few (so rows share one), now and then
  # the float equal to it, a fraction, or none.
  defp id_value,
    do:
      frequency([
        {8, integer(0..12)},
        {2, map(integer(0..12), &(&1 / 1))},
        {1, constant(2.5)},
        {1, constant(nil)}
      ])

  defp row(kind) do
    base = %{
      "id" => id_value(),
      "v" => one_of([integer(0..3), float(min: 0.0, max: 2.0), constant(nil)])
    }

    extra =
      case kind do
        :none -> %{"c" => member_of(["a", "b", nil])}
        :pair -> %{"h" => member_of(["x", "y", "x", nil])}
        :name -> %{"c" => member_of(["a", "b", "c", "d", true, nil])}
        k when k in [:slots, :count] -> %{"t" => one_of([integer(0..45), constant(nil)])}
        :plain -> %{}
      end

    fixed_map(Map.merge(base, extra))
  end

  # How a retraction is made of a row the holding has or had: the row; only its identity
  # (and window) fields; its identity spelled as a float; an identity never held; another
  # value or another window value; no identity at all, by its value alone.
  defp retraction(kind, row, how) do
    names = identity(kind) ++ if(window?(kind), do: ["t"], else: [])

    case how do
      :row -> row
      :identity -> Map.take(row, names)
      :float -> Map.update(row, "id", nil, &(&1 && &1 / 1))
      :absent -> Map.put(row, "id", 999)
      :changed -> Map.update(row, "v", 7, &((&1 || 0) + 7))
      :moved -> if window?(kind), do: Map.update(row, "t", 3, &((&1 || 0) + 1)), else: row
      :anonymous -> Map.take(row, ["v"])
    end
  end

  defp identity(:pair), do: ["h", "id"]
  defp identity(:name), do: ["c"]
  defp identity(:plain), do: []
  defp identity(_kind), do: ["id"]

  defp hows,
    do:
      frequency(
        [{4, constant(:row)}, {4, constant(:identity)}, {1, constant(:float)}] ++
          Enum.map([:absent, :changed, :moved, :anonymous], &{1, constant(&1)})
      )

  defp step(kind) do
    gen all(
          inserts <- list_of(row(kind), max_length: 6),
          picks <- list_of(tuple({integer(0..10_000), hows()}), max_length: 4),
          replace <- replace(kind)
        ) do
      %{inserts: inserts, picks: picks, replace: replace}
    end
  end

  # A range replacement now and then: the whole range, limited to some identities or not,
  # or with a window field a range of it.
  defp replace(kind) do
    one_of([
      constant([]),
      constant([]),
      gen all(
            ids <- one_of([constant(nil), list_of(integer(0..12), min_length: 1, max_length: 3)]),
            from <- if(window?(kind), do: member_of([nil, 5, 20]), else: constant(nil)),
            to <- if(window?(kind), do: member_of([nil, 30]), else: constant(nil)),
            rows <- list_of(row(kind), max_length: 3)
          ) do
        ids = if kind in [:none, :slots, :count] and ids, do: ids, else: nil
        [%{from: from, to: to, identities: ids, rows: rows}]
      end
    ])
  end

  defp case_gen(held) do
    gen all(
          kind <- member_of(@kinds),
          held <- held.(kind),
          claim <- if(kind == :slots, do: member_of([nil, 10, 20]), else: constant(nil)),
          thinned <- frequency([{5, constant(false)}, {1, constant(true)}]),
          # A limit the holding reaches, so the oldest rows are dropped (no window field),
          # and one of 0 or below, which holds nothing.
          limit <-
            if(window?(kind),
              do: constant(100_000),
              else:
                frequency([{8, constant(100_000)}, {2, integer(5..25)}, {1, member_of([0, -3])}])
            ),
          steps <- list_of(step(kind), min_length: 1, max_length: 4)
        ) do
      %{kind: kind, held: held, claim: claim, thinned: thinned, limit: limit, steps: steps}
    end
  end

  # -- the holding and the reference ------------------------------------------------------

  defp start(%{kind: kind, held: held, claim: claim, thinned: thinned} = c) do
    schema = schema(kind)
    ref = make_ref()

    served =
      [position: 1, complete_until: claim, capped: thinned] ++ served(kind)

    snapshot = Delivery.new!(held, schema: Schema.version(schema), served: served)
    push = Push.new!(:held, ref, [limit: Map.get(c, :limit, 100_000)] ++ chunk_span(kind))
    {:ok, push} = Push.receive(push, Push.schema_message(ref, schema))
    push = push |> Push.snapshot(snapshot) |> Push.drain(&describe/1)
    {[], push} = Push.take_errors(push)
    {push, ref, schema}
  end

  defp chunks(table), do: for({chunk, 0, _n} <- Table.chunks(table), do: chunk)

  defp header(table),
    do: for(name <- Table.names(table), do: {name, Table.column_type(table, name)})

  # The table's chunks whole, as `Table.apply/2` takes them: a view of part of its chunk,
  # left by a trim, is that part's rows packed again under the chunk's id.
  defp whole(table) do
    for {chunk, first, count} <- Table.chunks(table) do
      if first == 0 and count == Chunk.size(chunk) do
        chunk
      else
        {:ok, chunk} =
          Chunk.of_rows(header(table), Chunk.rows(chunk, first, count), Chunk.id(chunk))

        chunk
      end
    end
  end

  # The change `drain/2` hands `Table.apply/2`, applied by the reference: the chunks it
  # builds, and the errors and unheld count a drain records. A holding is thinned once it
  # is capped.
  defp reference(push, delivery, schema) do
    %Delivery{rows: table, served: served} = Push.held(push)
    {:ok, rows} = Delivery.named_rows(delivery)
    {change, before, after_} = Changes.validate(delivery, rows, schema, bound: nil)

    state = %{
      header: header(table),
      origin: Table.origin(table),
      chunks: whole(table),
      next: table.next
    }

    thinned = served.capped or served.reduced_by != nil

    change =
      Map.merge(change, %{schema: schema, settled: served.complete_until, thinned: thinned})

    {chunks, _next, faults, unheld} = ApplyReference.run(state, change)
    {Enum.reject(chunks, &(Chunk.size(&1) == 0)), before ++ faults ++ after_, unheld}
  end

  # What is held after the drain: the reference's chunks, byte for byte, as read; past the
  # limit, their rows without the oldest. A late row of a holding laid by row count is a
  # side row of its chunk's delta (macaw_data#356), where the reference writes the chunk
  # again whole, so such a chunk is compared as read (`AsRead`): its side rows merged, the
  # reference's chunk byte for byte, and reading so from its base and delta.
  defp same_held?(push, chunks, limit) do
    table = Push.held(push).rows
    rows = for chunk <- chunks, row <- Chunk.rows(chunk, 0, Chunk.size(chunk)), do: row

    cond do
      length(rows) > max(limit, 0) ->
        Table.rows!(table) == Enum.drop(rows, length(rows) - max(limit, 0))

      length(chunks(table)) != length(chunks) ->
        false

      true ->
        AsRead.chunks(chunks(table), chunks) == chunks
    end
  end

  # The index the holding keeps, and the one built afresh from what it holds: equal, so
  # every row is indexed under its chunk, and nothing no longer held is.
  defp kept(%Push{index: nil}), do: nil
  defp kept(%Push{index: {fields, index}}), do: {fields, sorted(index)}

  defp built(%Push{index: nil}), do: nil

  defp built(%Push{index: {fields, _index}} = push),
    do: {fields, sorted(Identity.build(Push.held(push).rows, fields))}

  defp sorted(index), do: Map.new(index, fn {key, ids} -> {key, Enum.sort(ids)} end)

  defp run(%{kind: kind, held: held, steps: steps} = c) do
    {push, ref, schema} = start(c)

    Enum.reduce(steps, {push, held}, fn step, {push, pool} ->
      retracted =
        for {n, how} <- step.picks, pool != [] do
          retraction(kind, Enum.at(pool, rem(n, length(pool))), how)
        end

      delivery =
        Delivery.new!(step.inserts,
          schema: Schema.version(schema),
          retracted: retracted,
          replace: step.replace,
          served: served(kind)
        )

      {chunks, errors, unheld} = reference(push, delivery, schema)
      ignored = Map.get(push.ignored, :unheld, 0)

      {:ok, push} =
        Push.receive(push, Push.increment_message(ref, Push.position(push) + 1, delivery))

      push = Push.drain(push, &describe/1)
      {taken, push} = Push.take_errors(push)

      assert same_held?(push, chunks, Map.get(c, :limit, 100_000))
      assert taken == errors
      assert Map.get(push.ignored, :unheld, 0) - ignored == unheld
      assert kept(push) == built(push)

      {push, pool ++ step.inserts ++ Enum.flat_map(step.replace, & &1.rows)}
    end)
    |> trimmed(kind)
  end

  # A trim at last, with a window field: the chunks it drops leave the index with them.
  defp trimmed({push, _pool}, kind) do
    if window?(kind) do
      for from <- [10, 40, 100] do
        assert {:ok, push} = Push.trim(push, from)
        assert kept(push) == built(push)
      end
    end
  end

  @tag verifies: "push-retract-identity"
  property "a drain over small holdings of every layout answers what reading every row does" do
    check all(c <- case_gen(&list_of(row(&1), max_length: 30)), max_runs: 300) do
      run(c)
    end
  end

  # The case CI's seed 599735 found (macaw_data#372's pipeline): a holding laid by row
  # count whose last rows have no window value, so a replacement's row at 31 is late and
  # goes in as a side row before them (macaw_data#356), where the reference writes the
  # chunk again. The chunk reads as the reference's, byte for byte.
  @tag verifies: "push-retract-identity"
  test "a late row placed before rows with no window value is the reference's chunk as read" do
    row = fn id, t, v -> %{"id" => id, "t" => t, "v" => v} end

    run(%{
      limit: 100_000,
      kind: :count,
      held: [row.(0, 0, 0)],
      claim: nil,
      thinned: false,
      steps: [
        %{
          replace: [%{rows: [row.(0, 0, 0), row.(0, 0, 0)], to: nil, from: nil, identities: [4]}],
          inserts: [row.(0, 0, 0), row.(0, nil, 0), row.(0, nil, 0), row.(0, 0, 0)],
          picks: []
        },
        %{
          replace: [
            %{
              rows: [row.(10, 31, nil), row.(0, nil, 0.27660304804879887)],
              to: nil,
              from: 5,
              identities: nil
            }
          ],
          inserts: [],
          picks: []
        },
        %{
          replace: [
            %{
              rows: [row.(1, nil, 0.8850464752141087), row.(7, nil, nil)],
              to: 30,
              from: nil,
              identities: nil
            }
          ],
          inserts: [row.(9, 39, 0), row.(12, 9, nil), row.(3, 13, nil)],
          picks: []
        }
      ]
    })
  end

  # Holdings of more than one chunk laid by row count: a chunk of 8,192 rows and part of
  # another, the identities spread over both, so the index names the chunk a retraction
  # is in, the rows after a cut move up, and a replacement drops a whole chunk.
  defp big(kind) do
    if window?(kind) or kind == :name do
      list_of(row(kind), max_length: 30)
    else
      bind(integer(1..300), fn extra ->
        constant(
          for i <- 0..(8_192 + extra - 1) do
            row = %{"id" => rem(i * 7, 8_300), "v" => rem(i, 3)}

            case kind do
              :none -> Map.put(row, "c", Enum.at(["a", "b"], rem(i, 2)))
              :pair -> Map.put(row, "h", Enum.at(["x", "y"], rem(i, 2)))
              :plain -> row
            end
          end
        )
      end)
    end
  end

  @tag verifies: "push-retract-identity"
  property "a drain over holdings of more than one chunk answers what reading every row does" do
    check all(c <- case_gen(&big/1), max_runs: 12) do
      run(c)
    end
  end

  @tag verifies: "push-retract-identity"
  test "a changed row of a board is found by its identity, wherever its chunk is" do
    schema = schema(:none)
    rows = for i <- 0..9_999, do: %{"id" => i, "v" => 0, "c" => "a"}
    c = %{kind: :none, held: rows, claim: nil, thinned: false, steps: []}
    {push, ref, _schema} = start(c)

    # Three rows moved, in both chunks, one of them twice.
    push =
      Enum.reduce([{3, 1}, {9_000, 2}, {3, 5}], push, fn {id, v}, push ->
        delivery =
          Delivery.new!([%{"id" => id, "v" => v, "c" => "a"}],
            schema: Schema.version(schema),
            retracted: [%{"id" => id}]
          )

        {:ok, push} =
          Push.receive(push, Push.increment_message(ref, Push.position(push) + 1, delivery))

        Push.drain(push, &describe/1)
      end)

    assert {[], push} = Push.take_errors(push)
    held = Table.rows!(Push.held(push).rows)
    assert length(held) == 10_000

    assert Enum.take(held, -2) == [
             %{"id" => 9_000, "v" => 2, "c" => "a"},
             %{"id" => 3, "v" => 5, "c" => "a"}
           ]

    assert Enum.count(held, &(&1["id"] == 3)) == 1
  end

  @tag verifies: "push-retract-identity"
  test "a trim of a holding laid by row count drops the rows of the chunks it drops from the index" do
    rows = for i <- 0..8_249, do: %{"t" => i, "id" => rem(i, 9_000), "v" => 1}
    c = %{kind: :count, held: rows, claim: nil, thinned: false, steps: []}
    {push, ref, schema} = start(c)
    assert {:ok, push} = Push.trim(push, 8_200)
    assert [{_chunk, 0, 58}] = Table.chunks(Push.held(push).rows)
    assert kept(push) == built(push)

    # A row the trim dropped is not held; one it kept is retracted.
    delivery =
      Delivery.new!([],
        schema: Schema.version(schema),
        retracted: [%{"id" => 5, "t" => 5}, %{"id" => 8_200, "t" => 8_200}]
      )

    {:ok, push} =
      Push.receive(push, Push.increment_message(ref, Push.position(push) + 1, delivery))

    push = Push.drain(push, &describe/1)
    assert {[], push} = Push.take_errors(push)
    assert push.ignored == %{trimmed: 1}
    assert Table.size(Push.held(push).rows) == 57
    assert kept(push) == built(push)
  end
end
