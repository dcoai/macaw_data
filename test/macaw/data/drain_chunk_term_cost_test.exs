defmodule Macaw.Data.DrainChunkTermCostTest do
  @moduledoc """
  What a one-row change costs as the holding grows (macaw_data#407, spec/01 §1.1.4, §4): a
  source manager holds hundreds to thousands of chunks, and every change drains through
  `Push`/`Table.apply`, so a change costs the chunks it writes, found by their places, and
  not a pass over every chunk held. Two holdings of the same rows a chunk, 32 and 1,000
  chunks, take the same one-row change, and the larger costs at most a small multiple of
  the smaller: a drain into the last chunk, the first after a snapshot (which reads the
  served window's ends), a row opening a new slot, a late row, a retraction and a range
  replacement. Before macaw_data#407 each was 12 to 40 times as much at 1,000 chunks, some
  50 reductions a chunk held. Measured on the Elixir path, which CI's test-elixir job runs without
  the kernels.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Source.Push
  alias Macaw.Data.Test.Work

  @schema Schema.new!(%{
            "id" => %{type: :number, identity: true},
            "t" => %{type: :number, window: true},
            "v" => %{type: :number}
          })

  # 10 rows a chunk, in slots of 10.
  @per 10

  defp work(fun) do
    {work, _out} = Work.reductions(fun, native: :normal_schedulers)
    work
  end

  defp describe(_name), do: {:error, :pushed}

  defp rows(chunks),
    do: for(i <- 0..(chunks * @per - 1), do: %{"id" => i, "t" => i, "v" => rem(i, 7)})

  # A push holding `chunks` chunks from a snapshot, with a one-row increment received and
  # not yet drained: its served window stated, or none, so the drain reads its ends.
  defp received(chunks, window?) do
    ref = make_ref()
    push = Push.new!(:s, ref, chunk_span: @per)

    served =
      [resolution: 1, position: 0] ++ if(window?, do: [window: [0, chunks * @per]], else: [])

    snapshot = Delivery.new!(rows(chunks), schema: Schema.version(@schema), served: served)
    {:ok, push} = Push.receive(push, Push.schema_message(ref, @schema))
    {:ok, push} = Push.receive(push, Push.snapshot_message(ref, snapshot))
    push = Push.drain(push, &describe/1)

    increment =
      Delivery.new!([%{"id" => -1, "t" => chunks * @per - 0.5, "v" => 1}],
        schema: Schema.version(@schema),
        served: [resolution: 1]
      )

    {:ok, push} = Push.receive(push, Push.increment_message(ref, 1, increment))
    push
  end

  defp drained(chunks, window?) do
    push = received(chunks, window?)

    work(fn ->
      drained = Push.drain(push, &describe/1)
      [] = drained.errors
      drained
    end)
  end

  defp held(chunks) do
    ids = Enum.to_list(0..(chunks * @per - 1))

    Table.new!(
      [{"id", :number, ids}, {"t", :number, ids}, {"v", :number, Enum.map(ids, &rem(&1, 7))}],
      origin: %{source: "s", resolution: 1, window: "t", span: @per}
    )
  end

  defp change(fields),
    do:
      Map.merge(
        %{insert: [], retract: [], replace: [], schema: @schema, settled: nil, thinned: false},
        Map.new(fields)
      )

  # One-row changes into a holding of `chunks` chunks: a row opening a new slot after the
  # last, a late row into the middle chunk, a retraction of the last row, and a range
  # replacing the last slot's last rows.
  defp applied(chunks) do
    table = held(chunks)
    last = chunks * @per - 1
    middle = div(chunks, 2) * @per + 3.5

    range = %{
      from: last - 3,
      to: last + 1,
      identities: nil,
      rows: [%{"id" => -2, "t" => last, "v" => 2}]
    }

    for change <- [
          insert: [%{"id" => -1, "t" => last + @per, "v" => 1}],
          insert: [%{"id" => -1, "t" => middle, "v" => 1}],
          retract: [%{"id" => last, "t" => last}],
          replace: [range]
        ] do
      change = change([change])
      work(fn -> Table.apply(table, change) end)
    end
  end

  # Measured 2026-11-19 on the native path, reductions at 32 and 1,000 chunks: a drain into
  # the last chunk 2,989 and 4,037 (4,256 and 49,529 before macaw_data#407); the first after
  # a snapshot 3,325 and 4,373 (4,806 and 56,854); a row opening a new slot 1,630 and 2,726
  # (3,404 and 65,156); a retraction 1,457 and 2,505 (2,792 and 50,334); a range 3,455 and
  # 4,618 (5,352 and 75,833). What grows is reading that each view is whole, about one
  # reduction a chunk held.
  @multiple 2.5

  @tag verifies: "drain-chunk-term-cost"
  @tag timeout: 300_000
  test "a one-row change into 1,000 chunks costs a small multiple of the same into 32" do
    for window? <- [true, false] do
      few = drained(32, window?)
      many = drained(1_000, window?)
      assert many <= @multiple * few, "drain, window stated #{window?}: #{few} to #{many}"
    end

    names = ["new slot", "late row", "retraction", "range"]

    for {name, few, many} <- Enum.zip([names, applied(32), applied(1_000)]) do
      assert many <= @multiple * few, "#{name}: #{few} to #{many}"
    end
  end
end
