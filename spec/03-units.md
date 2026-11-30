# 03 — Units and quantities {#units}

<!-- surfex: class orientation -->

**Units and quantities come from one vocabulary,** so nothing translates between two ([01 §1](01-sources.md#sources-data); metresis.md C1). A field's schema names its unit and its quantity from it, and visualize, metresis and Macaw's components all read it. **The vocabulary is macaw_units'** ([macaw_units 01](https://github.com/dcoai/macaw_units/blob/main/spec/01-units.md#units); macaw_data#468, #469, dco-tek/macaw/macaw#478 steps 4 and 5): units as meaning, `Macaw.Units.Unit`, `Macaw.Units.Currency` and `Macaw.Units.Quantity`, specified and tested there. **How a unit and a quantity are presented** (the aliases a person types, a quantity's families, conventions and systems, the label rule) and **the formats a value is written in** are macaw_format's ([macaw_format 02](https://github.com/dcoai/macaw_format/blob/main/spec/02-presentation.md#presentation), [05](05-format.md)). Both moved there from macaw_data with their tests, and macaw_data depends on macaw_units and not on macaw_format ([00 §3](00-overview.md#data-dependencies)): nothing here presents a value.

The sections below keep their headings and anchors so every link into them still resolves; each points to where its section now lives. What stays here is macaw_data's use of the vocabulary: a schema checks a field's unit and quantity by it ([01 §1.6](01-sources.md#sources-schema-measure)), a combined source converts a later part's numbers by it (§6), and the telemetry source maps a `Telemetry.Metrics` unit to one of its codes (§7). A fault a schema gives for a unit or a quantity is worded as it was before the move: a unit's reason by `Macaw.Units.Unit.format_error/1`, the same words, and a quantity not in the list naming `Macaw.Units.Quantity.all/0`.

## 1. Units are UCUM codes {#units-codes}

<!-- surfex: class orientation -->

A unit is named by its UCUM code, read by the `ucum` library under macaw_units' layer, `Macaw.Units.Unit` ([macaw_units 01 §1](https://github.com/dcoai/macaw_units/blob/main/spec/01-units.md#units-codes)). A schema's `unit` is a code `Macaw.Units.Unit.parse/1` reads, else `{:unit, code, reason}` with its reason ([01 §1.6](01-sources.md#sources-schema-measure)).

## 2. Dimension, factor and kind {#units-dimension}

<!-- surfex: class orientation -->

A code's dimension, factor and kind are `Macaw.Units.Unit`'s ([macaw_units 01 §2](https://github.com/dcoai/macaw_units/blob/main/spec/01-units.md#units-dimension)).

## 3. Aliases {#units-aliases}

<!-- surfex: class orientation -->

The symbols a person types (`°C`, `KB`, `ft`) are presentation, read as codes by `Macaw.Format.Alias.parse/1`, which was `Macaw.Data.Unit`'s `parse_alias/1` ([macaw_format 02 §1](https://github.com/dcoai/macaw_format/blob/main/spec/02-presentation.md#units-aliases)). A schema takes codes only, so a source reads a typed symbol with it first.

## 4. Currency, an extension beyond UCUM {#units-currency}

<!-- surfex: class orientation -->

The ISO 4217 currency extension, `{iso4217:XXX}`, one dimension per code, is macaw_units' (`Macaw.Units.Currency`, [macaw_units 01 §3](https://github.com/dcoai/macaw_units/blob/main/spec/01-units.md#units-currency)).

## 5. The display symbol {#units-symbol}

<!-- surfex: class orientation -->

A code's display symbol, `Macaw.Units.Unit.symbol/2`, is macaw_units' ([macaw_units 01 §4](https://github.com/dcoai/macaw_units/blob/main/spec/01-units.md#units-symbol)).

## 6. Conversion {#units-conversion}

Conversion, exact, and a conversion resolved once for many values, `Macaw.Units.Unit.conversion/2`, `convert/3` and `convert/2`, are macaw_units' ([macaw_units 01 §5](https://github.com/dcoai/macaw_units/blob/main/spec/01-units.md#units-conversion)). A schema's compatibility asks `conversion/2` whether a field's units convert ([01 §1.9](01-sources.md#sources-schema-compatibility)).

**Where one pair of codes converts many values, a reader here resolves the pair once and applies it to each:** `Macaw.Data.Source.Combined` converts a later part's column ([01 §10.2](01-sources.md#sources-combined)) by one resolution, `conversion/2`, applied by `convert/2` (`Ucum.convert/2`), however many rows it holds, and a value past a float's range is `{:out_of_range, value, from, to}`, never a raise (macaw_data#452).

```test:units-convert-resolved
a combined source's column converts by one resolution however many rows it has
```

## 7. `Telemetry.Metrics` units {#units-telemetry}

The unit atom a `Telemetry.Metrics` definition carries maps to a code by `Macaw.Data.Source.Telemetry.unit/1`, which was `Macaw.Data.Unit`'s `from_telemetry/1` until units moved to macaw_units (macaw_data#469). The table and the function that reads it live beside the telemetry source, their only reader, and are stated in [01 §10.3.1](01-sources.md#sources-telemetry-units), with their test; each code it answers is one `Macaw.Units.Unit` reads (§1). metresis's units are held to the vocabulary by macaw_units' parity table ([macaw_units 01 §5](https://github.com/dcoai/macaw_units/blob/main/spec/01-units.md#units-conversion)).

## 8. A fixed list of quantities {#quantities}

<!-- surfex: class orientation -->

The fixed list of quantities, `Macaw.Units.Quantity.all/0`, with each one's base unit, dimension, kind, bounds and additivity, is macaw_units' ([macaw_units 01 §6](https://github.com/dcoai/macaw_units/blob/main/spec/01-units.md#quantities)). A schema's `quantity` is one of them, else `{:unknown_quantity, quantity}` ([01 §1.6](01-sources.md#sources-schema-measure)).

## 9. Kind and bounds {#quantities-kind}

<!-- surfex: class orientation -->

A quantity's kind and bounds are macaw_units' ([macaw_units 01 §7](https://github.com/dcoai/macaw_units/blob/main/spec/01-units.md#quantities-kind)).

## 10. Additivity {#quantities-additivity}

<!-- surfex: class orientation -->

A quantity's additivity, across and over time and refined by a field's `metric_kind`, is macaw_units' ([macaw_units 01 §8](https://github.com/dcoai/macaw_units/blob/main/spec/01-units.md#quantities-additivity)).

## 11. Families and conventions {#quantities-families}

<!-- surfex: class orientation -->

A quantity's families and conventions are presentation, macaw_format's (`Macaw.Format.Quantity`, [macaw_format 02 §2](https://github.com/dcoai/macaw_format/blob/main/spec/02-presentation.md#quantities-families)).

## 12. Unit systems {#quantities-systems}

<!-- surfex: class orientation -->

Unit systems are a display preference, macaw_format's ([macaw_format 02 §3](https://github.com/dcoai/macaw_format/blob/main/spec/02-presentation.md#quantities-systems)).

## 13. The measure {#quantities-measure}

<!-- surfex: class orientation -->

A measure, `%{unit: code | nil, quantity: quantity | nil}`, is completed and checked by macaw_units' `Macaw.Units.Quantity.resolve/1`, and presented by macaw_format ([macaw_format 02 §4](https://github.com/dcoai/macaw_format/blob/main/spec/02-presentation.md#quantities-measure)). A schema's field giving both a unit and a quantity, each good, is checked by `resolve/1`: a unit not of its quantity's dimension is `{:quantity, quantity, code}` at `[name, :quantity]` ([01 §1.6](01-sources.md#sources-schema-measure)).

## 14. The label rule {#quantities-label}

<!-- surfex: class orientation -->

The label rule, `Macaw.Format.Quantity.label/1`, which was `Macaw.Data.Quantity`'s `label/1`, is macaw_format's ([macaw_format 02 §5](https://github.com/dcoai/macaw_format/blob/main/spec/02-presentation.md#quantities-label)).
