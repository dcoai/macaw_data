defmodule Macaw.Data.ManagersMemoryOwnedTest do
  @moduledoc """
  A holding's chunks hold buffers of their own (macaw_data#417, spec/01 §6.4.5): a read
  laid as several chunks is packed once and each chunk cut from it, and each cut is
  copied out of the read's buffers, so no two chunks share a parent binary and a chunk's
  bytes are freed with it. A trimmed edge made whole and a withdrawal's cut own theirs
  too; a column that is a whole buffer already is kept as it is, nothing copied.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Source.{Description, Manager}
  alias Macaw.Data.Table.{Chunk, Column}

  @t0 ~U[2026-01-01 00:00:00Z]

  defp schema,
    do:
      Schema.new!(%{
        "t" => %{type: :number, window: true},
        "id" => %{type: :number, identity: true},
        "c" => %{type: :category},
        "s" => %{type: :text},
        "v" => %{type: :number}
      })

  defp row(t) do
    %{
      "t" => t,
      "id" => t,
      "c" => Enum.at(["red", "green", nil, "blue"], rem(t, 4)),
      "s" => if(rem(t, 5) == 0, do: nil, else: "host-#{rem(t, 7)}"),
      "v" => rem(t, 97) * 1.0
    }
  end

  defp describe(_name), do: {:error, :described}

  defp within?(t, [a, b]), do: (a == nil or t >= a) and (b == nil or t <= b)

  # A manager holding `n` rows, one a unit of `t`, every row subscribed: each read the
  # planner asks answered and laid in chunks of `span` (a read of many slots is several
  # chunks of one packing); the publication of all of them.
  defp laid(n, span) do
    description = Description.new!(schema: schema(), supports: [:window], chunk_span: span)
    {:ok, m} = Manager.new(:svc, description, resolution: 1)
    {:ok, m} = Manager.subscribe(m, :all, [0, n - 1], nil)
    {reads, m} = Manager.take_reads(m)

    m =
      Enum.reduce(reads, m, fn read, m ->
        rows = for t <- 0..(n - 1), within?(t, read.window), do: row(t)
        delivery = Delivery.new!(rows, schema: Schema.version(schema()), served: [resolution: 1])
        {:ok, m} = Manager.answer(m, read.id, {:ok, delivery})
        m
      end)

    m = Manager.drain(m, &describe/1)
    {pub, m} = Manager.take(m)
    {m, pub}
  end

  defp published_chunks(pub), do: for({_id, _seq, {chunk, _first, _count}} <- pub.put, do: chunk)

  # Every binary a chunk's columns hold, as `{byte_size, referenced_byte_size}`.
  defp buffers(chunk) do
    n = Chunk.size(chunk)

    for {name, _type} <- Chunk.header(chunk),
        b <- binaries(Chunk.storage(chunk, name, 0, n)),
        do: {byte_size(b), :binary.referenced_byte_size(b)}
  end

  defp binaries(b) when is_binary(b), do: [b]
  defp binaries(t) when is_tuple(t), do: t |> Tuple.to_list() |> Enum.flat_map(&binaries/1)
  defp binaries(_other), do: []

  # The binaries of a chunk that reference bytes beyond their own.
  defp beyond(chunk), do: for({size, referenced} <- buffers(chunk), referenced > size, do: size)

  @tag verifies: ["managers-memory-owned", "sources-managers-memory"]
  property "after laying a multi-chunk read, no chunk's column binary references a parent beyond its own bytes" do
    check all(
            n <- integer(11..2_000),
            span <- member_of([10, 64, 600]),
            max_runs: 25
          ) do
      {_m, pub} = laid(n, span)
      chunks = published_chunks(pub)
      assert length(chunks) == div(n - 1, span) + 1

      for chunk <- chunks do
        assert beyond(chunk) == [],
               "chunk #{inspect(Chunk.id(chunk))}: #{inspect(buffers(chunk))}"
      end
    end
  end

  @tag verifies: ["managers-memory-owned", "sources-managers-memory"]
  test "a 3,601-row read laid as seven chunks shares no buffer, and evicting all but one leaves only that chunk's bytes referenced" do
    {m, pub} = laid(3_601, 600)
    chunks = published_chunks(pub)
    assert length(chunks) == 7

    # Each column binary of a chunk is the chunk's alone: its parent is its own bytes,
    # never the read's packed column (28,808 bytes a number column before #417).
    for chunk <- chunks, {size, referenced} <- buffers(chunk), do: assert(referenced == size)

    # Only the open chunk (the last, slot 6 at 3,600) covered; everything else evicted.
    {:ok, m} = Manager.move(m, :all, [3_600, 3_600], nil)
    {:ok, m} = Manager.evict(m, 0)
    m = Manager.drain(m, &describe/1)
    {pub, _m} = Manager.take(m)
    assert length(pub.dropped) == 6
    assert for({slot, _id, _seq} <- pub.index.chunks, do: slot) == [6]

    [kept] = for chunk <- chunks, Chunk.id(chunk) == {:svc, 1, 3_600}, do: chunk
    referenced = Enum.sum(for {_size, r} <- buffers(kept), do: r)
    assert referenced == Enum.sum(for {size, _r} <- buffers(kept), do: size)
    assert referenced < :erlang.external_size(kept)
  end

  defp table(n) do
    columns = [
      {"t", :number, Enum.to_list(0..(n - 1))},
      {"s", :text, Enum.map(0..(n - 1), &"host-#{rem(&1, 7)}")},
      {"c", :category, Enum.map(0..(n - 1), &Enum.at(["red", "green", "blue"], rem(&1, 3)))},
      {"at", :time, Enum.map(0..(n - 1), &DateTime.add(@t0, &1))}
    ]

    Table.new!(columns)
  end

  @tag verifies: ["managers-memory-owned", "sources-managers-memory"]
  test "a trimmed edge made whole and a withdrawal's cut own their buffers" do
    [{chunk, 0, 1_000}] = Table.chunks(table(1_000))
    assert beyond(chunk) == []

    {:ok, cut} = Chunk.cut(chunk, 100, 800, nil)
    assert Chunk.size(cut) == 800
    assert beyond(cut) == []

    {:ok, withdrawn} = Chunk.without_rows(chunk, Enum.to_list(900..999))
    assert Chunk.size(withdrawn) == 900
    assert beyond(withdrawn) == []
  end

  @tag verifies: ["managers-memory-owned", "sources-managers-memory"]
  test "a column that is a whole buffer is kept as it is, nothing copied; a slice is copied and reads the same" do
    [{chunk, 0, n}] = Table.chunks(table(1_000))

    for {name, _type} <- Chunk.header(chunk) do
      column = Chunk.storage(chunk, name, 0, n)
      assert :erts_debug.same(Column.owned(column), column)

      slice = Column.slice(column, 100, 600)
      owned = Column.owned(slice)
      assert owned == slice

      assert for(b <- binaries(owned), :binary.referenced_byte_size(b) > byte_size(b), do: b) ==
               []
    end
  end
end
