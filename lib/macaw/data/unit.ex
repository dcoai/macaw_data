defmodule Macaw.Data.Unit do
  @moduledoc """
  Units named by their UCUM codes (spec/03 §1–§7, D-138, D-155).

  A unit is named by its code in the Unified Code for Units of Measure — UCUM,
  <https://ucum.org/ucum>, Regenstrief Institute — the case-sensitive, unambiguous codes
  OpenTelemetry's semantic conventions use: `s`, `ms`, `By`, `kBy`, `MiBy`, `%`, `Cel`,
  `kW.h`, `{request}/s`, `[lb_av]`, `mm[Hg]`. One code per unit is the point: a source that
  says `"s"` and one that says `"sec"` must not draw two labels, so a code is checked,
  never guessed at. Every atom and prefix here is UCUM's, with UCUM's definition, checked
  against the UCUM essence table (`ucum-essence.xml`, version 2.2, 2024-06-17).

  Codes are read by the `ucum` library, which gives UCUM's own answers (spec/03 §1): all of
  UCUM's grammar (§2.1 of the specification, *Syntax rules*) over its whole essence table
  (`Ucum.prefixes/0`, `Ucum.atoms/0`). A symbol is matched whole before it is split into a
  prefix and an atom (§2.1.4), so `min` is the minute, and a prefix is refused on an atom
  UCUM does not call metric (`kmin`, `k[in_i]`). This module is macaw's layer over it,
  keeping macaw's stricter rules on top: data has a dimension of its own, a level never
  meets a linear unit, a currency annotation is a currency, a person's symbol is read
  before UCUM's reading of the same spelling, and the symbols macaw shows are its own
  where it has fixed them (spec/03 §2–§5).

  A code has a dimension and an exact factor to its base (the second, the byte, the
  meter, the gram, the kelvin, the radian, the coulomb, the candela): a rational, times a
  power of π for a code holding the degree. So values scale between two codes of one
  dimension — 1,500 `ms` is 1.5 `s` — and convert exactly, `value × scale + offset`
  (`conversion/2`). `Cel`, `[degF]` and `[degRe]` are UCUM's affine special units, scales
  with an offset: they have no factor and convert by their offsets. UCUM's other special
  units (`B`, `B[SPL]`, `Np`, `[pH]`, …) are levels here, each with a dimension of its
  own, so a decibel scales to a bel and never to a linear unit. A currency never
  converts: an exchange rate is data.

  A person types symbols, not codes: `parse_alias/1` reads them, and refuses an ambiguous
  one (`KB`, `gal`) naming the codes it could mean.

  ## Examples

      iex> Macaw.Data.Unit.valid?("kW.h")
      true

      iex> Macaw.Data.Unit.parse("sec")
      {:error, {:unknown_atom, "sec"}}

      iex> Macaw.Data.Unit.symbol!("By/s")
      "B/s"

      iex> Macaw.Data.Unit.convert!(1500, "ms", "s")
      1.5

      iex> Macaw.Data.Unit.parse_alias("mph")
      {:ok, "[mi_i]/h"}

      iex> Macaw.Data.Unit.from_telemetry(:millisecond)
      {:ok, "ms"}

  """

  alias Macaw.Data.Unit.{Alias, Currency}

  @typedoc "A UCUM code, such as `ms` or `{request}/s`."
  @type code :: String.t()

  @typedoc """
  One component of a code: a prefixed atom, an integer factor or an annotation standing
  alone, with its exponent — negated when the component divides.
  """
  @type component :: %{
          prefix: String.t() | nil,
          atom: String.t() | nil,
          factor: pos_integer() | nil,
          annotation: String.t() | nil,
          exponent: integer()
        }

  @typedoc "Why a string is not a code, or a symbol not an alias."
  @type reason ::
          :empty
          | {:syntax, String.t()}
          | {:unknown_atom, String.t()}
          | {:not_metric, String.t(), String.t()}
          | {:unknown_currency, String.t()}
          | {:too_large, String.t()}

  @typedoc "Why `parse_alias/1` refuses a symbol."
  @type alias_reason ::
          {:ambiguous, String.t(), [{code(), String.t()}, ...]}
          | {:unknown_alias, String.t()}

  @typedoc "Why `conversion/2` refuses a pair of codes."
  @type conversion_reason ::
          {:dimension | :logarithmic | :currency, code(), code()}
          | {:affine_in_term, code()}
          | {:too_large, code()}

  @typedoc """
  A base dimension and its exponent; `%{}` is dimensionless. An arbitrary unit of UCUM's
  (`[IU]`) and a level other than the bel's two (`Np`, `[pH]`) are each a dimension of
  their own under a code, as `ucum` keeps an arbitrary unit: `[IU]/ml` is
  `%{"[iU]" => 1, length: -3}`.
  """
  @type dimension :: %{
          optional(
            :time
            | :information
            | :length
            | :mass
            | :temperature
            | :angle
            | :charge
            | :luminous_intensity
            | :level
            | :sound_pressure_level
            | {:currency, String.t()}
            | String.t()
          ) => integer()
        }

  @typedoc "An exact rational factor, `{numerator, denominator}`."
  @type ratio :: {pos_integer(), pos_integer()}

  @typedoc """
  An exact factor: a rational, or `{numerator, denominator, k}` — the rational times
  π to the non-zero power `k`, for a code holding the degree.
  """
  @type exact :: ratio() | {pos_integer(), pos_integer(), integer()}

  @typedoc """
  How a code's values relate to its base: by a factor, an offset, or a logarithm — or one
  of UCUM's few other functions (`[p'diop]`, `%[slope]`), which are levels here as the
  logarithms are.
  """
  @type kind :: :linear | :affine | :logarithmic

  # macaw's rules over UCUM's table (spec/03 §2, D-155): the atoms whose dimension macaw
  # keeps differently. UCUM makes the bit dimensionless; here data is a dimension of its
  # own. UCUM gives a bel its argument's dimension; here each of its logarithmic
  # references is a level dimension of its own, in which a decibel is a tenth of a bel.
  # Every other special unit of UCUM's that is not affine is a level of its own too, under
  # its code (`level_dimension/1`). Every other atom's dimension is `Ucum.atom/1`'s.
  @dimensions %{
    "By" => %{information: 1},
    "bit" => %{information: 1},
    "B" => %{level: 1},
    "B[SPL]" => %{sound_pressure_level: 1}
  }

  # The byte is data's base here and 8 bits in UCUM, whose base is the bit, so a code's
  # factor here is UCUM's times 1/8 for each data component, by its exponent.
  @bits_per_byte 8

  # A level's factor here is its prefix's alone, so a level stands in UCUM's reading as
  # this atom of factor one, metric and dimensionless there: `dB` is read as `dbit`.
  @level_stand_in "bit"

  # The bound on a factor's numerator and denominator, in bits: ucum's (its spec/01 §6),
  # held by macaw's own scaling of data too, so no code's factor exhausts the machine.
  @factor_bits 65_536

  # The display symbols macaw fixed before it read UCUM through `ucum` (spec/03 §5), where
  # UCUM's print symbol differs; every other atom and prefix shows UCUM's.
  @symbols %{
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
    "m[Hg]" => "mHg",
    "[in_i'Hg]" => "inHg"
  }

  # The micro sign (U+00B5), where UCUM prints the Greek mu (U+03BC).
  @prefix_symbols %{"u" => "µ"}

  @superscripts %{
    ?0 => "⁰",
    ?1 => "¹",
    ?2 => "²",
    ?3 => "³",
    ?4 => "⁴",
    ?5 => "⁵",
    ?6 => "⁶",
    ?7 => "⁷",
    ?8 => "⁸",
    ?9 => "⁹"
  }

  @doc """
  The components of a code, or why it is not one (spec/03 §1).

  ## Examples

      iex> Macaw.Data.Unit.parse("km/h")
      {:ok,
       [
         %{prefix: "k", atom: "m", factor: nil, annotation: nil, exponent: 1},
         %{prefix: nil, atom: "h", factor: nil, annotation: nil, exponent: -1}
       ]}

      iex> Macaw.Data.Unit.parse("kmin")
      {:error, {:not_metric, "k", "min"}}

  """
  @spec parse(String.t()) :: {:ok, [component(), ...]} | {:error, reason()}
  def parse(code) when is_binary(code) do
    with {:ok, components} <- Ucum.parse(code),
         :ok <- known_currencies(components),
         do: {:ok, components}
  end

  @doc "Whether a string is a code `parse/1` reads."
  @spec valid?(term()) :: boolean()
  def valid?(code) when is_binary(code), do: match?({:ok, _}, parse(code))
  def valid?(_code), do: false

  @doc """
  The dimension of a code: `{:ok, dimension}`, each base dimension's exponent, `%{}` when
  dimensionless; `parse/1`'s `{:error, reason}` for a string that is not a code
  (spec/00 §5). `dimension!/1` answers the dimension or raises.

  ## Examples

      iex> Macaw.Data.Unit.dimension("[psi]")
      {:ok, %{mass: 1, length: -1, time: -2}}
      iex> Macaw.Data.Unit.dimension!("dB[SPL]")
      %{sound_pressure_level: 1}
      iex> Macaw.Data.Unit.dimension("furlong")
      {:error, {:unknown_atom, "furlong"}}

  """
  @spec dimension(code()) :: {:ok, dimension()} | {:error, reason()}
  def dimension(code), do: with({:ok, components} <- parsed(code), do: {:ok, dims(components)})

  @doc "As `dimension/1`, the dimension alone, raising `Macaw.Data.Error` in `format_error/1`'s words."
  @spec dimension!(code()) :: dimension()
  def dimension!(code) do
    case dimension(code) do
      {:ok, value} -> value
      {:error, reason} -> raise error(reason)
    end
  end

  @doc """
  The exact factor of a code to its base: `{numerator, denominator}`, or
  `{numerator, denominator, k}` — that rational times πᵏ — for a code holding the degree,
  or `nil` for a code holding an affine unit (`Cel`, `[degF]`, `[degRe]`), as
  `{:ok, factor}`; `parse/1`'s `{:error, reason}` for a string that is not a code, and
  `{:error, {:too_large, code}}` for a factor past `ucum`'s bound, 2⁶⁵⁵³⁶ (spec/03 §2).
  `factor!/1` answers the factor or raises.

  ## Examples

      iex> Macaw.Data.Unit.factor("[ft_i]")
      {:ok, {381, 1250}}
      iex> Macaw.Data.Unit.factor!("deg")
      {1, 180, 1}

  """
  @spec factor(code()) :: {:ok, exact() | nil} | {:error, reason()}
  def factor(code) do
    with {:ok, components} <- parsed(code),
         {:ok, exact} <- exact_of(code, components),
         do: {:ok, exact && public(exact)}
  end

  @doc "As `factor/1`, the factor alone, raising `Macaw.Data.Error` in `format_error/1`'s words."
  @spec factor!(code()) :: exact() | nil
  def factor!(code) do
    case factor(code) do
      {:ok, value} -> value
      {:error, reason} -> raise error(reason)
    end
  end

  @doc """
  The ISO 4217 code a code is in when it is a currency alone — `{iso4217:USD}` is
  `"USD"` — else `nil`: a rate (`{iso4217:USD}/h`), any other unit, or a string that is not
  a code (spec/03 §4).

  ## Examples

      iex> Macaw.Data.Unit.currency("{iso4217:EUR}")
      "EUR"

      iex> Macaw.Data.Unit.currency("{iso4217:EUR}/kW/h")
      nil

  """
  @spec currency(term()) :: String.t() | nil
  def currency(code) when is_binary(code) do
    with {:ok, components} <- parse(code),
         [{{:currency, iso}, 1}] <- Map.to_list(dims(components)) do
      iso
    else
      _other -> nil
    end
  end

  def currency(_code), do: nil

  @doc """
  An ISO 4217 code's minor units — the decimals an amount in it is written to — or `nil`
  for a code with none (`XAU`), as `{:ok, units}`; `{:error, {:unknown_currency, code}}`
  for a code not in the table. `minor_units!/1` answers the units or raises.

  ## Examples

      iex> Enum.map(~w(USD JPY BHD XAU), &Macaw.Data.Unit.minor_units!/1)
      [2, 0, 3, nil]
      iex> Macaw.Data.Unit.minor_units("ZZZ")
      {:error, {:unknown_currency, "ZZZ"}}

  """
  @spec minor_units(String.t()) :: {:ok, non_neg_integer() | nil} | {:error, reason()}
  def minor_units(iso), do: Currency.minor_units(iso)

  @doc "As `minor_units/1`, the units alone, raising `Macaw.Data.Error` in `format_error/1`'s words."
  @spec minor_units!(String.t()) :: non_neg_integer() | nil
  def minor_units!(iso) do
    case minor_units(iso) do
      {:ok, value} -> value
      {:error, reason} -> raise error(reason)
    end
  end

  @doc """
  How a code's values relate to its base (spec/03 §2): `:affine` for a code holding
  `Cel`, `[degF]` or `[degRe]`, `:logarithmic` for one holding a level (`B`, `B[SPL]`,
  `Np`, any of UCUM's special units that is not affine), else `:linear`, as
  `{:ok, kind}`; `parse/1`'s `{:error, reason}` for a string that is not a code.
  `kind!/1` answers the kind or raises.

  ## Examples

      iex> Macaw.Data.Unit.kind("dB")
      {:ok, :logarithmic}

  """
  @spec kind(code()) :: {:ok, kind()} | {:error, reason()}
  def kind(code), do: with({:ok, components} <- parsed(code), do: {:ok, kind_of(components)})

  @doc "As `kind/1`, the kind alone, raising `Macaw.Data.Error` in `format_error/1`'s words."
  @spec kind!(code()) :: kind()
  def kind!(code) do
    case kind(code) do
      {:ok, value} -> value
      {:error, reason} -> raise error(reason)
    end
  end

  @doc """
  The exact conversion from one code to another (spec/03 §6, D-155):
  `{:ok, {scale, offset}}`, so that a value in `from` is `value × scale + offset` in `to`
  — `scale` an exact factor (`{n, d}`, or `{n, d, k}` for n/d·πᵏ), `offset` an exact
  signed rational `{n, d}` — or why the two do not convert.

  Two codes of one dimension convert by their factors. The affine units `Cel` and
  `[degF]` convert with their offsets, standing alone. A logarithmic unit converts only
  to its own level. A currency never converts. A refusal is `{:dimension, from, to}`,
  `{:logarithmic, from, to}`, `{:currency, from, to}`, `{:affine_in_term, code}`,
  `{:too_large, code}` for a scale past `ucum`'s bound, or the reason `parse/1` refuses a
  code.

  ## Examples

      iex> Macaw.Data.Unit.conversion("Cel", "[degF]")
      {:ok, {{9, 5}, {32, 1}}}

      iex> Macaw.Data.Unit.conversion("[lb_av]", "kg")
      {:ok, {{45359237, 100000000}, {0, 1}}}

      iex> Macaw.Data.Unit.conversion("dB[SPL]", "Pa")
      {:error, {:logarithmic, "dB[SPL]", "Pa"}}

  """
  @spec conversion(code(), code()) ::
          {:ok, {exact(), {integer(), pos_integer()}}} | {:error, reason() | conversion_reason()}
  def conversion(from, to) do
    with {:ok, fc} <- parse(from),
         {:ok, tc} <- parse(to) do
      cond do
        from == to -> {:ok, {{1, 1}, {0, 1}}}
        currencies(fc) != currencies(tc) -> {:error, {:currency, from, to}}
        dims(fc) != dims(tc) -> {:error, {mismatch(fc, tc), from, to}}
        # One macaw dimension is one UCUM dimension here, and the ratio of two codes is the
        # same in both (the byte's base differs, the ratio doesn't), so UCUM converts it; a
        # level within its own level by its prefixes, a decibel a tenth of a bel.
        true -> ucum_conversion({from, fc}, {to, tc})
      end
    end
  end

  defp ucum_conversion({from, fc}, {to, tc}) do
    {ucum_from, ucum_to} = {ucum_code(from, fc), ucum_code(to, tc)}

    case Ucum.conversion(ucum_from, ucum_to) do
      {:ok, conversion} ->
        {:ok, conversion}

      # Never reached while macaw refuses a level against a linear unit first; mapped so
      # `ucum`'s name for it never leaks (macaw_data#444).
      {:error, {:not_linear, _ucum_from, _ucum_to}} ->
        {:error, {:logarithmic, from, to}}

      {:error, {:special_in_term, code}} ->
        {:error, {:affine_in_term, original(code, {ucum_from, from}, {ucum_to, to})}}

      {:error, {:too_large, code}} ->
        {:error, {:too_large, original(code, {ucum_from, from}, {ucum_to, to})}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The code a caller gave for the code macaw asked `ucum` about in its place.
  defp original(code, {code, from}, _to), do: from
  defp original(_code, _from, {_ucum_to, to}), do: to

  @doc """
  A value in `from` written in `to` (spec/03 §6): `value × scale + offset` of
  `conversion/2`, as a float — the value, the scale and the offset exact, and the
  arithmetic rounded once (`convert/2`), as `{:ok, float}`; `{:error, reason}` for a pair
  `conversion/2` refuses, `{:error, :not_a_number}` for a value that is no number, and
  `{:error, {:out_of_range, value, from, to}}` for an answer past what a float holds
  (spec/00 §5). `convert!/3` answers the float or raises.

  To convert many values between one pair of codes, resolve the conversion once with
  `conversion/2` and apply it to each with `convert/2`.

  ## Examples

      iex> Macaw.Data.Unit.convert(2_500_000, "By", "MBy")
      {:ok, 2.5}

      iex> Macaw.Data.Unit.convert!(100, "Cel", "[degF]")
      212.0

      iex> Macaw.Data.Unit.convert!(30, "dB", "B")
      3.0

      iex> Macaw.Data.Unit.convert(1, "By", "s")
      {:error, {:dimension, "By", "s"}}

      iex> Macaw.Data.Unit.convert(1.0e300, "Gm", "nm")
      {:error, {:out_of_range, 1.0e300, "Gm", "nm"}}

  """
  @spec convert(number(), code(), code()) :: {:ok, float()} | {:error, term()}
  def convert(value, from, to) when is_number(value) do
    with {:ok, conversion} <- conversion(from, to) do
      case convert(value, conversion) do
        {:error, :out_of_range} -> {:error, {:out_of_range, value, from, to}}
        answer -> answer
      end
    end
  end

  def convert(_value, _from, _to), do: {:error, :not_a_number}

  @doc "As `convert/3`, the float alone, raising `Macaw.Data.Error` in `format_error/1`'s words."
  @spec convert!(number(), code(), code()) :: float()
  def convert!(value, from, to) do
    case convert(value, from, to) do
      {:ok, value} -> value
      {:error, reason} -> raise error(reason)
    end
  end

  @doc """
  A value written by a conversion `conversion/2` resolved (spec/03 §6), without reading
  the codes again: `value × scale + offset` as a float, the value, the scale and the
  offset exact and the answer rounded once, by `Ucum.convert/2`. Answers `{:ok, float}`,
  `{:error, :not_a_number}` for a value that is no number, `{:error, :out_of_range}` for
  an answer past what a float holds, and `{:error, {:not_a_conversion, term}}` for a
  conversion that is not `{scale, offset}` as `conversion/2` answers it. Nothing raises,
  whatever the value's size. `convert!/2` answers the float or raises.

  ## Examples

      iex> {:ok, conversion} = Macaw.Data.Unit.conversion("km/h", "m/s")
      iex> Macaw.Data.Unit.convert(72, conversion)
      {:ok, 20.0}

      iex> {:ok, conversion} = Macaw.Data.Unit.conversion("Gm", "nm")
      iex> Macaw.Data.Unit.convert(1.0e300, conversion)
      {:error, :out_of_range}

  """
  @spec convert(number(), {exact(), {integer(), pos_integer()}}) ::
          {:ok, float()} | {:error, :not_a_number | :out_of_range | {:not_a_conversion, term()}}
  def convert(value, conversion), do: Ucum.convert(value, conversion)

  @doc "As `convert/2`, the float alone, raising `Macaw.Data.Error` in `format_error/1`'s words."
  @spec convert!(number(), {exact(), {integer(), pos_integer()}}) :: float()
  def convert!(value, conversion) do
    case convert(value, conversion) do
      {:ok, value} -> value
      {:error, reason} -> raise error(reason)
    end
  end

  @doc """
  The code a person means by a symbol they typed (spec/03 §3, D-155): `°C`, `lb`,
  `mph`, `kWh`, `KiB`. The alias table is read first, so a person's `B` is the byte and
  not the bel; a symbol the table does not hold is read by `parse/1`, a code being its
  own alias. An ambiguous symbol is refused with the codes it could mean, never guessed.
  Surrounding whitespace is ignored.

  ## Examples

      iex> Macaw.Data.Unit.parse_alias("°F")
      {:ok, "[degF]"}

      iex> Macaw.Data.Unit.parse_alias("KB")
      {:error, {:ambiguous, "KB", [{"kBy", "1,000 bytes"}, {"KiBy", "1,024 bytes"}]}}

      iex> Macaw.Data.Unit.parse_alias("kPa")
      {:ok, "kPa"}

  """
  @spec parse_alias(String.t()) :: {:ok, code()} | {:error, alias_reason()}
  def parse_alias(symbol) when is_binary(symbol) do
    symbol = String.trim(symbol)

    case Alias.lookup(symbol) do
      {:code, code} -> {:ok, code}
      {:ambiguous, choices} -> {:error, {:ambiguous, symbol, choices}}
      :none -> if valid?(symbol), do: {:ok, symbol}, else: {:error, {:unknown_alias, symbol}}
    end
  end

  @doc """
  A refusal of `parse/1`, `parse_alias/1` or `conversion/2` as a line a person reads; a
  reason of `ucum`'s that macaw passes through (`:too_large`) in `Ucum.format_error/1`'s
  words.

  ## Examples

      iex> Macaw.Data.Unit.format_error({:ambiguous, "gal", [{"[gal_us]", "US gallon"}, {"[gal_br]", "imperial gallon"}]})
      ~s|"gal" is ambiguous: [gal_us] (US gallon) or [gal_br] (imperial gallon)|

  """
  @spec format_error(reason() | alias_reason() | conversion_reason() | term()) :: String.t()
  def format_error({:ambiguous, symbol, choices}) do
    {last, rest} =
      choices |> Enum.map(fn {code, meaning} -> "#{code} (#{meaning})" end) |> List.pop_at(-1)

    or_list = if rest == [], do: last, else: Enum.join(rest, ", ") <> " or " <> last
    "#{inspect(symbol)} is ambiguous: #{or_list}"
  end

  def format_error({:unknown_alias, symbol}),
    do: "#{inspect(symbol)} is neither a unit symbol this vocabulary knows nor a UCUM code"

  def format_error({:dimension, from, to}),
    do: "#{inspect(from)} and #{inspect(to)} measure different dimensions"

  def format_error({:logarithmic, from, to}),
    do: "a level converts only to its own level, so #{inspect(from)} and #{inspect(to)} do not"

  def format_error({:currency, from, to}) do
    "#{inspect(from)} and #{inspect(to)} are in different currencies, which never convert: " <>
      "an exchange rate is data, not a fact about a unit"
  end

  def format_error({:affine_in_term, code}) do
    "#{inspect(code)} holds °C or °F inside a term, which is not a temperature and has no " <>
      "offset to convert by"
  end

  def format_error({:unknown_currency, code}),
    do: "#{inspect(code)} is not an ISO 4217 code of the currency extension"

  def format_error(:empty), do: "a unit code is not empty"
  def format_error(:not_a_number), do: "a value converts only when it is a number"
  def format_error({:syntax, rest}), do: "a UCUM code does not read at #{inspect(rest)}"

  def format_error({:unknown_atom, atom}),
    do: "#{inspect(atom)} is not a UCUM unit this vocabulary reads"

  def format_error({:not_metric, prefix, atom}),
    do: "#{inspect(atom)} is not metric, so it takes no prefix (#{inspect(prefix)})"

  # A reason `ucum` answers and macaw passes through, in `ucum`'s words (`:too_large`).
  def format_error(reason), do: Ucum.format_error(reason)

  @doc """
  The display symbol of a code (spec/03 §5): `B` for `By`, `µs` for `us`, `°C` for
  `Cel`, `kW·h` for `kW.h`, `m²` for `m2`; the factor `1` and annotations are dropped, so
  `1` and `{request}` are `""`.

  ## Options

  - `:annotations` - write an annotation standing alone as its text (`{request}/s` →
    `request/s`), default `false`

  ## Examples

      iex> Macaw.Data.Unit.symbol("us")
      {:ok, "µs"}

      iex> Macaw.Data.Unit.symbol!("{request}/s", annotations: true)
      "request/s"

  """
  @spec symbol(code(), keyword()) :: {:ok, String.t()} | {:error, reason()}
  def symbol(code, opts \\ []) do
    with {:ok, components} <- parsed(code), do: {:ok, symbol_of(components, opts)}
  end

  @doc "As `symbol/2`, the symbol alone, raising `Macaw.Data.Error` in `format_error/1`'s words."
  @spec symbol!(code(), keyword()) :: String.t()
  def symbol!(code, opts \\ []) do
    case symbol(code, opts) do
      {:ok, value} -> value
      {:error, reason} -> raise error(reason)
    end
  end

  defp symbol_of(components, opts) do
    annotations? = Keyword.get(opts, :annotations, false)
    {up, down} = Enum.split_with(components, &(&1.exponent > 0))
    numerator = up |> Enum.map(&written(&1, annotations?)) |> Enum.reject(&(&1 == ""))
    denominator = down |> Enum.map(&written(&1, annotations?)) |> Enum.reject(&(&1 == ""))

    case denominator do
      [] -> Enum.join(numerator, "·")
      [one] -> Enum.join(numerator, "·") <> "/" <> one
      many -> Enum.join(numerator, "·") <> "/(" <> Enum.join(many, "·") <> ")"
    end
  end

  @doc """
  The code of a `Telemetry.Metrics` unit: `Macaw.Data.Source.Telemetry.unit/1`, whose
  table lives beside the telemetry source that reads it (spec/03 §7, spec/01 §10.3.1).

  ## Examples

      iex> Macaw.Data.Unit.from_telemetry({:native, :microsecond})
      {:ok, "us"}

      iex> Macaw.Data.Unit.from_telemetry(:native)
      {:error, :native}

  """
  @spec from_telemetry(atom() | {atom(), atom()}) ::
          {:ok, code()} | {:error, :native | {:unknown, term()}}
  defdelegate from_telemetry(unit), to: Macaw.Data.Source.Telemetry, as: :unit

  # -- reading ------------------------------------------------------------------------

  # The currency extension's annotation names a code of the ISO 4217 table (spec/03 §4).
  defp known_currencies(components) do
    Enum.find_value(components, :ok, fn
      %{annotation: "iso4217:" <> code} ->
        if not Currency.known?(code), do: {:error, {:unknown_currency, code}}

      _component ->
        nil
    end)
  end

  # A code's components, or why it is none; a term that is no string reads as no code.
  defp parsed(code) when is_binary(code), do: parse(code)
  defp parsed(other), do: {:error, {:syntax, inspect(other)}}

  # What the bang twins raise: their twin's reason, and its words (spec/00 §5).
  defp error(reason),
    do: Macaw.Data.Error.exception(reason: reason, message: format_error(reason))

  # -- the table, with macaw's rules ----------------------------------------------------

  # An atom as macaw keeps it: `{dimension, kind, symbol}`. Every atom `Ucum.parse/1`
  # names is in its table, so the lookup can't miss.
  defp atom(atom) do
    {:ok, ucum} = Ucum.atom(atom)
    {dimension(atom, ucum), macaw_kind(ucum.kind), Map.get(@symbols, atom, ucum.symbol)}
  end

  defp dimension(atom, %{kind: kind, dimension: dimension}) do
    case @dimensions do
      %{^atom => dims} -> dims
      _others when kind == :nonlinear -> %{atom => 1}
      _others -> dimension
    end
  end

  # `ucum`'s `:nonlinear` is macaw's `:logarithmic` (macaw_data#444).
  defp macaw_kind(:nonlinear), do: :logarithmic
  defp macaw_kind(kind), do: kind

  defp level?(%{atom: nil}), do: false
  defp level?(%{atom: atom}), do: atom |> atom() |> elem(1) == :logarithmic

  defp data?(%{atom: atom}), do: atom in ["By", "bit"]

  # -- factors ------------------------------------------------------------------------

  # A code's factor as `{n, d, k}`, n/d·πᵏ, `nil` when it holds an affine unit, or
  # `ucum`'s `:too_large` past the bound: UCUM's factor of the code, a level read as its
  # prefix alone (`ucum_code/2`), scaled from UCUM's base of data, the bit, to the byte.
  defp exact_of(code, components) do
    case Ucum.factor(ucum_code(code, components)) do
      {:ok, nil} -> {:ok, nil}
      {:ok, factor} -> per_byte(exact(factor), data_exponent(components), code)
      {:error, {:too_large, _ucum_code}} -> {:error, {:too_large, code}}
    end
  end

  # The code `ucum` is asked about in a code's place: the code itself, unless it holds a
  # level, which is written again with each level read as the stand-in, its prefix and
  # exponent kept, and annotations, which have no unit meaning, left out.
  defp ucum_code(code, components) do
    if Enum.any?(components, &level?/1), do: written_code(components), else: code
  end

  defp written_code(components) do
    {up, down} =
      components |> Enum.flat_map(&code_parts/1) |> Enum.split_with(&(elem(&1, 1) > 0))

    numerator = if up == [], do: "1", else: Enum.map_join(up, ".", &code_part/1)
    numerator <> Enum.map_join(down, &("/" <> code_part(&1)))
  end

  defp code_parts(%{atom: nil, factor: nil}), do: []
  defp code_parts(%{atom: nil, factor: n, exponent: e}), do: [{Integer.to_string(n), e}]

  defp code_parts(%{atom: atom, prefix: prefix, exponent: e} = component) do
    atom = if level?(component), do: @level_stand_in, else: atom
    [{(prefix || "") <> atom, e}]
  end

  defp code_part({text, e}) when abs(e) == 1, do: text
  defp code_part({text, e}), do: text <> Integer.to_string(abs(e))

  defp data_exponent(components) do
    for %{atom: atom, exponent: e} = component <- components,
        atom != nil,
        data?(component),
        reduce: 0,
        do: (sum -> sum + e)
  end

  # UCUM's factor over 8ᵉ for e data components, within the bound: past it when the power
  # of two is larger than the bound and all the twos the other side can cancel.
  defp per_byte(exact, 0, _code), do: {:ok, exact}

  defp per_byte({n, d, k}, e, code) do
    if 3 * abs(e) > 2 * @factor_bits do
      {:error, {:too_large, code}}
    else
      power = Integer.pow(@bits_per_byte, abs(e))
      {n, d} = if e > 0, do: reduce({n, d * power}), else: reduce({n * power, d})

      if bits(n) > @factor_bits or bits(d) > @factor_bits,
        do: {:error, {:too_large, code}},
        else: {:ok, {n, d, k}}
    end
  end

  defp bits(n) do
    <<first, _rest::binary>> = bytes = :binary.encode_unsigned(n)
    byte_size(bytes) * 8 - (8 - length(Integer.digits(first, 2)))
  end

  defp exact({n, d}), do: {n, d, 0}
  defp exact({n, d, k}), do: {n, d, k}

  defp reduce({n, d}) do
    g = Integer.gcd(n, d)
    {div(n, g), div(d, g)}
  end

  defp public({n, d, 0}), do: {n, d}
  defp public(exact), do: exact

  # -- dimensions and kinds -----------------------------------------------------------

  # Each atom's dimension times its exponent, and each currency annotation's own. A
  # string key (an arbitrary unit, a level of its own) adds like any other.
  defp dims(components) do
    components
    |> Enum.flat_map(fn
      %{annotation: "iso4217:" <> code, atom: nil, exponent: e} ->
        [{{:currency, code}, e}]

      %{annotation: "iso4217:" <> code, atom: atom, exponent: e} ->
        [{{:currency, code}, e} | atom_dims(atom, e)]

      %{atom: nil} ->
        []

      %{atom: atom, exponent: e} ->
        atom_dims(atom, e)
    end)
    |> Enum.reduce(%{}, fn {dim, n}, acc -> Map.update(acc, dim, n, &(&1 + n)) end)
    |> Map.reject(fn {_dim, n} -> n == 0 end)
  end

  defp atom_dims(atom, e) do
    {dims, _kind, _symbol} = atom(atom)
    for {dim, n} <- dims, do: {dim, n * e}
  end

  # The currencies a code holds, each `{iso4217:…}` annotation with its exponent.
  defp currencies(components) do
    components
    |> Enum.filter(&match?("iso4217:" <> _, &1.annotation || ""))
    |> Enum.map(&{&1.annotation, &1.exponent})
    |> Enum.sort()
  end

  defp mismatch(fc, tc) do
    if logarithmic?(fc) or logarithmic?(tc), do: :logarithmic, else: :dimension
  end

  defp logarithmic?(components), do: kind_of(components) == :logarithmic

  defp kind_of(components) do
    kinds = for %{atom: atom} <- components, atom != nil, do: atom |> atom() |> elem(1)

    cond do
      :affine in kinds -> :affine
      :logarithmic in kinds -> :logarithmic
      true -> :linear
    end
  end

  # -- symbols ------------------------------------------------------------------------

  defp written(%{atom: nil, annotation: "iso4217:" <> code, exponent: e}, _annotations?),
    do: code <> superscript(abs(e))

  defp written(%{atom: nil, factor: nil, annotation: text}, true), do: text
  defp written(%{atom: nil, factor: nil}, false), do: ""
  defp written(%{atom: nil, factor: 1}, _annotations?), do: ""

  defp written(%{atom: nil, factor: n, exponent: e}, _annotations?),
    do: Integer.to_string(n) <> superscript(abs(e))

  defp written(%{atom: atom, prefix: prefix, exponent: e}, _annotations?) do
    {_dims, _kind, symbol} = atom(atom)
    prefix_symbol(prefix) <> symbol <> superscript(abs(e))
  end

  defp prefix_symbol(nil), do: ""

  defp prefix_symbol(prefix) do
    {:ok, %{symbol: symbol}} = Ucum.prefix(prefix)
    Map.get(@prefix_symbols, prefix, symbol)
  end

  defp superscript(1), do: ""

  defp superscript(n),
    do: n |> Integer.to_string() |> String.to_charlist() |> Enum.map_join(&@superscripts[&1])
end
