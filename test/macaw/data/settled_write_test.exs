defmodule Macaw.Data.SettledWriteTest do
  @moduledoc """
  A settled chunk's delta is read without decoding its base (macaw_data#376, spec/01
  §1.1.4): for generated chunks under window columns of every kind (int64, float64, UTC,
  naive, zoned and date times) and other columns of every form, and deltas of deleted
  rows, range predicates with and without identities and side rows, the chunk
  `Chunk.with_delta/2` builds reads, refs and digest as the row path does: every base row
  decoded, matched, merged with the side rows by `Delta.read/2` and packed.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.Schema
  alias Macaw.Data.Table.{Chunk, Delta}

  @t0 ~U[2026-01-01 00:00:00.000000Z]
  @paris {"Europe/Paris", "CET", 3600, 0}

  defp window_value(:int, i), do: i
  defp window_value(:float, i), do: i / 2
  defp window_value(:utc, i), do: DateTime.add(@t0, i)
  defp window_value(:naive, i), do: DateTime.to_naive(DateTime.add(@t0, i))
  defp window_value(:date, i), do: Date.add(~D[2026-01-01], i)

  defp window_value(:zoned, i) do
    {tz, abbr, offset, std} = @paris
    wall = DateTime.add(DateTime.add(@t0, i), offset + std, :second)
    %{wall | time_zone: tz, zone_abbr: abbr, utc_offset: offset, std_offset: std}
  end

  defp window_type(kind) when kind in [:int, :float], do: :number
  defp window_type(_kind), do: :time

  @others %{
    "n" => {:number, &__MODULE__.number/1},
    "s" => {:text, &__MODULE__.text/1},
    "c" => {:category, &__MODULE__.category/1},
    "k" => {:color, &__MODULE__.color/1}
  }

  def number(i), do: if(rem(i, 7) == 0, do: nil, else: rem(i * 3, 11))
  def text(i), do: if(rem(i, 5) == 0, do: nil, else: "s#{rem(i, 4)}é")
  def category(i), do: Enum.at(["a", "b", nil], rem(i, 3))
  def color(i), do: {:series, rem(i, 3) + 1}

  defp row(kind, others, id, t),
    do:
      Map.new(
        [{"id", id}, {"t", window_value(kind, t)}] ++
          for(name <- others, do: {name, elem(@others[name], 1).(id)})
      )

  defp case_gen do
    gen all(
          kind <- member_of([:int, :float, :utc, :naive, :zoned, :date]),
          others <- map(list_of(member_of(Map.keys(@others)), max_length: 3), &Enum.uniq/1),
          ts <- list_of(integer(0..30), min_length: 1, max_length: 40),
          deleted <- list_of(integer(0..39), max_length: 6),
          ranges <- list_of({integer(0..30), integer(0..12), boolean()}, max_length: 3),
          sides <- list_of(integer(0..32), max_length: 6)
        ) do
      {kind, others, Enum.sort(ts), deleted, ranges, sides}
    end
  end

  @tag verifies: "settled-write"
  property "a delta read by gathering and splicing is the row path's, read view, refs and digest" do
    check all({kind, others, ts, deleted, ranges, sides} <- case_gen()) do
      header =
        Enum.sort(
          [{"id", :number}, {"t", window_type(kind)}] ++
            for(name <- others, do: {name, elem(@others[name], 0)})
        )

      base_rows = for {t, i} <- Enum.with_index(ts), do: row(kind, others, i, t)
      {:ok, base} = Chunk.of_rows(header, base_rows, {"s", 1, 0})

      schema =
        Schema.new!(%{
          "id" => %{type: :number, identity: true},
          "t" => %{type: window_type(kind), window: true}
        })

      predicates =
        for {from, w, ids?} <- ranges do
          %{
            from: window_value(kind, from),
            to: window_value(kind, from + w),
            identities: if(ids?, do: MapSet.new(Enum.take_every(0..39, 3))),
            schema: schema
          }
        end

      side = for {t, j} <- Enum.with_index(sides), do: row(kind, others, 100 + j, t)
      n = length(ts)

      delta = %Delta{
        deleted: MapSet.new(for i <- deleted, i < n, do: i),
        predicates: predicates,
        side: side,
        window: "t"
      }

      {rows, refs} = delta |> Delta.read(base_rows) |> Enum.unzip()
      written = Chunk.with_delta(base, delta)

      case rows do
        [] ->
          assert Chunk.size(written) == 0

        _ ->
          {:ok, expected} = Chunk.of_rows(header, rows, {"s", 1, 0})
          assert Chunk.size(written) == length(rows)
          assert Chunk.digest(written) == Chunk.digest(expected)
          assert Chunk.compact(written).columns == expected.columns
          assert for(i <- 0..(length(rows) - 1), do: Chunk.ref(written, i)) == refs

          assert Chunk.read(written) ==
                   Enum.zip(Chunk.read(expected) |> Enum.map(&elem(&1, 0)), refs)
      end
    end
  end
end
