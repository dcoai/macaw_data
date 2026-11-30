# 05 — Formats {#format}

<!-- surfex: class orientation -->

A unit and a quantity say what a number is ([03](03-units.md)); a **format** says how it is written for a person. **Formats are macaw_format's** ([macaw_format 01](https://github.com/dcoai/macaw_format/blob/main/spec/01-format.md#format); macaw_data#468, #469, dco-tek/macaw/macaw#478 step 5): `Macaw.Data.Format` and its `Locale`, `Number`, `Measure` and `Time` moved there with their tests as `Macaw.Format` and `Macaw.Format.*`, specified and tested there. macaw_data writes no value for a person and does not depend on macaw_format ([00 §3](00-overview.md#data-dependencies)). The sections below keep their headings and anchors so every link into them still resolves; each points to where its section now lives.

## 1. A format is data {#format-data}

<!-- surfex: class orientation -->

A format is data, parsed once from its specifier by `Macaw.Format.parse/2` ([macaw_format 01 §1](https://github.com/dcoai/macaw_format/blob/main/spec/01-format.md#format-data)).

## 2. The notation {#format-notation}

<!-- surfex: class orientation -->

The number notation, d3-format's, is `Macaw.Format`'s ([macaw_format 01 §2](https://github.com/dcoai/macaw_format/blob/main/spec/01-format.md#format-notation)).

## 3. The locale {#format-locale}

<!-- surfex: class orientation -->

The locale a format writes in, `Macaw.Format.Locale`, is macaw_format's ([macaw_format 01 §3](https://github.com/dcoai/macaw_format/blob/main/spec/01-format.md#format-locale)).

## 4. Cost {#format-cost}

<!-- surfex: class orientation -->

What writing a value costs, and the budgets that hold it, are macaw_format's ([macaw_format 01 §4](https://github.com/dcoai/macaw_format/blob/main/spec/01-format.md#format-cost)).

## 5. Times {#format-time}

<!-- surfex: class orientation -->

A time's format, `Macaw.Format.parse_time/2`, is `Macaw.Format.Time`'s ([macaw_format 01 §5](https://github.com/dcoai/macaw_format/blob/main/spec/01-format.md#format-time)).

## 6. A field's default {#format-default}

<!-- surfex: class orientation -->

A field's default format, `Macaw.Format.for_measure/2` from its unit and quantity, is macaw_format's ([macaw_format 01 §6](https://github.com/dcoai/macaw_format/blob/main/spec/01-format.md#format-default)).
