defmodule Macaw.Data.Unit.LayerTest do
  # macaw's rules on top of the `ucum` library's reading of UCUM (spec/03 §1–§6,
  # macaw_data#442, #444): what `ucum` answers as the standard does and macaw answers its own
  # way, and what macaw takes from `ucum` unchanged.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.Unit

  describe "aliases before UCUM" do
    @tag verifies: "units-alias-read"
    test "a person's ft is the foot, though UCUM reads ft as the femtotonne" do
      assert Ucum.valid?("ft")
      assert Unit.dimension!("ft") == %{mass: 1}
      assert Unit.parse_alias("ft") == {:ok, "[ft_i]"}
      assert Unit.parse_alias("MB") |> elem(1) |> elem(0) == :ambiguous
    end
  end

  describe "levels" do
    @tag verifies: "units-dimension-factor"
    test "every special unit that is not affine is a level of its own, never ucum's :nonlinear" do
      assert Ucum.kind!("Np") == :nonlinear
      assert Unit.kind!("Np") == :logarithmic
      assert Unit.kind!("dB/s") == :logarithmic
      assert Unit.dimension!("Np") == %{"Np" => 1}
      assert Unit.dimension!("B[V]") == %{"B[V]" => 1}
      assert Unit.dimension!("dB[SPL]") == %{sound_pressure_level: 1}
      assert Unit.factor!("dNp") == {1, 10}
    end

    @tag verifies: "units-convert"
    test "a level against a linear unit or another level is :logarithmic, never ucum's reasons" do
      assert Ucum.conversion("dB", "1") == {:error, {:not_linear, "dB", "1"}}
      assert Unit.conversion("dB", "1") == {:error, {:logarithmic, "dB", "1"}}
      assert Unit.conversion("Np", "B") == {:error, {:logarithmic, "Np", "B"}}
      assert Unit.conversion("[pH]", "mol/l") == {:error, {:logarithmic, "[pH]", "mol/l"}}
      assert Unit.conversion("Np", "dNp") == {:ok, {{10, 1}, {0, 1}}}
      assert Unit.conversion("dB/s", "B/min") == {:ok, {{6, 1}, {0, 1}}}
      assert Unit.convert(30, "dB", "1") == {:error, {:logarithmic, "dB", "1"}}
    end

    @tag verifies: "units-convert"
    test "an affine unit inside a term is :affine_in_term, never ucum's :special_in_term" do
      assert Ucum.conversion("Cel/h", "K/h") == {:error, {:special_in_term, "Cel/h"}}
      assert Unit.conversion("Cel/h", "K/h") == {:error, {:affine_in_term, "Cel/h"}}
      assert Unit.conversion("Cel.B", "Cel.dB") == {:error, {:affine_in_term, "Cel.B"}}
      assert Unit.conversion("[degRe]", "Cel") == {:ok, {{5, 4}, {0, 1}}}
      assert Unit.kind!("[degRe]") == :affine
    end
  end

  describe "what macaw takes from ucum" do
    @tag verifies: "units-dimension-factor"
    test "an arbitrary unit's string-keyed dimension passes through and converts only to itself" do
      assert Unit.dimension!("[IU]/ml") == %{"[iU]" => 1, length: -3}
      assert Unit.dimension!("[IU]/ml.By") == %{"[iU]" => 1, length: -3, information: 1}
      assert Unit.conversion("[IU]/ml", "[IU]/l") == {:ok, {{1000, 1}, {0, 1}}}
      assert Unit.conversion("[IU]", "ml") == {:error, {:dimension, "[IU]", "ml"}}
    end

    @tag verifies: "units-grammar"
    test "parentheses and powers of ten read, as ucum reads them" do
      assert Unit.parse("g/(m.s2)") == Unit.parse("g/m/s2")
      assert Unit.factor!("10*3/uL") == {1_000_000_000_000, 1}
      assert Unit.symbol!("10*3/uL") == "10³/µL"
    end

    @tag verifies: "units-dimension-factor"
    test "a factor past the bound is ucum's :too_large as a value, data and levels included" do
      for code <- ~w(km999999 By99999 bit40000 dB999999) do
        assert Unit.factor(code) == {:error, {:too_large, code}}, code
        assert_raise Macaw.Data.Error, ~r/2\^65536/, fn -> Unit.factor!(code) end
      end

      assert Unit.factor!("km999999/km999998") == {1000, 1}
      assert Unit.factor!("By9999/bit9999") == {Integer.pow(8, 9999), 1}
      assert Unit.conversion("m999999", "km999999") == {:error, {:too_large, "km999999"}}
      assert Unit.format_error({:too_large, "km999999"}) =~ "km999999"
    end
  end

  describe "a resolved conversion" do
    @pairs [{"Gm", "nm"}, {"nm", "Gm"}, {"km/h", "m/s"}, {"Cel", "[degF]"}, {"deg", "rad"}]

    @tag verifies: "units-convert-resolved"
    property "a value past a float's range is an error value, never a raise" do
      check all(
              {from, to} <- member_of(@pairs),
              value <-
                one_of([
                  float(),
                  map(integer(250..400), &Integer.pow(10, &1)),
                  map(integer(250..400), &(-Integer.pow(10, &1)))
                ])
            ) do
        {:ok, conversion} = Unit.conversion(from, to)

        case Unit.convert(value, from, to) do
          {:ok, float} ->
            assert is_float(float)
            assert Unit.convert(value, conversion) == {:ok, float}

          {:error, reason} ->
            assert reason == {:out_of_range, value, from, to}
            assert Unit.convert(value, conversion) == {:error, :out_of_range}
        end
      end
    end

    @tag verifies: "units-convert-resolved"
    test "a resolved conversion answers convert/3's floats, and refuses what it is not" do
      {:ok, conversion} = Unit.conversion("km/h", "m/s")
      assert Unit.convert(72, conversion) == Unit.convert(72, "km/h", "m/s")
      assert Unit.convert!(72, conversion) == 20.0
      assert Unit.convert(1.0e300, "Gm", "nm") == {:error, {:out_of_range, 1.0e300, "Gm", "nm"}}
      assert Unit.convert(:one, conversion) == {:error, :not_a_number}
      assert Unit.convert(1, {:x, 1}) == {:error, {:not_a_conversion, {:x, 1}}}
      {:ok, giga} = Unit.conversion("Gm", "nm")
      assert_raise Macaw.Data.Error, fn -> Unit.convert!(1.0e300, giga) end
    end
  end

  describe "symbols" do
    @tag verifies: "units-symbol-written"
    test "the symbols macaw fixed stay its own; a code it never showed takes UCUM's" do
      expected = %{
        "us" => "µs",
        "[nmi_i]" => "nmi",
        "[acr_us]" => "ac",
        "[gal_us]" => "gal",
        "[pt_us]" => "pt",
        "[foz_us]" => "fl oz",
        "[gal_br]" => "gal",
        "[pt_br]" => "pt",
        "[foz_br]" => "fl oz",
        "[stone_av]" => "st",
        "[kn_i]" => "kn",
        "[HP]" => "hp",
        "mm[Hg]" => "mmHg",
        "[in_i'Hg]" => "inHg",
        "[degRe]" => "°Ré",
        "Np" => "Np",
        "[IU]" => "i.U."
      }

      for {code, symbol} <- expected, do: assert(Unit.symbol!(code) == symbol, code)
      assert Ucum.symbol!("us") == "μs"
    end
  end
end
