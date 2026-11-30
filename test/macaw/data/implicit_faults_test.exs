defmodule Macaw.Data.ImplicitFaultsTest do
  @moduledoc """
  Errors are values where an implicit raise once answered (spec/00 §5, macaw_data#121):
  an option a function does not take and a missing required one are faults, never a
  `KeyError`, `ArgumentError` or `FunctionClauseError`. A quantity, unit, system or metric
  kind outside the vocabulary is macaw_units' and macaw_format's fault, tested there (#469).
  """
  use ExUnit.Case, async: true

  alias Macaw.Data.{Delivery, Derived}
  alias Macaw.Data.Derived.Engine
  alias Macaw.Data.Source.{Finish, Push}

  defp stored(id) do
    Derived.new!(
      id: id,
      from: [hosts: nil],
      schema: %{n: %{type: :number}},
      elixir: "fn %{hosts: rows} -> [%{n: Enum.count(rows)}] end"
    )
  end

  @tag verifies: "data-errors-implicit"
  test "an option a function does not take is {[key], :unknown_key}; a missing required one {[key], :required}" do
    delivery = Delivery.new!([%{v: 1}])
    assert Delivery.table(delivery, sort: true) == {:error, [{[:sort], :unknown_key}]}

    assert Derived.validate(stored(:a), input: %{}) == {:error, [{[:input], :unknown_key}]}

    assert Engine.new(%{[:a] => stored(:a)}, sources: [:hosts], retries: 3) ==
             {:error, [{[], [:retries], :unknown_key}]}

    {:ok, engine} = Engine.new(%{[:a] => stored(:a)}, sources: [:hosts])
    assert {:ok, _output} = Engine.source(engine, [:a])
    assert Engine.source(engine, [:nope]) == {:error, [{[:path], :unknown_path}]}
    assert Engine.source(engine, [:a], shared: true) == {:error, [{[:shared], :unknown_key}]}

    ref = make_ref()
    assert {:ok, %Push{}} = Push.new(:feed, ref)
    assert Push.new(:feed, ref, size: 3) == {:error, [{[:size], :unknown_key}]}

    assert Finish.ceiling(5, page: 2) == {:error, [{[:host], :required}]}
    assert Finish.ceiling(5, host: 10, floor: 1) == {:error, [{[:floor], :unknown_key}]}
    assert Finish.ceiling(5, :host) == {:error, [{[], {:type, :keyword}}]}

    assert_raise Macaw.Data.Error, fn -> Push.new!(:feed, ref, size: 3) end
    assert_raise Macaw.Data.Error, fn -> Finish.ceiling!(5, page: 2) end
    assert_raise Macaw.Data.Error, fn -> Engine.source!(engine, [:nope]) end
  end
end
