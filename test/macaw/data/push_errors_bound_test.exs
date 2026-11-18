defmodule Macaw.Data.PushErrorsBoundTest do
  @moduledoc """
  A push source's recorded errors cost each drain only the new ones, and at most the
  newest 1,000 are held (macaw_data#364, spec/01 §4): `take_errors/1` answers them in
  the order recorded, as before, below the bound; past it the oldest are dropped and the
  answer begins with how many, `{:dropped, n}`; and a drain recording one error costs the
  same whether 10 or 10,000 have been recorded and not taken.
  """
  # Counted work: no other test loads or purges code meanwhile (`Macaw.Data.Test.Work`).
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Schema}
  alias Macaw.Data.Source.Push
  alias Macaw.Data.Test.Work

  @schema Schema.new!(%{"id" => %{type: :number, identity: true}, "v" => %{type: :number}})
  @types %{"id" => :number, "v" => :number}

  defp describe(_name), do: {:error, :pushed}

  defp retracting(ids),
    do:
      Delivery.new!([],
        types: @types,
        schema: Schema.version(@schema),
        retracted: Enum.map(ids, &%{"id" => &1, "v" => 0})
      )

  defp start do
    ref = make_ref()
    rows = for id <- 0..9, do: %{"id" => id, "v" => id}

    snapshot =
      Delivery.new!(rows, types: @types, schema: Schema.version(@schema), served: [position: 0])

    {:ok, push} = Push.receive(Push.new!(:board, ref), Push.schema_message(ref, @schema))
    {ref, push |> Push.snapshot(snapshot) |> Push.drain(&describe/1)}
  end

  # The push after one increment retracting `ids`, none of them held, received and
  # drained: each a fault.
  defp drained({ref, push}, ids) do
    message = Push.increment_message(ref, Push.position(push) + 1, retracting(ids))
    {:ok, push} = Push.receive(push, message)
    {ref, Push.drain(push, &describe/1)}
  end

  defp unheld(ids), do: Enum.map(ids, &{:retract, :not_held, %{"id" => &1, "v" => 0}})

  # What taking `faults`, recorded in order, answers: every one up to the bound, else the
  # newest 1,000 after how many were dropped.
  defp answered(faults) when length(faults) <= 1_000, do: faults

  defp answered(faults),
    do: [{:dropped, length(faults) - 1_000} | Enum.take(faults, -1_000)]

  @tag verifies: "push-errors-bound"
  property "take_errors answers the errors in the order recorded, the newest 1,000 past the bound" do
    check all(
            drains <- list_of(integer(0..400), min_length: 1, max_length: 12),
            takes <- list_of(boolean(), length: length(drains))
          ) do
      # Each drain records `n` faults; a take after it answers what was recorded since the
      # last take, and a last take answers the rest.
      {_next, recorded, {_ref, push}} =
        Enum.reduce(Enum.zip(drains, takes), {100, [], start()}, fn {n, take?},
                                                                    {next, recorded, push} ->
          ids = Enum.to_list(next..(next + n - 1)//1)
          {ref, pushed} = drained(push, ids)
          recorded = recorded ++ unheld(ids)

          if take? do
            {errors, taken} = Push.take_errors(pushed)
            assert errors == answered(recorded)
            {next + n, [], {ref, taken}}
          else
            {next + n, recorded, {ref, pushed}}
          end
        end)

      {errors, taken} = Push.take_errors(push)
      assert errors == answered(recorded)
      assert {[], _push} = Push.take_errors(taken)
    end
  end

  @tag verifies: "push-errors-bound"
  test "past the bound the oldest are dropped and counted, and taking them starts again" do
    {ref, push} = drained(start(), Enum.to_list(100..2_599))
    {ref, push} = drained({ref, push}, [5_000])
    {errors, push} = Push.take_errors(push)

    assert [{:dropped, 1_501} | kept] = errors
    assert length(kept) == 1_000
    assert kept == unheld(Enum.to_list(1_601..2_599) ++ [5_000])

    {_ref, push} = drained({ref, push}, [6_000])
    assert {errors, _push} = Push.take_errors(push)
    assert errors == unheld([6_000])
  end

  # Reductions and words of a drain recording one error, with `held` errors recorded
  # before it and not taken. Measured 2026-11-18 on the Elixir path: 1,014 reductions and
  # 1,201 words with 10 held and the same with 10,000 (1,017 and 1,211, and 1,183 and
  # 21,207 with 10,000, before macaw_data#364: each drain copied the errors held, two
  # words an error).
  @one 2_000
  @growth_work 50
  @growth_words 500

  defp one_more(held) do
    {ref, push} = drained(start(), Enum.to_list(100..(99 + held)))
    message = Push.increment_message(ref, Push.position(push) + 1, retracting([1]))
    {:ok, push} = Push.receive(push, message)
    drain = fn -> Push.drain(push, &describe/1) end
    {work, _drained} = Work.reductions(drain)
    {words, _drained} = Work.words(drain)
    {work, words}
  end

  @tag verifies: "push-errors-cost"
  @tag timeout: 120_000
  test "a drain recording one error costs the same with 10 or 10,000 errors untaken" do
    {few, few_words} = one_more(10)
    {many, many_words} = one_more(10_000)
    assert many < @one, "one error after 10,000 untaken: #{many}"
    assert many - few < @growth_work, "reductions: #{few} to #{many}"
    assert many_words - few_words < @growth_words, "words: #{few_words} to #{many_words}"
  end
end
