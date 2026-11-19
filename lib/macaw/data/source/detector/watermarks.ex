defmodule Macaw.Data.Source.Detector.Watermarks do
  @moduledoc """
  What an adapter answers to be detected by watermarks (spec/01 §4.5): for each window
  `[from, to)` of its window field, either end `nil` for open, a row count and a change
  marker (`max(updated_at)`, a version column, a checksum it can compute), or `:unknown`
  when it can't tell. `Macaw.Data.Source.Detector.Watermark` asks it.
  """

  @typedoc "A window's watermark."
  @type watermark :: %{count: non_neg_integer(), marker: term()}

  @doc "Each window's watermark, or `:unknown`."
  @callback watermarks(source :: term(), windows :: [[term()]], context :: term()) ::
              {:ok, [{[term()], watermark()}] | :unknown} | {:error, term()}
end
