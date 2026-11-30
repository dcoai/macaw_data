defmodule Macaw.Data.FormsPublicApiTest do
  # The definition readers move to macaw (macaw_data#449): this guard holds them to
  # macaw_data's documented public API before they move, so the move changes no call.
  use ExUnit.Case, async: true

  @readers [
    "lib/macaw/data/schema/form.ex",
    "lib/macaw/data/derived/form.ex",
    "lib/macaw/data/source/static/form.ex"
  ]

  # Attributes whose bodies name types, never functions.
  @typespecs [:spec, :type, :typep, :opaque, :callback, :macrocallback]

  # Every remote call {module, function, arity} a file's code makes, its aliases expanded;
  # a call piped into counts its piped argument, and a capture its stated arity.
  defp calls(file) do
    {:ok, ast} = file |> File.read!() |> Code.string_to_quoted()
    aliases = aliases(ast)

    {_ast, calls} =
      Macro.prewalk(ast, [], fn
        {:@, _, [{name, _, _}]}, acc when name in @typespecs ->
          {nil, acc}

        {directive, _, _}, acc when directive in [:alias, :require, :import] ->
          {nil, acc}

        {:&, _, [{:/, _, [{{:., _, [mod, fun]}, _, []}, arity]}]}, acc when is_atom(fun) ->
          {nil, add(acc, mod, fun, arity, aliases)}

        {:|>, _, [left, {{:., _, [mod, fun]}, _, args}]}, acc when is_atom(fun) ->
          # The left side wrapped, so a pipe in it is itself seen as a pipe.
          {{:__block__, [], [left]}, add(acc, mod, fun, length(args) + 1, aliases)}

        {{:., _, [mod, fun]}, _, args} = node, acc when is_atom(fun) and is_list(args) ->
          {node, add(acc, mod, fun, length(args), aliases)}

        node, acc ->
          {node, acc}
      end)

    Enum.uniq(calls)
  end

  defp add(acc, {:__aliases__, _, [head | rest]}, fun, arity, aliases) do
    module = Module.concat([Map.get(aliases, head, head) | rest])
    [{module, fun, arity} | acc]
  end

  defp add(acc, _mod, _fun, _arity, _aliases), do: acc

  # `alias A.B`, `alias A.{B, C}` and `alias A.B, as: C`, by the name each makes.
  defp aliases(ast) do
    {_ast, map} =
      Macro.prewalk(ast, %{}, fn
        {:alias, _, [{{:., _, [{:__aliases__, _, base}, :{}]}, _, names}]} = node, acc ->
          {node,
           Enum.reduce(names, acc, fn {:__aliases__, _, parts}, acc ->
             Map.put(acc, List.last(parts), Module.concat(base ++ parts))
           end)}

        {:alias, _, [{:__aliases__, _, parts}, [as: {:__aliases__, _, [name]}]]} = node, acc ->
          {node, Map.put(acc, name, Module.concat(parts))}

        {:alias, _, [{:__aliases__, _, parts}]} = node, acc ->
          {node, Map.put(acc, List.last(parts), Module.concat(parts))}

        node, acc ->
          {node, acc}
      end)

    map
  end

  # The modules a file imports, requires or uses, its aliases expanded.
  defp imported(file) do
    {:ok, ast} = file |> File.read!() |> Code.string_to_quoted()
    aliases = aliases(ast)

    {_ast, modules} =
      Macro.prewalk(ast, [], fn
        {directive, _, [{:__aliases__, _, [head | rest]} | _]} = node, acc
        when directive in [:import, :require, :use] ->
          {node, [Module.concat([Map.get(aliases, head, head) | rest]) | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.uniq(modules)
  end

  defp module_hidden?(module) do
    match?({:docs_v1, _, _, _, :hidden, _, _}, Code.fetch_docs(module))
  end

  # How `module`'s docs show `fun/arity`: :documented, :hidden, :undocumented or :missing.
  defp shown(module, fun, arity) do
    {:docs_v1, _, _, _, moduledoc, _, docs} = Code.fetch_docs(module)

    entry =
      Enum.find(docs, fn {{kind, name, max}, _, _, _, meta} ->
        kind in [:function, :macro] and name == fun and
          arity in (max - Map.get(meta, :defaults, 0))..max//1
      end)

    case {moduledoc, entry} do
      {:hidden, _} -> :hidden
      {_, nil} -> :missing
      {_, {_, _, _, :hidden, _}} -> :hidden
      {_, {_, _, _, %{}, _}} -> :documented
      {_, _} -> :undocumented
    end
  end

  defp data?(module), do: String.starts_with?(Atom.to_string(module), "Elixir.Macaw.Data.")

  defp reader_module(file) do
    [_, name] = Regex.run(~r/defmodule ([\w.]+) do/, File.read!(file))
    Module.concat([name])
  end

  @tag verifies: "forms-public-api"
  test "the readers call only macaw_data's documented public functions" do
    hidden =
      for file <- @readers,
          own = reader_module(file),
          {module, fun, arity} <- calls(file),
          data?(module) and module != own,
          (shown = shown(module, fun, arity)) != :documented,
          do: "#{Path.basename(file)}: #{inspect(module)}.#{fun}/#{arity} (#{shown})"

    assert Enum.uniq(hidden) == [],
           "the readers call what is not documented public API:\n" <>
             Enum.join(Enum.uniq(hidden), "\n")
  end

  @tag verifies: "forms-public-api"
  test "the readers import, require and use no hidden module of macaw_data's" do
    hidden =
      for file <- @readers,
          module <- imported(file),
          data?(module) and module_hidden?(module),
          do: "#{Path.basename(file)}: #{inspect(module)}"

    assert hidden == [], "the readers import what is not public API:\n" <> Enum.join(hidden, "\n")

    # A planted import of a hidden module is seen.
    path = Path.join(System.tmp_dir!(), "planted_#{System.unique_integer([:positive])}.ex")
    File.write!(path, "defmodule P do\n  import Macaw.Data.Lists, only: [proper?: 1]\nend\n")
    on_exit(fn -> File.rm(path) end)

    assert imported(path) == [Macaw.Data.Lists]
    assert module_hidden?(Macaw.Data.Lists)
  end

  @tag verifies: "forms-public-api"
  test "the guard sees a call to a hidden function, a missing one and an undocumented one" do
    assert shown(Macaw.Data.Source.Static, :words, 1) == :hidden
    assert shown(Macaw.Data.Source.Static, :assembled, 3) == :missing
    assert shown(Macaw.Data.Source.Static, :assemble, 2) == :documented
    assert shown(Macaw.Data.Source.Static.Form, :to_map, 1) == :hidden

    planted = """
    defmodule Planted do
      alias Macaw.Data.{Schema, Source.Static}
      alias Macaw.Data.Table, as: T
      @spec f(Schema.t()) :: term()
      def f(x), do: x |> Static.words() |> T.size() |> then(&Schema.spell/1)
    end
    """

    path = Path.join(System.tmp_dir!(), "planted_#{System.unique_integer([:positive])}.ex")
    File.write!(path, planted)
    on_exit(fn -> File.rm(path) end)

    # The spec's type is no call; the pipes count their piped argument; the capture its
    # stated arity; both aliases expand.
    assert path |> calls() |> Enum.filter(&data?(elem(&1, 0))) |> Enum.sort() ==
             Enum.sort([
               {Macaw.Data.Source.Static, :words, 1},
               {Macaw.Data.Table, :size, 1},
               {Macaw.Data.Schema, :spell, 1}
             ])

    refute shown(Macaw.Data.Source.Static, :words, 1) == :documented
  end
end
