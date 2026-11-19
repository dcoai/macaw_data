defmodule Macaw.Data.BurstOnceTest do
  @moduledoc """
  A burst is packed once and cut per slot (macaw_data#380, spec/01 §1.1.4): for bursts of
  more than one canonical run spanning 1, 2 and many slots, in order and out, into holdings
  in event time and by row count, with columns of several forms, every chunk
  `Table.apply/2` builds is byte for byte the one the frozen reference builds, id and
  digest alike.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Schema, Table}
  alias Macaw.Data.Table.Chunk
  alias Macaw.Data.Test.{ApplyReference, AsRead}

  @t0 ~U[2026-01-01 00:00:00Z]

  defp schema(window?),
    do:
      Schema.new!(%{
        "t" => %{type: :time, window: window?},
        "id" => %{type: :number, identity: true},
        "v" => %{type: :number},
        "s" => %{type: :text},
        "c" => %{type: :category}
      })

  @header [{"c", :category}, {"id", :number}, {"s", :text}, {"t", :time}, {"v", :number}]

  defp row(i, form) do
    v =
      case form do
        :int -> rem(i, 17)
        :float -> i / 4
        :mixed -> if(rem(i, 9) == 0, do: nil, else: rem(i, 5))
      end

    %{
      "t" => DateTime.add(@t0, i),
      "id" => i,
      "v" => v,
      "s" => "s#{rem(i, 13)}",
      "c" => Enum.at(["a", "b", "c"], rem(i, 3))
    }
  end

  defp table(rows, origin) do
    columns = for {name, type} <- @header, do: {name, type, Enum.map(rows, & &1[name])}
    Table.new!(columns, origin: origin)
  end

  # The rows in an order drawn from `seed` alone.
  defp shuffled(rows, seed) do
    :rand.seed(:exsss, {seed, 1, 2})
    Enum.shuffle(rows)
  end

  defp whole(table),
    do: for({chunk, 0, n} <- Table.chunks(table), n == Chunk.size(chunk), do: chunk)

  defp same!(held, change) do
    state = %{header: @header, origin: Table.origin(held), chunks: whole(held), next: held.next}
    {chunks, _next, faults, unheld} = ApplyReference.run(state, change)
    chunks = Enum.reject(chunks, &(Chunk.size(&1) == 0))
    {applied, faults_now, unheld_now} = Table.apply(held, change)
    assert AsRead.chunks(whole(applied), chunks) == chunks
    assert {faults_now, unheld_now} == {faults, unheld}
  end

  @tag verifies: "burst-once"
  @tag timeout: 300_000
  property "a burst of several runs builds every chunk as the reference does" do
    check all(
            held <- integer(0..3_000),
            burst <- integer(8_193..12_000),
            span <- member_of([3_000, 5_000, 20_000, nil]),
            form <- member_of([:int, :float, :mixed]),
            shuffled <- member_of([false, false, true]),
            seed <- integer(0..1_000),
            max_runs: 12
          ) do
      held_rows = for i <- 0..(held - 1)//1, do: row(i, form)

      origin =
        if span,
          do: %{source: "s", resolution: 1, window: "t", span: Duration.new!(second: span)},
          else: %{source: "s", resolution: 1}

      table = table(held_rows, origin)
      rows = for i <- held..(held + burst - 1), do: row(i, form)

      rows =
        if shuffled, do: shuffled(rows, seed), else: rows

      same!(table, %{
        insert: rows,
        retract: [],
        replace: [],
        schema: schema(span != nil),
        settled: nil,
        thinned: false
      })
    end
  end
end
