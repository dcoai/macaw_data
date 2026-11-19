defmodule Macaw.Data.Source.Detector.Watermark do
  @moduledoc """
  The generic watermark detector (spec/01 §4.5): it watches an adapter implementing
  `Macaw.Data.Source.Detector.Watermarks`, one window a watched slot, aligned to the
  holding's slots, and one an open-ended range, keeping the last watermarks it saw.

  A slot whose count or marker moved is a range notice, runs of them merged; a slot seen
  for the first time is one too, since what was read before its first watermark may
  already have moved; a slot no longer watched is forgotten. `:unknown`, or a window the
  answer lacks, is `Change.all/1`. A deletion is seen by its slot's count.

  Options: `name:` the source's name the notices carry and `axis:` the slot axis (a
  `Macaw.Data.Source.Subscriptions`), both required; `sees:` what it observes, `:all` by
  default.
  """
  @behaviour Macaw.Data.Source.Detector

  alias Macaw.Data.Source.{Change, Ranges, Subscriptions}

  @impl true
  def init(source, context, opts) do
    with {:ok, opts} <- Macaw.Data.Options.known(opts, name: nil, axis: nil, sees: :all) do
      faults =
        if(opts[:name] == nil, do: [{[:name], :required}], else: []) ++
          case opts[:axis] do
            nil -> [{[:axis], :required}]
            %Subscriptions{} -> []
            _other -> [{[:axis], {:type, :subscriptions}}]
          end

      if faults == [] do
        {:ok,
         %{
           source: source,
           context: context,
           name: opts[:name],
           axis: opts[:axis],
           sees: opts[:sees],
           last: %{}
         }}
      else
        {:error, faults}
      end
    end
  end

  @impl true
  def sees(%{sees: sees}), do: sees

  @impl true
  def detect(%{source: %module{} = source} = state, ranges) do
    units = units(state.axis, Ranges.normalize(ranges))
    windows = Enum.map(units, &window(state.axis, &1))

    case module.watermarks(source, windows, state.context) do
      {:ok, :unknown} ->
        {:ok, [Change.all(state.name)], %{state | last: %{}}}

      {:ok, answered} when is_list(answered) ->
        by_window = Map.new(answered)

        seen =
          for {unit, w} <- Enum.zip(units, windows), into: %{}, do: {unit, Map.get(by_window, w)}

        if Enum.any?(seen, fn {_unit, mark} -> mark == nil end) do
          {:ok, [Change.all(state.name)], %{state | last: %{}}}
        else
          moved = for {unit, mark} <- seen, Map.get(state.last, unit) != mark, do: unit
          {:ok, notices(state, moved), %{state | last: seen}}
        end

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  # One unit a bounded range's slot, one an open-ended range.
  defp units(axis, ranges) do
    if Subscriptions.whole?(axis) do
      if ranges == [], do: [], else: [{:range, {nil, nil}}]
    else
      Enum.flat_map(ranges, fn
        {lo, hi} when is_integer(lo) and is_integer(hi) ->
          for k <- lo..(hi - 1)//1, do: {:slot, k}

        range ->
          [{:range, range}]
      end)
    end
  end

  defp window(axis, {:slot, k}),
    do: [Subscriptions.start(axis, k), Subscriptions.start(axis, k + 1)]

  defp window(axis, {:range, {lo, hi}}),
    do: [Subscriptions.start(axis, lo), Subscriptions.start(axis, hi)]

  # The moved units as range notices, neighboring slots merged.
  defp notices(state, moved) do
    moved
    |> Enum.map(fn
      {:slot, k} -> {k, k + 1}
      {:range, range} -> range
    end)
    |> Ranges.normalize()
    |> Enum.map(fn {lo, hi} ->
      Change.range(
        state.name,
        Subscriptions.start(state.axis, lo),
        Subscriptions.start(state.axis, hi)
      )
    end)
  end
end
