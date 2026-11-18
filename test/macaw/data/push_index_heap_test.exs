defmodule Macaw.Data.PushIndexHeapTest do
  @moduledoc """
  A push holding's identity index costs its heap nothing per row (macaw_data#373, spec/01
  §4.2): it is built the first time a drain retracts, never when a holding starts, and
  held packed off the heap, so a holding of 50,000 rows holds, beyond a holding of 500,
  only its further chunks' references, whether or not a retraction has built its index.
  macaw_live copies a page's monitor, and the holdings in it, into each turn, so such a
  copy is independent of the rows held.
  """
  use ExUnit.Case, async: true

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Source.Push

  @schema Schema.new!(%{
            "id" => %{type: :number, identity: true},
            "x" => %{type: :number},
            "y" => %{type: :number},
            "v" => %{type: :number}
          })
  @types %{"id" => :number, "x" => :number, "y" => :number, "v" => :number}

  defp describe(_name), do: {:error, :pushed}

  # macaw_live's reference board of `n` items, held: identity `id`, three number columns.
  defp board(n) do
    ids = Enum.to_list(0..(n - 1))

    table =
      Table.new!([
        {"id", :number, ids},
        {"x", :number, Enum.map(ids, &rem(&1, 50))},
        {"y", :number, Enum.map(ids, &div(&1, 50))},
        {"v", :number, List.duplicate(0, n)}
      ])

    snapshot =
      Delivery.new!(table, types: @types, schema: Schema.version(@schema), served: [position: 1])

    ref = make_ref()
    push = Push.new!(:board, ref, limit: 1_000_000)
    {:ok, push} = Push.receive(push, Push.schema_message(ref, @schema))
    {ref, push |> Push.snapshot(snapshot) |> Push.drain(&describe/1)}
  end

  # The holding after a drain moving item `id`: retracted by its identity, inserted again.
  defp moved({ref, push}, id) do
    increment =
      Delivery.new!([%{"id" => id, "x" => 1, "y" => 1, "v" => 7}],
        types: @types,
        schema: Schema.version(@schema),
        retracted: [%{"id" => id}]
      )

    {:ok, push} =
      Push.receive(push, Push.increment_message(ref, Push.position(push) + 1, increment))

    drained = Push.drain(push, &describe/1)
    assert {[], drained} = Push.take_errors(drained)
    drained
  end

  defp chunks(push), do: length(Table.chunks(Push.held(push).rows))

  # Measured 2026-11-18: a holding of 500 rows 503 words, of 50,000 rows 1,643 (485,983
  # and 5,417 before macaw_data#373, the index a map on the heap, an entry a row); after a
  # retraction 587 and 1,767. The 50,000 rows' six further chunks cost about 190 words
  # each: their structs, ids and references to their buffers.
  @per_chunk 250

  @tag verifies: "push-index-heap"
  @tag timeout: 120_000
  test "a holding of 50,000 rows holds only its chunk references beyond one of 500" do
    {_ref, few} = small = board(500)
    {_ref, many} = large = board(50_000)
    more = chunks(many) - chunks(few)

    held = :erts_debug.flat_size(many) - :erts_debug.flat_size(few)
    assert held <= more * @per_chunk, "held: #{held} words for #{more} more chunks"

    retracted =
      :erts_debug.flat_size(moved(large, 25_000)) - :erts_debug.flat_size(moved(small, 250))

    assert retracted <= more * @per_chunk,
           "after a retraction: #{retracted} words for #{more} more chunks"
  end
end
