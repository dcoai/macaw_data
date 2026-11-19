defmodule Macaw.Data.PushHandoffEndsTest do
  @moduledoc """
  A snapshot hands off without scanning the window column, and can arrive packed
  (macaw_data#383, spec/01 §4.1): the first drain after a snapshot with no served window
  takes the window's ends from the holding's first and last runs, which answer what
  `Table.extent/2` over every value does, the first of equal values; and a snapshot whose
  rows are a packed table is held as the same rows given as maps are, chunk for chunk.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Schema.Cache
  alias Macaw.Data.Source.Push

  @t0 ~U[2026-01-01 00:00:00Z]

  defp schema(type),
    do:
      Schema.new!(%{"id" => %{type: :number, identity: true}, "t" => %{type: type, window: true}})

  defp drain(push), do: Push.drain(push, fn _ -> flunk("describe asked") end)

  defp value(:number, k), do: k
  defp value(:time, k), do: DateTime.add(@t0, k)

  defp pushed(type, given, span) do
    ref = make_ref()
    s = schema(type)
    push = Push.new!(:e, ref, cache: Cache.new([{:e, s}]), chunk_span: span)
    snap = Delivery.new!(given, schema: Schema.version(s), served: [position: 0, resolution: 1])
    push = push |> Push.snapshot(snap) |> drain()
    {push, ref, s}
  end

  @tag verifies: "push-handoff-ends"
  property "the first drain's window ends are the holding's extent, read from its ends" do
    check all(
            type <- member_of([:number, :time]),
            ks <- list_of(one_of([integer(0..40), constant(nil)]), min_length: 1, max_length: 60),
            span <- member_of([1, 4, 10])
          ) do
      rows = for {k, i} <- Enum.with_index(ks), do: %{"id" => i, "t" => k && value(type, k)}
      span = if type == :time, do: Duration.new!(second: span), else: span
      {push, ref, s} = pushed(type, rows, span)
      d = Delivery.new!([], schema: Schema.version(s), served: [resolution: 1])
      {:ok, push} = Push.receive(push, Push.increment_message(ref, 1, d))
      push = drain(push)
      held = Push.held(push)

      case Table.extent(held.rows, "t") do
        nil -> assert held.served.window in [nil, [nil, nil]]
        {least, greatest} -> assert held.served.window == [least, greatest]
      end
    end
  end

  @tag verifies: "push-handoff-ends"
  property "a snapshot given packed is held as the same rows given as maps" do
    check all(
            type <- member_of([:number, :time]),
            ks <- list_of(one_of([integer(0..40), constant(nil)]), max_length: 60),
            sorted? <- boolean()
          ) do
      rows = for {k, i} <- Enum.with_index(ks), do: %{"id" => i, "t" => k && value(type, k)}

      rows =
        if sorted?,
          do:
            Enum.sort_by(rows, &{&1["t"] == nil, &1["t"] && Macaw.Data.Window.position(&1["t"])}),
          else: rows

      packed =
        Table.new!([
          {"id", :number, Enum.map(rows, & &1["id"])},
          {"t", type, Enum.map(rows, & &1["t"])}
        ])

      span = if type == :time, do: Duration.new!(second: 4), else: 4
      {as_rows, _, _} = pushed(type, rows, span)
      {as_table, _, _} = pushed(type, packed, span)
      assert Table.chunks(Push.held(as_table).rows) == Table.chunks(Push.held(as_rows).rows)
      assert Push.held(as_table).served == Push.held(as_rows).served
      assert Push.take_errors(as_table) |> elem(0) == Push.take_errors(as_rows) |> elem(0)
    end
  end
end
