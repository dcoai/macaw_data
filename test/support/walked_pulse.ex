defmodule Macaw.Data.Test.WalkedPulse do
  @moduledoc """
  `Macaw.Data.Derived.Engine.run/2`'s pulse as it was before macaw_data#346, kept as the
  reference the marked pulse is held to: a walk of every derived source in rank order,
  then path, each checked for a mark and computed when it has one. A changed answer marks
  its readers, which the walk reaches later, as it always did.

  The walk is the old algorithm's; a source's compute is the engine's own, reached through
  a pulse with that one source marked and its readers held back, so the reference can
  differ from the engine only in which sources it runs and in what order. Its answer is
  the engine after the pulse and the paths it computed, in order.
  """

  alias Macaw.Data.Derived.Engine

  @doc false
  @spec run(Engine.t(), integer()) :: {Engine.t(), [Engine.path()]}
  def run(%Engine{due: due} = engine, now) when is_integer(due) and now >= due do
    marked = MapSet.new(:gb_sets.to_list(engine.marked), fn {_rank, path} -> path end)
    order = Enum.sort_by(Map.keys(engine.ranks), &{Map.fetch!(engine.ranks, &1), &1})

    {engine, _marked, computed} =
      Enum.reduce(order, {engine, marked, []}, fn path, {engine, marked, computed} ->
        if MapSet.member?(marked, path) do
          after_ = compute(engine, path, now)
          changed? = Map.get(after_.outputs, path) !== Map.get(engine.outputs, path)
          readers = if changed?, do: Map.get(engine.readers, {:derived, path}, []), else: []
          {after_, Enum.into(readers, marked), [path | computed]}
        else
          {engine, marked, computed}
        end
      end)

    {%{engine | marked: :gb_sets.empty(), due: nil}, Enum.reverse(computed)}
  end

  def run(%Engine{} = engine, _now), do: {engine, []}

  # One source computed by the engine: a pulse with it alone marked and no reader of it
  # to mark, the engine's readers restored after.
  defp compute(engine, path, now) do
    one = %{
      engine
      | marked: :gb_sets.singleton({Map.fetch!(engine.ranks, path), path}),
        readers: Map.delete(engine.readers, {:derived, path}),
        due: now
    }

    %{Engine.run(one, now) | readers: engine.readers}
  end
end
