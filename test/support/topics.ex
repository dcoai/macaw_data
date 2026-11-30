defmodule Macaw.Data.Test.Topics do
  @moduledoc false
  # A change transport for the managers' tests (spec/01 §6.4.6): its argument a `Registry`
  # of duplicate keys, a topic's subscribers registered under it, as a host's transport
  # (macaw_live's local one) holds them.

  @doc false
  def subscribe(registry, topic) do
    {:ok, _owner} = Registry.register(registry, topic, nil)
    :ok
  end

  @doc false
  # `message` sent to every process subscribed to `topic`.
  def broadcast(registry, topic, message) do
    Registry.dispatch(registry, topic, fn subscribers ->
      for {pid, _value} <- subscribers, do: send(pid, message)
    end)
  end
end
