# 05 — Formats {#format}

A unit and a quantity say what a number is ([03](03-units.md)); a **format** says how it is written for a person. macaw_data holds the format beside them, so every Macaw package writes a value one way: a stat tile and an axis tick over one field show it alike (macaw_data#251). `Macaw.Data.Format` is a port of visualize's `Visualize.Format`, whose number notation is d3-format's, and its output is visualize's byte for byte over visualize's own cases, which carry d3's.

## 1. A format is data {#format-data}

**A format is a struct with no function in it**, `%Macaw.Data.Format{}`, as a schema is ([02 §1.1](02-derived.md#derived-value)): it can be compared, digested and carried in a delivery, and a document holds the text it is written in. **`Macaw.Data.Format.parse(specifier, opts)`** reads a d3-format specifier (§2) once and answers `{:ok, format}`, or `{:error, faults}` ([00 §5](00-overview.md#data-errors)):
- a string that is no specifier is `{[], {:specifier, text}}`, and a term that is no string `{[], {:type, :specifier}}`;
- a width over 1,024 is `{[], {:width, 1024}}`. d3 bounds none, but a document is untrusted, and a width is the length of the string it writes;
- its one option is `locale:`, a `Macaw.Data.Format.Locale` (§3), English by default: another key is `{[key], :unknown_key}`, options that are no keyword list `{[], {:type, :keyword}}`, and a locale that is no `Locale` `{[:locale], {:type, :locale}}`.

`parse!/2` answers the format alone or raises `Macaw.Data.Error` with the faults in `format_error/1`'s words. A format keeps the text it was read from (`specifier`), each part of the grammar normalized as d3 normalizes it, and its locale, so two formats read from one text under one locale are equal.

**`Macaw.Data.Format.number(format, value)`** writes a value by a format, a string. Nothing the caller passes can fail: a value that is no number (`nil`, text, any other term) is written as the locale's not-a-number, `NaN` in English, with the format's padding and alignment, as d3 writes `NaN`; under the `c` type every value is written as text (§2).

```test:format-data-parse
parse/2 answers a format struct holding no function, equal for one text under one locale; a string that is no specifier, a term that is no string, a width past 1,024, an unknown option and a locale that is no Locale are faults; parse!/2 raises them worded; number/2 writes any term, a non-number as NaN
```

## 2. The notation {#format-notation}

A specifier is d3-format's: `[[fill]align][sign][symbol][0][width][,][.precision][~][type]`.
- **fill** is any one character, written only before an **align**: `>` right (the default), `<` left, `^` center, `=` after the sign and symbol, before the digits.
- **sign**: `-` a minus for a negative only (the default), `+` a plus or a minus, `(` parentheses around a negative, a space for a positive.
- **symbol**: `$` the locale's currency before and after (§3); `#` the `0b`, `0o` and `0x` prefixes of the `b`, `o`, `x` and `X` types.
- **`0`** is zero fill: fill `0` and align `=`, which `0=` also is.
- **width** is the least length written, in characters; **`,`** groups the integer digits by the locale's grouping (§3), and with zero fill the zeros are grouped too, the grouped digits kept within the width.
- **precision** is the digits after the point for `e`, `f` and `%`, the significant digits for `g`, `p`, `r` and `s`: a significant precision is held to 1 to 21, any other to 0 to 20, and an absent one is 6.
- **`~`** trims insignificant trailing zeros, and a point left with none after it.
- **type**: `e` exponent notation; `f` fixed point; `g` either, as JavaScript's `toPrecision`; `r` decimal rounded to significant digits; `s` decimal with an SI prefix (`y` to `Y`, `µ` for micro), the prefix of the value's thousands exponent; `%` multiplied by 100, fixed, then a percent sign; `p` multiplied by 100, rounded to significant digits, then a percent sign; `d` the integer rounded to; `b`, `o`, `x` and `X` the integer rounded to in base 2, 8 and 16 (`X` upper case); `c` the value as text; `n` is `,g`. No type, or a letter none of these, is `g` with `~`, its precision 12 unless one is written.

Any other text is no specifier: `..2f`, `q!`, a trailing newline.

**The digits are d3's.** Rounding to a precision picks, of the two nearest, the one farther from zero, on the double's exact value, as JavaScript's `toFixed`, `toExponential` and `toPrecision` do: `.1e` writes 0.125 as `1.3e-1` and `.2s` writes 125 as `130`, where a rounding to even would give `1.2e-1` and `120`. An exponent is written unpadded with its sign, `1.23e+3`. A negative that rounds to zero is written without its sign unless the sign is `+`, and so is negative zero: `.1f` writes −0.01 as `0.0`, and `+.1f` writes it `-0.0`. Below a yocto, `s` writes the digits that fit (`.2s` of 10⁻²⁵ is `0.1y`).

**Where this differs from d3, it says so.** An integer is written by `d`, `b`, `o`, `x` and `X` from its exact digits, and a float past 2⁵³ from the integer it holds exactly, where JavaScript's number would round both to 17 digits. An integer past a double's range, which JavaScript would read as infinity, is `Infinity` under the other types, signed as a number is. `f` and `%` write a value past 10²¹ in full, where JavaScript's `toFixed` switches to an exponent. A value written by `c` is written as `to_string/1` writes a string, a number or an atom, and as `NaN` for any other term.

```test:format-notation-conformance
every case of visualize's d3-format conformance set writes byte for byte what visualize writes: the types, fill and align, the signs, the symbols, zero fill with grouping inside the width, trimming, the clamped precisions, the SI prefixes past yocto, and NaN padded
```

```test:format-notation-digits
a tie rounds away from zero on the exact double, as JavaScript does; a negative that rounds to zero and negative zero lose their sign unless it is +; integers write their exact digits; an integer past a double's range is Infinity; c writes text, numbers and atoms and NaN for any other term
```

## 3. The locale {#format-locale}

**A locale is a d3-format locale definition**, `%Macaw.Data.Format.Locale{}`, data like the format that holds it:

| Field | English | What it is |
|---|---|---|
| `decimal` | `"."` | the decimal point |
| `thousands` | `","` | the group separator |
| `grouping` | `[3]` | the group sizes from the right, used in turn and then again from the first, as d3 does; `[]` groups nothing |
| `currency` | `{"$", ""}` | what the `$` symbol writes before and after the number |
| `minus` | `"-"` | the minus sign |
| `nan` | `"NaN"` | what a value that is no number is written as |
| `percent` | `"%"` | the percent sign of `%` and `p` |
| `symbols` | `USD` `$`, `EUR` `€`, `GBP` `£`, `JPY` `¥` | each ISO 4217 code ([03 §4](03-units.md#units-currency)) the locale writes by a symbol; any other is written by its code |
| `periods` | `AM`, `PM` | a time's period on a twelve-hour clock (§5) |
| `days`, `short_days` | `Sunday` … `Saturday`, `Sun` … `Sat` | the weekdays from Sunday, as d3's locale lists them (§5) |
| `months`, `short_months` | `January` … `December`, `Jan` … `Dec` | the months (§5) |

`Macaw.Data.Format.Locale.english/0` is the default. **Its minus is the hyphen-minus,** as visualize writes it, where d3's default is `−` (U+2212): text a reader copies into a field reads back as a number. `Macaw.Data.Format.Locale.new(fields)` builds a locale from a keyword list or a map of these fields, each one absent being English's, and answers `{:ok, locale}` or `{:error, faults}`: a key it does not take is `{[key], :unknown_key}`; a field of the wrong kind `{[key], {:type, kind}}` (`:text` for the strings, `:grouping` for a list of positive integers, `:currency` for a pair of strings, `:symbols` for a map); a list of names of the wrong length or holding anything but strings `{[key], {:names, n}}`, `n` the names it holds (2 periods, 7 days, 12 months); a symbol under a code not in the ISO table `{[:symbols, code], {:unknown_currency, code}}`; fields that are neither a keyword list nor a map, a list holding anything but pairs among them, `{[], {:type, :keyword}}`. `new!/1` raises them. A locale is the viewer's choice, as the unit system is ([03 §12](03-units.md#quantities-systems)): nothing is derived from it, and it never changes the data.

```test:format-locale-definition
english/0 is the table's English; new/1 takes a keyword list or a map over English, and writes d3's outputs for another locale's decimal, thousands, grouping, currency, minus, nan and percent; a key it does not take, a field of the wrong kind, a symbol under an unknown code and fields that are neither are faults, and new!/1 raises them
```

## 4. Cost {#format-cost}

**The common formats write through the BIFs** (macaw_data#253). A board writes hundreds of readouts a frame, so a format is not only correct but cheap. A format whose type is `f`, `%` or `d`, with no width, no `~` and the `-` sign, under any symbol, grouping and locale (`,.2f`, `.1f`, `.0%`, `d`, `,d`, `$,.2f`), writes a float, and under `d` an integer too, with one call of `:erlang.float_to_binary/2` or `Integer.to_string/1`: its digits are that call's answer, the integer digits grouped by slicing it, and the string is built once. Every other format, and every other value, takes §2's path. **The two write the same string** for every value and every such format, which a property holds against §2's path.

A BIF is charged a few reductions whatever its work, so a call's cost is stated in both: for 1,000 floats (integers for `d`, ratios for `.0%`), the median of 15 runs on a box at load 12, against visualize's port of the same formats and the bare BIF.

| Format | visualize's port | §2's path | This path | The BIF alone |
|---|---|---|---|---|
| `,.2f` | 155,384 r, 5.70 ms | 116,195 r, 2.57 ms | 13,300 r, 0.33 ms | 4,007 r, 0.060 ms |
| `d` | 64,304 r, 4.24 ms | 62,310 r, 1.26 ms | 10,314 r, 0.23 ms | 1,007 r, 0.058 ms |
| `.0%` | 61,721 r, 4.15 ms | 58,629 r, 1.91 ms | 12,008 r, 0.22 ms | 4,007 r, 0.060 ms |
| `$,.2f` | 161,211 r, 6.37 ms | 122,023 r, 3.26 ms | 13,301 r, 0.35 ms | 4,007 r, 0.060 ms |

So `d` and `.0%` cost under 4 times the bare BIF, and the grouped `,.2f` and `$,.2f` under 6. The other types keep §2's path: `.3s` and `.3~r` cost about 107,000 and 100,000 reductions and 3.6 ms per 1,000, against visualize's 7.5 and 10.0 ms.

The suite holds each of the four to a budget in reductions, which a busy box does not move.

```test:format-cost-identical
for generated floats and integers, signed zeros, values that round to zero and values past a double's range, every format of the common shapes, under English and locales of other separators and groupings, writes the string §2's path writes
```

```test:format-cost-budget
1,000 values written by ,.2f, d, .0% and $,.2f each cost at most their budget in reductions
```

## 5. Times {#format-time}

**A time's format is a strftime pattern, read once into data too** (macaw_data#254). `Macaw.Data.Format.parse_time(pattern, opts)` answers `{:ok, %Macaw.Data.Format.Time{}}`, a struct with no function in it holding the pattern, its directives read and the locale, or `{:error, faults}`: a term that is no string is `{[], {:type, :pattern}}`, and the options are `parse/2`'s (§1). `parse_time!/2` raises them. Every string is a pattern: a `%` before a character that is no directive below is written as it stands, the `%` included, and so is a `%` that ends the pattern.

| Directive | Writes |
|---|---|
| `%Y` | the year, four digits at least |
| `%y` | the year's last two digits |
| `%m` | the month, `01` to `12` |
| `%d` | the day of the month, `01` to `31` |
| `%e` | the day of the month, padded with a space, ` 1` to `31` |
| `%j` | the day of the year, `001` to `366` |
| `%H` | the hour, `00` to `23` |
| `%I` | the hour on a twelve-hour clock, `01` to `12` |
| `%M` | the minute, `00` to `59` |
| `%S` | the second, `00` to `60` |
| `%L` | the millisecond, `000` to `999` |
| `%p` | the locale's period, `AM` or `PM` |
| `%a`, `%A` | the locale's short and full weekday name |
| `%b`, `%B` | the locale's short and full month name |
| `%U` | the week of the year, Sunday its first day, `00` to `53` |
| `%w` | the weekday as a number, Sunday `0` |
| `%Z` | the zone's abbreviation, empty for a time with no zone |
| `%z` | the zone's offset from UTC with daylight time, `+hhmm`, empty for a time with no zone |
| `%%` | a `%` |

These are visualize's directives, and **`Macaw.Data.Format.time(format, value)` writes them as visualize's `Visualize.Format.time/2` does**, byte for byte over visualize's cases. It writes every kind of time macaw_data holds ([01 §1.1](01-sources.md#sources-table)): a `DateTime` by its own wall clock and zone, a UTC one and one in any other zone alike; a `NaiveDateTime`, which has no zone; a `Date`, its time of day midnight and no zone; and an integer, the microseconds since the Unix epoch a packed time column's instants are (`Table.Chunk.instants/4`), as a UTC `DateTime`. Any other value, and an integer past a `DateTime`'s range, is the locale's not-a-number. The directives `Calendar.strftime/3` has are written byte for byte as it writes them, given the locale's names, and the rest (`%L`, `%U`, `%w`, `%Z` and `%z`, and `%p`, whose names strftime would upper-case) as visualize writes them.

**A pattern is compiled once, never read per value** (macaw_data#334). When the format is made, the pattern becomes its parts: each run of text one binary, each directive one part, carrying the locale's names it writes. Writing a value walks the parts, so a value's cost is its parts', whatever the length of the text between them; an integer from year 0 to 9999 is read into its UTC fields without building them through `DateTime.from_unix/2`. 1,000 times by `%Y-%m-%d %H:%M` cost 48,007 reductions and 0.40 ms as UTC `DateTime`s and 52,007 and 0.57 ms as integer microseconds, against 89,745 and 0.90 ms, and 127,745 and 1.38 ms, when each value handed its runs to `Calendar.strftime/3`, and 85,745 for `Calendar.strftime/2` alone; by `%H:%M:%S.%L %Z`, 47,110 and 0.51 ms against 134,256 and 1.49 ms; by `%a %e %b %I:%M %p` under another locale's names, 70,494 and 0.65 ms against 184,511 and 1.62 ms (#335; the times of one run).

**The locale names the periods, the days and the months** ([§3](#format-locale)): `periods` (`AM`, `PM`), `days` and `short_days` (from Sunday, as d3's locale lists them), `months` and `short_months`, English's by default.

```test:format-time-conformance
every case of visualize's Format.time/2 tests writes byte for byte what visualize writes: the original and the extended directives, %% and one pass, midnight and noon, a date's zero time and no zone, a naive time's no zone, %U from the first Sunday, an unknown directive and a trailing %, an offset off the hour, and a zone's abbreviation across a daylight-saving change
```

```test:format-time-identical
for generated patterns of every directive, text and stray %, under English and two other locales' names, and generated UTC, zoned, naive, date and integer times from year -9999 to 9999, a compiled pattern writes what Calendar.strftime writes, and an integer what its DateTime writes, to either end of a DateTime's range
```

```test:format-time-cost
1,000 times by %Y-%m-%d %H:%M, as UTC DateTimes and as integer microseconds, each cost at most their budget in reductions, and a pattern's text costs the same whatever its length
```

```test:format-time-kinds
a UTC and a zoned DateTime, a NaiveDateTime, a Date and integer microseconds are written by their own fields, the integer as UTC; any other value and an integer past a DateTime's range are NaN; another locale's names are written; parse_time/2 refuses a term that is no string and options parse/2 refuses, and parse_time!/2 raises them
```

## 6. A field's default {#format-default}

**A field's value is written the same whoever writes it, with no format given** (macaw_data#255). macaw_data knows each field's unit and quantity ([03](03-units.md), [01 §1.2](01-sources.md#sources-schema)), so the format follows from them: a stat tile and an axis tick over one field ask the same function rather than each choosing digits. `Macaw.Data.Format.for_measure(measure, opts)` answers `{:ok, %Macaw.Data.Format.Measure{}}`, data like every format, and `Macaw.Data.Format.measure(format, value)` writes a value by it. The measure is completed and checked by `Macaw.Data.Quantity.resolve/1` ([03 §13](03-units.md#quantities-measure)), so a unit implies its quantity:

| The measure | How a value is written | Examples |
|---|---|---|
| a `:duration` | converted to seconds, in the compound form: the two largest non-zero whole units of `d`, `h`, `m` and `s` from a second up, joined by a space; below a second in `ms`, below a microsecond in `ns`, each to `precision` decimals with the trailing zeros dropped | 5,040 `s` is `1h 24m`, 3,603 `s` `1h 3s`, 0.84 `s` `840ms`, 100 `ns` `100ns` |
| a `:currency` | by its code: grouped, to the code's minor units ([03 §4](03-units.md#units-currency)), 2 for a code with none; the locale's symbol for the code before the amount and after the sign, or the code after the amount and a space for a code the locale has none for | 1,240 `{iso4217:USD}` is `$1,240.00`, `{iso4217:JPY}` `¥1,240`, `{iso4217:BHD}` `1,240.000 BHD`, −9.5 `{iso4217:EUR}` `-€9.50` |
| a `:ratio` | as a percent, its value converted into `%`, to `precision` decimals | 0.914 in `1` and 91.4 in `%` are both `91.40%` |
| a `:count` | rounded to an integer and grouped | 1,240.4 is `1,240` |
| any other quantity | in the member of its unit's family under the system ([03 §11](03-units.md#quantities-families), [§12](03-units.md#quantities-systems)) that its magnitude fills to at least 1, else the smallest; a family of one member is that member; a unit no family holds, or one with no factor (`Cel`), as it is; to `precision` decimals, then the unit's suffix | 1,500,000 `By` is `1.50 MB`, 3,145,728 `By` in `KiBy`'s binary ladder `3.00 MiB`, 1,500 `m` `1.50 km`, 80 `kg` under `:us` `176.37 lb`, 21.5 `Cel` `21.50 °C` |
| a unit and no quantity | to `precision` decimals, then the unit's suffix | 3.5 `rad/s` is `3.50 rad/s` |
| no unit and no quantity | by its notation (below), or to `precision` decimals when one is given and no notation or domain is | `450`, `45,000`, `4.5M`; `1234.50` at precision 2 |

**The suffix** is the unit's symbol ([03 §5](03-units.md#units-symbol)) after a space, directly after the number when it is `%` or `°` or begins with `/`, and nothing when it is empty. **The notation** of a number with no measure is an axis's ([visualize's `Visualize.Format.Auto`](https://github.com/dcoai/visualize)): `:plain` writes a float to at most six decimals, its zeros and a bare point dropped and never `-0`, and an integer as it is; `:grouped` is that grouped in threes; `{:si, e}` is the value over 10ᵉ, plain, then the SI prefix of `e` (`k` to `Y`), zero as `0`; `:si` gives each value its own prefix from a thousand, plain below it. By default each value takes the notation of its own magnitude, plain below 1,000, grouped below a million and `{:si, e}` from there, `e` the exponent of the largest prefix not above it; `domain:` takes the notation of a domain's greatest magnitude for every value, as an axis's ticks share one.

**Options**, each checked: `precision:` the decimals, an integer from 0 to 20, 2 by default (a currency's are its code's minor units unless it is given); `system:` one of `Macaw.Data.Quantity.systems/0`, `:as_posted` by default; `style:` a duration's, `:compound` by default or `:magnitude`, visualize's axis form (the largest of `d`, `h`, `m`, `s` and `ms` the value reaches, a whole count as it is, one whole in the next finer unit as both, `2m30s`, any other to one decimal, `1.5h`, a negative signed `−`); `notation:` and `domain:` (a list of numbers, any other element skipped) a number's with no measure; `locale:` a `Macaw.Data.Format.Locale` (§3); and `format:` a d3 specifier (§2), which **only overrides the number**: the value is written by it in the field's unit and followed by the unit's suffix, except a currency's amount and a ratio under `%` or `p`, which the specifier writes whole (a ratio as a fraction of one, which `%` multiplies). A value that is no number is the locale's not-a-number.

**Faults** are `{[key], reason}`: a measure `resolve/1` refuses is `{[:measure], reason}` and one that is no map `{[:measure], {:type, :measure}}`; a precision out of range `{[:precision], {:type, :precision}}`; a system `{[:system], {:unknown_system, system}}`; a style or a notation `{[key], {:enum, choices}}`; a domain that is no list `{[:domain], {:type, :domain}}`; a specifier `parse/2` refuses `{[:format], reason}`; a locale that is no `Locale` `{[:locale], {:type, :locale}}`; any other key `{[key], :unknown_key}`. `for_measure!/2` raises them.

**A measure's unit is resolved once, never read per value** (macaw_data#459). When the format is made, each conversion it writes values by is resolved with `Macaw.Data.Unit.conversion/2` (a duration's to `s`, a ratio's to `%` and to `1`, and each member of a quantity's family from its unit), and each suffix written; so writing a value applies a conversion with `Macaw.Data.Unit.convert/2` ([03 §6](03-units.md#units-conversion)), chooses a member of the family by the magnitude, and reads no unit code. One value cost 135 reductions for 4.5 `ms` at precision 2, 349 for 1,500,000 `By` and 70 for 42 `%` (2026-11-30, the Elixir path), where reading the codes for every value cost 1,185, 6,386 and 70 once codes were read by `ucum` (0.20.0), and 444, 2,515 and 70 before it.

```test:format-default-cost
one value written by a measure's default in ms, By and % costs at most its budget in reductions, a duration in ms at most the 451 it cost before ucum, measured on the Elixir path
```

**Where this differs from visualize's `Visualize.Quantity.format/3`,** macaw_data#251 chose it: a value is rescaled within its unit's family under every system, `:as_posted` included, as an axis already rescales it, so a tile writes 1,500,000 `By` as `1.50 MB` where visualize's one value is `1500000.00 B`; a ratio in a unit other than `%` is a percent, `91.40%` where visualize writes `0.91`; a negative that rounds to zero loses its sign (§2), `0.00` where visualize writes `-0.00`; a number with no measure and no precision given is written by its notation, as an axis writes it (`1,234.5`), where visualize's one value is `1234.50`; and a value that is no number is `NaN` under every notation, where visualize's notations write it with `to_string/1`. Everything else, the compound and magnitude durations, currency by code, the rounded count, the precision and the suffix, and the axis's notations, is visualize's byte for byte over its cases.

```test:format-default-conformance
visualize's cases write byte for byte what visualize writes: Format.currency/2 by code, Format.duration/1 and its compound form, Format.Auto's plain, grouped, one-prefix and per-value SI notations by magnitude and by domain, and Visualize.Quantity.format/3's examples
```

```test:format-default-measure
a measure's default is its quantity's: a duration compound, a currency by its code and minor units, a ratio a percent from any dimensionless unit, a count rounded and grouped, a quantity with a family rescaled within it under each system, decimal and binary bytes apart, a unit alone to its precision, the suffix rules; a d3 format overrides the number only; a non-number is NaN
```

```test:format-default-faults
for_measure/2 answers each fault at its key: a measure resolve/1 refuses or that is no map, a precision, a system, a style, a notation, a domain, a format, a locale and an unknown key; for_measure!/2 raises them
```
