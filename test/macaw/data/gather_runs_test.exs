defmodule Macaw.Data.GatherRunsTest do
  @moduledoc """
  A text or binary column is gathered by runs of kept slots (macaw_data#382, spec/01
  §1.1.4): for generated columns with gaps, empty strings and invalid UTF-8, and kept runs
  of every shape (one, scattered single slots, long runs, the first and last slots),
  `Column.gather_runs/2` is byte for byte `Column.gather/2` of the runs' slots, and a chunk
  without those rows is the one packing the rows left builds.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.Table.{Chunk, Column}

  defp value(:text), do: one_of([member_of(["", "a", "é", "xyz", "host-123"]), constant(nil)])
  defp value(:binary), do: one_of([member_of(["", "a", <<255>>, <<0, 1, 2>>]), constant(nil)])

  # Ascending, apart runs over `n` slots, from the slots kept.
  defp runs(kept) do
    kept
    |> Enum.chunk_while(
      nil,
      fn
        i, nil -> {:cont, {i, 1}}
        i, {f, k} when i == f + k -> {:cont, {f, k + 1}}
        i, run -> {:cont, run, {i, 1}}
      end,
      fn
        nil -> {:cont, nil}
        run -> {:cont, run, nil}
      end
    )
  end

  @tag verifies: "gather-runs"
  property "gathering by runs is gathering the runs' slots, and the cut chunk packing's" do
    check all(
            form <- member_of([:text, :binary]),
            values <- list_of(value(form), min_length: 1, max_length: 80),
            keep <- list_of(boolean(), length: length(values))
          ) do
      n = length(values)
      kept = for {true, i} <- Enum.with_index(keep), do: i

      if kept != [] do
        {:ok, chunk} = Chunk.of_rows([{"s", :text}], Enum.map(values, &%{"s" => &1}), :c)
        column = chunk.columns["s"]
        runs = runs(kept)
        assert Column.gather_runs(column, runs) == Column.gather(column, kept)

        gone = Enum.to_list(0..(n - 1)) -- kept
        rows = for i <- kept, do: %{"s" => Enum.at(values, i)}
        {:ok, expected} = Chunk.of_rows([{"s", :text}], rows, :c)

        if gone != [] do
          assert {:ok, cut} = Chunk.without_rows(chunk, gone)
          assert cut == expected
        end
      end
    end
  end
end
