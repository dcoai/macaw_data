defmodule Macaw.Data.Test.AsRead do
  @moduledoc """
  Chunks `Macaw.Data.Table.apply/2` answers set beside the ones `Macaw.Data.Test.ApplyReference`
  builds (macaw_data#356). A late row placed in a chunk laid by row count is a side row of
  its delta, its base untouched, where the reference wrote the chunk again whole. Such a
  chunk is compared as read: its side rows merged into its base (`Chunk.compact/1`),
  which is that chunk byte for byte where they are equal, id and digest alike. It must
  also read so from its base and delta (`Chunk.with_delta/2`, as a cold chunk is warmed),
  which is checked here. Every other chunk is compared as it is.
  """

  import ExUnit.Assertions

  alias Macaw.Data.Table.Chunk

  @doc "The `applied` chunks, each as read where `reference`'s is written whole."
  @spec chunks([Chunk.t()], [Chunk.t()]) :: [Chunk.t()]
  def chunks(applied, reference) do
    assert length(applied) == length(reference)

    Enum.zip_with(applied, reference, fn chunk, ref ->
      if Chunk.delta?(chunk) and not Chunk.delta?(ref), do: merged(chunk), else: chunk
    end)
  end

  @doc "A chunk with late rows as side rows, merged into its base, and checked to read so."
  @spec merged(Chunk.t()) :: Chunk.t()
  def merged(chunk) do
    merged = Chunk.compact(chunk)
    base = %{chunk | delta: nil, read: nil, size: chunk.base_rows, digest: chunk.base_digest}
    assert Chunk.compact(Chunk.with_delta(base, chunk.delta)) == merged
    merged
  end
end
