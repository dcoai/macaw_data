defmodule Macaw.Data.PushCoalesceTest do
  @moduledoc """
  A drain applies a run of buffered insert-only increments as one change
  (macaw_data#375, spec/01 §4.1): for generated changelogs of insertions in order and
  late, retractions, range replacements, settled claims, rows a column refuses, gaps and
  repeats, delivered all before one drain, the holding (every chunk as read, its id and
  digest), the served window, position, counts and errors equal draining after each
  message.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Schema.Cache
  alias Macaw.Data.Source.Push
  alias Macaw.Data.Table.Chunk

  @schema Schema.new!(%{
            "id" => %{type: :category, identity: true},
            "t" => %{type: :number, window: true},
            "v" => %{type: :number}
          })

  defp row(id, t, v), do: %{"id" => id, "t" => t, "v" => v}
  defp drain(push), do: Push.drain(push, fn _ -> flunk("describe asked") end)

  defp delivery(rows, opts),
    do:
      Delivery.new!(
        rows,
        [
          schema: Schema.version(@schema),
          served: [resolution: 1] ++ Keyword.get(opts, :served, [])
        ] ++ Keyword.delete(opts, :served)
      )

  defp step_gen do
    one_of([
      map(
        list_of({integer(20..60), integer(0..9)}, min_length: 1, max_length: 4),
        &{:insert, &1}
      ),
      map(list_of({integer(0..60), integer(0..9)}, min_length: 1, max_length: 3), &{:late, &1}),
      map(integer(0..30), &{:retract, &1}),
      map({integer(0..50), integer(1..10)}, &{:replace, &1}),
      map(integer(5..40), &{:claim, &1}),
      constant(:bad)
    ])
  end

  defp message(ref, seq, step) do
    d =
      case step do
        {:insert, rows} ->
          delivery(for({t, v} <- rows, do: row("i#{seq}", t, v)), [])

        {:late, rows} ->
          delivery(for({t, v} <- rows, do: row("l#{seq}", t, v)), [])

        {:retract, k} ->
          delivery([], retracted: [%{"id" => "s#{k}", "t" => k}])

        {:replace, {from, w}} ->
          delivery([], replace: [%{from: from, to: from + w, rows: [row("r#{seq}", from, 1)]}])

        {:claim, c} ->
          delivery([row("c#{seq}", 60, 0)], served: [complete_until: c])

        :bad ->
          delivery([row("b#{seq}", 61, "not a number")], [])
      end

    Push.increment_message(ref, seq, d)
  end

  defp started do
    ref = make_ref()
    push = Push.new!(:taps, ref, cache: Cache.new([{:taps, @schema}]), chunk_span: 8)

    snap =
      Delivery.new!(for(k <- 0..30, do: row("s#{k}", k, rem(k, 7))),
        schema: Schema.version(@schema),
        served: [position: 0, resolution: 1]
      )

    push = push |> Push.snapshot(snap) |> drain()
    # One increment, so the served window is set as it is in steady state.
    {:ok, push} =
      Push.receive(push, Push.increment_message(ref, 1, delivery([row("w", 31, 0)], [])))

    {drain(push), ref}
  end

  defp state(push) do
    held = Push.held(push)

    chunks =
      for {chunk, first, count} <- Table.chunks(held.rows) do
        c = Chunk.compact(chunk)
        {Chunk.id(c), Chunk.digest(c), first, count, Chunk.read(c) |> Enum.map(&elem(&1, 0))}
      end

    {chunks, held.served, Push.position(push), push.ignored, Push.refetch(push)}
  end

  @tag verifies: "push-run"
  property "a run of buffered increments drained together leaves what draining each leaves" do
    check all(
            steps <- list_of(step_gen(), min_length: 1, max_length: 25),
            order <- member_of([:in_order, :gap, :repeat])
          ) do
      {push, ref} = started()
      messages = for {step, k} <- Enum.with_index(steps, 2), do: message(ref, k, step)

      messages =
        case {order, messages} do
          {:gap, [a, b | rest]} -> [b, a | rest]
          {:repeat, [a | rest]} -> [a, a | rest]
          {_order, messages} -> messages
        end

      {one_by_one, counts} =
        Enum.reduce(messages, {push, 0}, fn m, {push, n} ->
          {:ok, push} = Push.receive(push, m)
          push = drain(push)
          {push, n + Push.drained(push)}
        end)

      together =
        messages
        |> Enum.reduce(push, fn m, push ->
          {:ok, push} = Push.receive(push, m)
          push
        end)
        |> drain()

      assert state(together) == state(one_by_one)
      assert Push.drained(together) == counts
      # A gap is recorded at the end of a drain it is still open after, which draining
      # together never leaves: it is no change the run makes.
      errors = fn push ->
        push |> Push.take_errors() |> elem(0) |> Enum.reject(&match?({:gap, _, _}, &1))
      end

      assert errors.(together) == errors.(one_by_one)
    end
  end
end
