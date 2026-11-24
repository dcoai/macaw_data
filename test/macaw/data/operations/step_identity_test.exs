defmodule Macaw.Data.Operations.StepIdentityTest do
  @moduledoc """
  A step's identity computed once for many runs (spec/04 §1.4, macaw_data#422): given in
  the context, it changes no key, no output id and no table, and an identity of another
  node or module is never used; a series reduction digests its reducer's identity a
  constant number of times however many series it reduces.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Operations, Schema, Table}
  alias Macaw.Data.Operations.{Registry, Step}
  alias Macaw.Data.Operations.Transforms.{Lttb, M4}
  alias Macaw.Data.Source.Finish
  alias Macaw.Data.Test.Storage
  alias Macaw.Layers.Document

  # lttb and m4 as a series reduction ran them before macaw_data#422: by the same name, but
  # no step, so the reduction gives each series' run no identity and every run digests its
  # own, the path a run given none keeps.
  defmodule Digested do
    @moduledoc false
    defmacro __using__(real) do
      quote do
        @behaviour Macaw.Data.Transform
        @impl true
        defdelegate name, to: unquote(real)
        @impl true
        defdelegate options, to: unquote(real)
        @impl true
        defdelegate needs, to: unquote(real)
        @impl true
        defdelegate reduces, to: unquote(real)
        @impl true
        defdelegate outputs(node, columns), to: unquote(real)
        @impl true
        def run(node, table, context),
          do: unquote(real).run(node, table, Map.delete(context, :step_identity))
      end
    end
  end

  defmodule DigestedLttb do
    @moduledoc false
    use Digested, Lttb
  end

  defmodule DigestedM4 do
    @moduledoc false
    use Digested, M4
  end

  # lttb as a step whose `keyed/1` tells its caller each time it is asked, so a test
  # counts how many times its identity is digested without tracing anything.
  defmodule Counted do
    @moduledoc false
    def __members__, do: [__MODULE__.Lttb]

    defmodule Lttb do
      @moduledoc false
      @behaviour Macaw.Data.Transform
      alias Macaw.Data.Operations.Transforms.Lttb, as: Real

      @impl true
      def name, do: "lttb_counted"
      @impl true
      defdelegate options, to: Real
      @impl true
      defdelegate needs, to: Real
      @impl true
      defdelegate reduces, to: Real
      @impl true
      defdelegate outputs(node, columns), to: Real
      @impl true
      def run(node, table, context), do: Step.answer(__MODULE__, node, table, context)
      @impl true
      defdelegate class(node), to: Real
      @impl true
      defdelegate reads, to: Real
      @impl true
      defdelegate bind(node, table, context), to: Real
      @impl true
      defdelegate resolve(node, view, bound), to: Real
      @impl true
      defdelegate chunk(node, view, bound), to: Real
      @impl true
      defdelegate combine(node, a, b), to: Real
      @impl true
      defdelegate finish(node, merged, at), to: Real

      @impl true
      def keyed(node) do
        send(self(), :keyed)
        Real.keyed(node)
      end
    end
  end

  @registry Operations.registry!([Counted])

  # The registry with "lttb" and "m4" the reducers as they ran before (`Digested`), so a
  # reduction by either name runs the path each series digesting its own identity.
  @digested %Registry{
    @registry
    | transforms: Map.merge(@registry.transforms, %{"lttb" => DigestedLttb, "m4" => DigestedM4})
  }

  @nodes [
    %{op: "filter", field: "v", test: :gt, value: 0},
    %{op: "take", n: 40},
    %{op: "window", field: "t", from: [30, :second]},
    %{op: "window", field: "t", latest: true},
    %{op: "sum", field: "v", by: "k"},
    %{op: "aggregate", field: "v", fn: "mean", by: "k"},
    %{op: "aggregate", field: "v", fn: "median", by: "k"},
    %{op: "bin", field: "v", thresholds: 5},
    %{op: "m4", fields: ["t", "v"], width: 4},
    %{op: "lttb", fields: ["t", "v"], n: 5},
    %{op: "sort", field: "v"},
    %{op: "fold", fields: ["v", "w"]},
    %{op: "stack", fields: ["v", "w"]},
    %{op: "cumulative", field: "w", by: "k", order: "v"}
  ]

  @schema Schema.new!(%{
            "k" => %{type: :category, identity: true},
            "t" => %{type: :number, window: true}
          })

  defp checked(node) do
    {:ok, [checked]} = Operations.validate(@registry, [node], %{})
    {:ok, module} = Registry.transform(@registry, checked["op"])
    {module, checked}
  end

  defp table do
    gen all(
          vs <- list_of(float(min: -1.0e3, max: 1.0e3), min_length: 1, max_length: 60),
          ks <- list_of(member_of(~w(a b c)), length: length(vs)),
          ws <- list_of(integer(0..50), length: length(vs)),
          size <- one_of([member_of([1, 7, :one]), integer(2..20)])
        ) do
      [{"t", :number, Enum.to_list(0..(length(vs) - 1))}, {"v", :number, vs}]
      |> Kernel.++([{"k", :category, ks}, {"w", :number, ws}])
      |> Table.new!()
      |> Storage.chunked(size)
    end
  end

  # The identity as a step key held it before macaw_data#422: the kernel's digest of the
  # module and the node `keyed/1` names, computed by each run.
  defp keyed_digest(module, node) do
    keyed = if function_exported?(module, :keyed, 1), do: module.keyed(node), else: node
    {:ok, digest} = Document.digest(%{"module" => module, "node" => keyed})
    digest
  end

  # A run's every answer: the parts' keys, the merge's output and the run's table.
  defp answers(module, node, table, context) do
    {:ok, parts} = Step.parts(module, node, table, context)
    partials = Step.chunks(module, node, parts, false)
    merged = Step.merge(module, node, partials, table, Enum.map(parts, & &1.key), context)
    {Enum.map(parts, & &1.key), merged, Step.run(module, node, table, context)}
  end

  @tag verifies: "operations-step-identity-once"
  property "a step's identity given once is the same bits as each run's own, and another's is ignored" do
    check all(node <- member_of(@nodes), table <- table(), max_runs: 200) do
      {module, checked} = checked(node)
      context = %{schema: @schema}
      {:ok, identity} = Step.identity(module, checked)
      own = answers(module, checked, table, context)
      {keys, _merged, _run} = own

      assert Enum.all?(keys, &(elem(&1, 0) == keyed_digest(module, checked))), inspect(node)
      assert answers(module, checked, table, Map.put(context, :step_identity, identity)) === own

      # An identity computed from another node or another module is never used.
      {other_module, other} = checked(Enum.find(@nodes, &(&1 != node)))
      {:ok, of_other} = Step.identity(other_module, other)
      {:ok, of_module} = Step.identity(other_module, checked)

      for wrong <- [of_other, of_module] do
        assert answers(module, checked, table, Map.put(context, :step_identity, wrong)) === own
      end
    end
  end

  @tag verifies: "operations-step-identity-once"
  test "a node holding a term that is not data has no identity, as it has no step key" do
    {module, checked} = checked(%{op: "lttb", fields: ["t", "v"], n: 5})
    bad = Map.put(checked, "fields", [self(), "v"])

    assert Step.identity(module, bad) == {:error, {"fields", :not_data}}
    table = Table.new!([{"t", :number, [0, 1]}, {"v", :number, [1.0, 2.0]}])
    assert Step.parts(module, bad, table, %{}) == {:error, {"fields", :not_data}}
  end

  @series Schema.new!(%{
            "t" => %{type: :time},
            "v" => %{type: :number},
            "host" => %{type: :category, identity: true}
          })

  @at ~U[2026-11-16 12:00:00Z]

  # A delivery of `sizes`' series, a series a host, given as rows or as a table.
  defp series(sizes, form) do
    rows =
      for {size, host} <- Enum.with_index(sizes), i <- 1..size do
        %{"t" => DateTime.add(@at, i, :second), "v" => :math.sin(i + host), "host" => "h#{host}"}
      end

    rows = Enum.sort_by(rows, &{DateTime.to_unix(&1["t"]), &1["host"]})
    types = %{"t" => :time, "v" => :number, "host" => :category}

    case form do
      :rows ->
        Delivery.new!(rows, types: types, schema: Schema.version(@series))

      :table ->
        columns =
          for {name, type} <- [{"t", :time}, {"v", :number}, {"host", :category}],
              do: {name, type, Enum.map(rows, & &1[name])}

        Delivery.new!(Table.new!(columns), schema: Schema.version(@series))
    end
  end

  defp reduced(delivery, budget, method, registry \\ @registry) do
    {:ok, reduced} = Finish.reduce(delivery, @series, budget, method, registry)
    reduced
  end

  @tag verifies: "operations-step-identity-once"
  property "a series reduction answers what it answered with each series digesting its own identity" do
    check all(
            sizes <- list_of(integer(1..12), min_length: 1, max_length: 40),
            form <- member_of([:rows, :table]),
            method <- member_of(["lttb", "m4"]),
            budget <- integer(1..120),
            max_runs: 100
          ) do
      delivery = series(sizes, form)
      # The same delivery, term for term: rows, chunk ids, derivations and served facts.
      assert reduced(delivery, budget, method) ===
               reduced(delivery, budget, method, @digested)
    end
  end

  # The times the counted lttb's identity is digested in one call, read from the messages
  # its `keyed/1` sent this process, ended by a message of the test's own.
  defp digested(fun) do
    fun.()
    send(self(), :counted)
    count_keyed(0)
  end

  defp count_keyed(n) do
    receive do
      :keyed -> count_keyed(n + 1)
      :counted -> n
    end
  end

  @tag verifies: "operations-step-identity-once"
  test "a series reduction digests its reducer's identity the same number of times for 5 series or 2,000" do
    for form <- [:rows, :table] do
      counts =
        for n <- [5, 2_000] do
          delivery = series(List.duplicate(1, n), form)
          digested(fn -> reduced(delivery, 4, "lttb_counted") end)
        end

      assert counts == [1, 1], "#{form}: #{inspect(counts)}"
    end
  end
end
