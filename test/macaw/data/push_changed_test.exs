defmodule Macaw.Data.PushChangedTest do
  @moduledoc """
  `Push.changed/1` answers what the last drain changed (macaw_data#378, spec/01 §4): for
  generated holdings in event time and by row count at a limit, and drains of several
  increments (insertions in order and late, retractions, range replacements) and
  snapshots, `changed` and `dropped` are exactly the difference between the holding's
  `{id, version}` chunks before the drain and after, a `trim/2` after it adding the chunks
  it drops.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Source.Push
  alias Macaw.Data.Table.Chunk

  defp schema(:slots),
    do:
      Schema.new!(%{
        "t" => %{type: :number, window: true},
        "id" => %{type: :number, identity: true},
        "s" => %{type: :text}
      })

  defp schema(:rows),
    do:
      Schema.new!(%{
        "t" => %{type: :number},
        "id" => %{type: :number, identity: true},
        "s" => %{type: :text}
      })

  defp row(id, t), do: %{"t" => t, "id" => id, "s" => "s#{rem(id, 4)}"}

  defp describe(_name), do: {:error, :pushed}

  defp versions(nil), do: []

  defp versions(push) do
    case Push.held(push) do
      nil -> []
      held -> for {c, _, _} <- Table.chunks(held.rows), do: {Chunk.id(c), Chunk.version(c)}
    end
  end

  defp difference(old, new) do
    ids = MapSet.new(new, &elem(&1, 0))

    %{
      changed: Enum.sort(Enum.uniq(new -- old)),
      dropped:
        old |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.reject(&(&1 in ids)) |> Enum.sort()
    }
  end

  defp sorted(%{changed: c, dropped: d}), do: %{changed: Enum.sort(c), dropped: Enum.sort(d)}

  defp message(push, kind, {:snapshot, ts}, _seq) do
    rows = for {t, i} <- Enum.with_index(ts), do: row(i, t)

    snap =
      Delivery.new!(rows,
        schema: Schema.version(schema(kind)),
        served: [position: push.position, resolution: 1]
      )

    Push.snapshot_message(push.ref, snap)
  end

  defp message(push, kind, {:increment, inserts, retracts, ranges}, seq) do
    held = if Push.held(push), do: elem(Table.rows(Push.held(push).rows), 1), else: []
    insert = for {t, i} <- Enum.with_index(inserts), do: row(10_000 * seq + i, t)

    retracted =
      for n <- retracts, held != [] do
        held |> Enum.at(rem(n, length(held))) |> Map.take(["id", "t"])
      end
      |> Enum.uniq()

    replace =
      if kind == :slots,
        do:
          for(
            {from, w} <- ranges,
            do: %{from: from, to: from + w, rows: [row(20_000 * seq + from, from)]}
          ),
        else: []

    d =
      Delivery.new!(insert,
        schema: Schema.version(schema(kind)),
        served: [resolution: 1],
        retracted: retracted,
        replace: replace
      )

    Push.increment_message(push.ref, seq, d)
  end

  defp step_gen do
    one_of([
      map(list_of(integer(0..40), max_length: 30), &{:snapshot, &1}),
      map(
        {list_of(integer(0..50), max_length: 8), list_of(integer(0..100), max_length: 4),
         list_of({integer(0..40), integer(1..10)}, max_length: 1)},
        fn {i, r, g} -> {:increment, i, r, g} end
      )
    ])
  end

  @tag verifies: "push-changed"
  property "a drain's changed and dropped are what comparing the holding's chunks finds" do
    check all(
            kind <- member_of([:slots, :rows]),
            first <- list_of(integer(0..40), min_length: 1, max_length: 30),
            drains <- list_of(list_of(step_gen(), min_length: 1, max_length: 3), max_length: 4),
            limit <- member_of([1_000, 20]),
            trim <- member_of([nil, 10])
          ) do
      ref = make_ref()

      {:ok, push} =
        Push.receive(
          Push.new!(:c, ref, limit: limit, chunk_span: 4),
          Push.schema_message(ref, schema(kind))
        )

      {:ok, push} = Push.receive(push, message(push, kind, {:snapshot, first}, 0))
      push = Push.drain(push, &describe/1)
      assert sorted(Push.changed(push)) == difference([], versions(push))

      Enum.reduce(drains, push, fn steps, push ->
        before = versions(push)

        received =
          steps
          |> Enum.with_index(push.position + 1)
          |> Enum.reduce(push, fn {step, seq}, acc ->
            {:ok, acc} = Push.receive(acc, message(acc, kind, step, seq))
            acc
          end)

        drained = Push.drain(received, &describe/1)
        assert sorted(Push.changed(drained)) == difference(before, versions(drained))

        if trim && kind == :slots do
          {:ok, trimmed} = Push.trim(drained, trim)
          assert sorted(Push.changed(trimmed)) == difference(before, versions(trimmed))
          trimmed
        else
          drained
        end
      end)
    end
  end
end
