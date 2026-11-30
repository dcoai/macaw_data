defmodule Macaw.Data.OnUnitsTest do
  # macaw_data takes units and quantities from macaw_units, and formats from nowhere
  # (spec/00 §3, macaw_data#468, #469, dco-tek/macaw/macaw#478 steps 4 and 5): its copies of
  # Unit, Quantity and Format are gone, and macaw_format, presentation, is no dependency.
  use ExUnit.Case, async: true

  @moved ~w(Macaw.Data.Unit Macaw.Data.Quantity Macaw.Data.Format)

  # The files under `root` that name a moved module, with the names they hold.
  defp naming(root) do
    for file <- Path.wildcard(Path.join(root, "**/*.{ex,exs,zig}")),
        text = File.read!(file),
        named = Enum.filter(@moved, &String.contains?(text, &1)),
        named != [],
        do: {Path.relative_to(file, root), named}
  end

  describe "the dependency" do
    @tag verifies: "data-on-units-guard"
    test "macaw_units is a dependency and macaw_format is not, nor does anything pull it" do
      deps = for dep <- Mix.Project.config()[:deps], do: elem(dep, 0)
      assert :macaw_units in deps
      refute :macaw_format in deps
      refute Map.has_key?(Mix.Dep.Lock.read(), :macaw_format)
    end

    @tag verifies: "data-on-units-guard"
    test "no file of lib names Macaw.Data.Unit, Macaw.Data.Quantity or Macaw.Data.Format" do
      assert naming("lib") == []
    end

    @tag verifies: "data-on-units-guard"
    @tag :tmp_dir
    test "the check sees a planted name", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "a"))
      File.write!(Path.join(dir, "a/b.ex"), "alias Macaw.Data.Quantity\n")
      File.write!(Path.join(dir, "c.ex"), "Macaw.Units.Unit.parse(\"s\")\n")
      assert naming(dir) == [{"a/b.ex", ["Macaw.Data.Quantity"]}]
    end
  end
end
