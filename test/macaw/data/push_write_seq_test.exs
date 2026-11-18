defmodule Macaw.Data.PushWriteSeqTest do
  @moduledoc """
  A held chunk's routing version `{id, write_seq}` (macaw_data#377, spec/01 §1.1.3, §4):
  for generated holdings and drains of increments and snapshots, each held chunk's
  `Push.write_seq/2` moves by one exactly on each drain that changes it (`changed/1`) and
  never otherwise, a chunk laid new starting at 1 and one dropped having none, and a
  `trim/2` drops the counts of the chunks it drops.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Source.Push
  alias Macaw.Data.Table.Chunk

  @schema Schema.new!(%{
            "t" => %{type: :number, window: true},
            "id" => %{type: :number, identity: true},
            "s" => %{type: :text}
          })

  defp row(id, t), do: %{"t" => t, "id" => id, "s" => "s#{rem(id, 4)}"}
  defp describe(_name), do: {:error, :pushed}

  defp ids(push),
    do: for({c, _, _} <- Table.chunks(Push.held(push).rows), uniq: true, do: Chunk.id(c))

  # The counts the drain's changes give the counts before.
  defp expected(seqs, %{changed: changed, dropped: dropped}) do
    seqs = Map.drop(seqs, dropped)
    Enum.reduce(changed, seqs, fn {id, _v}, s -> Map.update(s, id, 1, &(&1 + 1)) end)
  end

  defp held_seqs!(push, seqs) do
    for id <- ids(push), do: assert(Push.write_seq(push, id) == Map.fetch!(seqs, id))
  end

  defp message(push, {:snapshot, ts}) do
    rows = for {t, i} <- Enum.with_index(ts), do: row(i, t)
    served = [position: push.position, resolution: 1]

    Push.snapshot_message(
      push.ref,
      Delivery.new!(rows, schema: Schema.version(@schema), served: served)
    )
  end

  defp message(push, {:increment, ts, retracts}) do
    {:ok, held} = Table.rows(Push.held(push).rows)
    insert = for {t, i} <- Enum.with_index(ts), do: row(1_000 * (push.position + 1) + i, t)

    retracted =
      for n <- retracts,
          held != [],
          uniq: true,
          do: Map.take(Enum.at(held, rem(n, length(held))), ["id", "t"])

    d =
      Delivery.new!(insert,
        schema: Schema.version(@schema),
        served: [resolution: 1],
        retracted: retracted
      )

    Push.increment_message(push.ref, push.position + 1, d)
  end

  defp step_gen do
    one_of([
      map(list_of(integer(0..40), min_length: 1, max_length: 20), &{:snapshot, &1}),
      map({list_of(integer(0..50), max_length: 6), list_of(integer(0..100), max_length: 3)}, fn
        {i, r} -> {:increment, i, r}
      end)
    ])
  end

  @tag verifies: ["push-write-seq", "sources-table-chunk-identity"]
  property "a held chunk's write_seq moves by one on each drain that changes it, never otherwise" do
    check all(
            first <- list_of(integer(0..40), min_length: 1, max_length: 30),
            steps <- list_of({step_gen(), member_of([nil, 10, 25])}, max_length: 6)
          ) do
      ref = make_ref()

      {:ok, push} =
        Push.receive(Push.new!(:w, ref, chunk_span: 4), Push.schema_message(ref, @schema))

      {:ok, push} = Push.receive(push, message(push, {:snapshot, first}))
      push = Push.drain(push, &describe/1)
      seqs = expected(%{}, Push.changed(push))
      held_seqs!(push, seqs)
      assert Enum.all?(ids(push), &(Push.write_seq(push, &1) == 1))

      Enum.reduce(steps, {push, seqs}, fn {step, trim}, {push, seqs} ->
        {:ok, received} = Push.receive(push, message(push, step))
        drained = Push.drain(received, &describe/1)
        seqs = expected(seqs, Push.changed(drained))
        held_seqs!(drained, seqs)

        if trim do
          {:ok, trimmed} = Push.trim(drained, trim)
          gone = Push.changed(trimmed).dropped -- Push.changed(drained).dropped
          seqs = Map.drop(seqs, gone)
          held_seqs!(trimmed, seqs)
          for id <- gone, do: assert(Push.write_seq(trimmed, id) == nil)
          {trimmed, seqs}
        else
          {drained, seqs}
        end
      end)
    end
  end
end
