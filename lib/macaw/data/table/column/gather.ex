defmodule Macaw.Data.Table.Column.Gather do
  @moduledoc false
  # One column's rows picked across the views of a table, as one column of the same form,
  # nothing decoded (spec/04 §1.4, macaw_data#326): the column a global step's output
  # holds (`Macaw.Data.Operations.Step.gather/5`). Each source is a view's storage as read,
  # whole, and the view's first slot, `{storage, first, count}`; each pick is `{view, row}`,
  # the row counted from its view's first slot, in output order, repeats allowed.
  #
  # Every buffer is built by one walk over the picks, appending to a binary the walk owns,
  # so the words it allocates are a few a view and none a pick:
  #
  # - a fixed-width buffer copies a run of consecutive picks of one view as one
  #   `binary_part/3` slice, and a pick alone as its bytes;
  # - a bitmap (a validity, a bool's values, an integral's or a category's side bits) is
  #   read a bit a pick and packed a byte at a time, least significant bit first; bits all
  #   set in every view give a bitmap of ones, read from nothing;
  # - text and binary columns copy each pick's bytes, a run's as one slice, and write their
  #   offsets again from 0;
  # - dictionary, terms and zoned columns keep their codes where every view has the same
  #   dictionary, terms or zones, and otherwise move each code to its place among every
  #   view's, in first-appearance order (`Column.Concat`, `Column.Terms`); a slot holding no
  #   string, term or zone keeps code 0;
  # - a union's picked slots are copied into children of their own, so its offsets count
  #   from 0 in each, as packing its values numbers them;
  # - a point column is its coordinates', each a number column gathered so.
  #
  # Views of different forms, or the list form, are `:general`: a caller reads that
  # column's values, as `Column.Concat` answers for them.

  import Bitwise

  alias Macaw.Data.Table.Bitmap
  alias Macaw.Data.Table.Column.{Concat, Terms}

  @typep source :: {tuple(), non_neg_integer(), non_neg_integer()}

  @doc false
  @spec across(tuple(), [{non_neg_integer(), non_neg_integer()}]) :: {:ok, tuple()} | :general
  def across(sources, picks) when is_tuple(sources) and tuple_size(sources) > 0 do
    case sources |> Tuple.to_list() |> Enum.uniq_by(fn {storage, _f, _n} -> shape(storage) end) do
      [{storage, _first, _count}] -> gathered(shape(storage), sources, picks)
      _shapes -> :general
    end
  end

  def across(_sources, _picks), do: :general

  defp shape({form, _data, _validity}) when form in [:int64, :float64, :date, :bool], do: form
  defp shape({:integral, _data, _validity, _integral}), do: :integral
  defp shape({:union, _types, _offsets, _ints, _floats}), do: :union
  defp shape({form, _us, _validity, _precision}) when form in [:utc, :naive], do: form
  defp shape({:zoned, _us, _validity, _precision, _zones, _codes}), do: :zoned

  defp shape({form, _offsets, data, _validity}) when form in [:text, :binary] and is_binary(data),
    do: form

  defp shape({:dictionary, _codes, _validity, _dictionary, _booleans}), do: :dictionary
  defp shape({:point, _xs, _ys, _validity}), do: :point
  defp shape({:terms, _codes, _validity, _terms}), do: :terms
  defp shape(_column), do: :general

  defp gathered(:general, _sources, _picks), do: :general

  defp gathered(form, sources, picks) when form in [:int64, :float64, :date] do
    width = if form == :date, do: 4, else: 8
    {:ok, {form, fixed(sources, picks, width, 1), bits(sources, picks, 2)}}
  end

  defp gathered(:bool, sources, picks),
    do: {:ok, {:bool, bits(sources, picks, 1), bits(sources, picks, 2)}}

  defp gathered(:integral, sources, picks),
    do:
      {:ok,
       {:integral, fixed(sources, picks, 8, 1), bits(sources, picks, 2), bits(sources, picks, 3)}}

  defp gathered(form, sources, picks) when form in [:utc, :naive],
    do:
      {:ok,
       {form, fixed(sources, picks, 8, 1), bits(sources, picks, 2), precision(sources, picks, 3)}}

  defp gathered(:zoned, sources, picks) do
    {codes, zones} = coded(sources, picks, 5, 4, &zone_moves/1)

    {:ok,
     {:zoned, fixed(sources, picks, 8, 1), bits(sources, picks, 2), precision(sources, picks, 3),
      zones, codes}}
  end

  defp gathered(form, sources, picks) when form in [:text, :binary] do
    {offsets, data} = strings(sources, picks)
    {:ok, {form, offsets, data, bits(sources, picks, 3)}}
  end

  defp gathered(:dictionary, sources, picks) do
    {codes, dictionary} = coded(sources, picks, 1, 3, &Concat.dictionary_moves/1)
    {:ok, {:dictionary, codes, bits(sources, picks, 2), dictionary, booleans(sources, picks)}}
  end

  defp gathered(:terms, sources, picks) do
    {codes, terms} = coded(sources, picks, 1, 3, &Terms.moves/1)
    {:ok, {:terms, codes, bits(sources, picks, 2), terms}}
  end

  defp gathered(:point, sources, picks) do
    child = fn at -> map(sources, fn {point, first, n} -> {elem(point, at), first, n} end) end

    with {:ok, xs} <- across(child.(1), picks),
         {:ok, ys} <- across(child.(2), picks) do
      {:ok, {:point, xs, ys, bits(sources, picks, 3)}}
    end
  end

  defp gathered(:union, sources, picks) do
    types = map(sources, &elem(elem(&1, 0), 1))
    offsets = map(sources, &elem(elem(&1, 0), 2))
    ints = map(sources, &elem(elem(elem(&1, 0), 3), 0))
    valid = map(sources, &elem(elem(elem(&1, 0), 3), 1))
    floats = map(sources, &elem(elem(&1, 0), 4))
    at = firsts(sources)
    bufs = {types, offsets, ints, valid, floats, at}
    {t, o, i, v, f} = union(picks, bufs, 0, 0, <<>>, <<>>, <<>>, 0, 0, <<>>, <<>>)
    {:ok, {:union, t, o, {i, v}, f}}
  end

  # -- fixed-width slots ------------------------------------------------------------------

  # The `width`-byte slots of buffer `at` of each source at the picks: a run of
  # consecutive picks of one view copied as one slice, a pick alone as its bytes.
  defp fixed(sources, picks, width, at),
    do: slots(picks, map(sources, &elem(elem(&1, 0), at)), firsts(sources), width)

  defp slots([], _bufs, _firsts, _width), do: <<>>

  defp slots([{v, i} | rest], bufs, firsts, width),
    do: slots(rest, bufs, firsts, width, v, i, 1, <<>>)

  defp slots([{v, i} | rest], bufs, firsts, width, v, s, n, acc) when i == s + n,
    do: slots(rest, bufs, firsts, width, v, s, n + 1, acc)

  defp slots([{w, i} | rest], bufs, firsts, width, v, s, n, acc),
    do: slots(rest, bufs, firsts, width, w, i, 1, run(acc, bufs, firsts, width, v, s, n))

  defp slots([], bufs, firsts, width, v, s, n, acc), do: run(acc, bufs, firsts, width, v, s, n)

  defp run(acc, bufs, firsts, width, v, s, 1),
    do: slot(acc, elem(bufs, v), (elem(firsts, v) + s) * width, width)

  defp run(acc, bufs, firsts, width, v, s, n),
    do:
      <<acc::binary,
        binary_part(elem(bufs, v), (elem(firsts, v) + s) * width, n * width)::binary>>

  # One slot's bytes appended, each read as a byte: a slice's reference would be a term a
  # pick.
  defp slot(acc, d, o, 8),
    do:
      <<acc::binary, :binary.at(d, o), :binary.at(d, o + 1), :binary.at(d, o + 2),
        :binary.at(d, o + 3), :binary.at(d, o + 4), :binary.at(d, o + 5), :binary.at(d, o + 6),
        :binary.at(d, o + 7)>>

  defp slot(acc, d, o, 4),
    do:
      <<acc::binary, :binary.at(d, o), :binary.at(d, o + 1), :binary.at(d, o + 2),
        :binary.at(d, o + 3)>>

  defp slot(acc, d, o, 1), do: <<acc::binary, :binary.at(d, o)>>

  # A time's precision: the one every source shares, else a byte a pick, a source of one
  # precision read as a buffer of it.
  defp precision(sources, picks, at) do
    case sources |> Tuple.to_list() |> Enum.map(&elem(elem(&1, 0), at)) |> Enum.uniq() do
      [p] when is_integer(p) ->
        p

      _several ->
        bufs =
          map(sources, fn {storage, first, n} ->
            case elem(storage, at) do
              p when is_integer(p) -> :binary.copy(<<p>>, first + n)
              bytes -> bytes
            end
          end)

        slots(picks, bufs, firsts(sources), 1)
    end
  end

  # -- bitmaps ----------------------------------------------------------------------------

  # The bits of bitmap `at` of each source at the picks, packed least significant bit
  # first; ones where every source's bits over its view are set.
  defp bits(sources, picks, at) do
    maps = map(sources, &elem(elem(&1, 0), at))
    bitmap(picks, maps, sources)
  end

  defp bitmap(picks, maps, sources) do
    full? =
      sources
      |> Tuple.to_list()
      |> Enum.with_index()
      |> Enum.all?(fn {{_storage, first, n}, v} ->
        map = elem(maps, v)
        map != nil and Bitmap.count(map, first, n) == n
      end)

    if full?,
      do: Bitmap.ones(length(picks)),
      else: packed_bits(picks, maps, firsts(sources), 0, 0, <<>>)
  end

  defp packed_bits([{v, i} | rest], maps, firsts, byte, k, acc) do
    byte = byte ||| bit(elem(maps, v), elem(firsts, v) + i) <<< k

    if k == 7,
      do: packed_bits(rest, maps, firsts, 0, 0, <<acc::binary, byte>>),
      else: packed_bits(rest, maps, firsts, byte, k + 1, acc)
  end

  defp packed_bits([], _maps, _firsts, _byte, 0, acc), do: acc
  defp packed_bits([], _maps, _firsts, byte, _k, acc), do: <<acc::binary, byte>>

  # A bitmap's bit, 0 for a bitmap a source does not keep (a category with no booleans).
  defp bit(nil, _s), do: 0
  defp bit(map, s), do: :binary.at(map, s >>> 3) >>> (s &&& 7) &&& 1

  # A category's side bitmaps of booleans: `nil` when no source keeps them, else each
  # gathered, a source without them read as holding none.
  defp booleans(sources, picks) do
    sides = map(sources, &elem(elem(&1, 0), 4))

    if Enum.all?(Tuple.to_list(sides), &is_nil/1) do
      nil
    else
      kinds = map(sides, &if(&1, do: elem(&1, 0)))
      values = map(sides, &if(&1, do: elem(&1, 1)))
      {bitmap(picks, kinds, sources), bitmap(picks, values, sources)}
    end
  end

  # -- codes ------------------------------------------------------------------------------

  # The int32 codes of buffer `at` and the table they point into, buffer `table` of each
  # source: the codes copied where every source has the same table, else each moved to its
  # place in the tables merged by `moves` (`{[moved], table}`, a tuple of places per
  # source), a slot holding no value keeping code 0.
  defp coded(sources, picks, at, table, moves) do
    tables = for {storage, _first, _n} <- Tuple.to_list(sources), do: elem(storage, table)

    case Enum.uniq(tables) do
      [one] ->
        {fixed(sources, picks, 4, at), one}

      _several ->
        {moved, merged} = moves.(tables)
        codes = map(sources, &elem(elem(&1, 0), at))
        valid = map(sources, &elem(elem(&1, 0), 2))
        kinds = map(sources, &kinds/1)
        args = {codes, List.to_tuple(moved), valid, kinds, firsts(sources)}
        {remapped(picks, args, <<>>), merged}
    end
  end

  # The bitmap of slots holding no string: a category's booleans.
  defp kinds({{:dictionary, _codes, _validity, _dictionary, {kinds, _values}}, _f, _n}),
    do: kinds

  defp kinds(_source), do: nil

  defp remapped([], _args, acc), do: acc

  defp remapped([{v, i} | rest], {codes, moved, valid, kinds, firsts} = args, acc) do
    s = elem(firsts, v) + i

    code =
      if bit(elem(valid, v), s) == 1 and bit(elem(kinds, v), s) == 0,
        do: elem(elem(moved, v), int32(elem(codes, v), s * 4)),
        else: 0

    remapped(rest, args, <<acc::binary, code::little-32>>)
  end

  # Every source's zones in one tuple, first appearance first, and each source's moves.
  defp zone_moves(tables) do
    {places, zones} =
      tables
      |> Enum.flat_map(&Tuple.to_list/1)
      |> Enum.reduce({%{}, []}, fn zone, {places, zones} ->
        if is_map_key(places, zone),
          do: {places, zones},
          else: {Map.put(places, zone, map_size(places)), [zone | zones]}
      end)

    moved = for t <- tables, do: t |> Tuple.to_list() |> Enum.map(&places[&1]) |> List.to_tuple()
    {moved, zones |> Enum.reverse() |> List.to_tuple()}
  end

  # A little-endian signed int32 at byte `o`, read a byte at a time.
  defp int32(d, o) do
    x =
      :binary.at(d, o) ||| :binary.at(d, o + 1) <<< 8 ||| :binary.at(d, o + 2) <<< 16 |||
        :binary.at(d, o + 3) <<< 24

    if x > 0x7FFFFFFF, do: x - 0x100000000, else: x
  end

  # -- strings ----------------------------------------------------------------------------

  # A text or binary column's offsets and data at the picks: each pick's bytes appended,
  # those of picks lying end to end in one view as one slice, and the offsets written
  # again from 0.
  defp strings(sources, picks) do
    offsets = map(sources, &elem(elem(&1, 0), 1))
    data = map(sources, &elem(elem(&1, 0), 2))

    strings(picks, {offsets, data, firsts(sources)}, 0, nil, 0, 0, <<0::32>>, <<>>)
  end

  # `p` is the view of the pending slice `from..to`, `nil` for none.
  defp strings([{v, i} | rest], {offsets, data, firsts} = bufs, at, p, from, to, os, ds) do
    s = elem(firsts, v) + i
    o = elem(offsets, v)
    a = int32(o, s * 4)
    b = int32(o, s * 4 + 4)
    at = at + b - a
    os = <<os::binary, at::little-32>>

    cond do
      p == v and a == to ->
        strings(rest, bufs, at, p, from, b, os, ds)

      p == nil ->
        strings(rest, bufs, at, v, a, b, os, ds)

      true ->
        ds = slice(ds, elem(data, p), from, to)
        strings(rest, bufs, at, v, a, b, os, ds)
    end
  end

  defp strings([], _bufs, _at, nil, _from, _to, os, ds), do: {os, ds}

  defp strings([], {_offsets, data, _firsts}, _at, p, from, to, os, ds),
    do: {os, slice(ds, elem(data, p), from, to)}

  defp slice(ds, _data, from, from), do: ds
  defp slice(ds, data, from, to), do: <<ds::binary, binary_part(data, from, to - from)::binary>>

  # -- unions -----------------------------------------------------------------------------

  # A union's picked slots into children of their own: each pick's type id, its offset
  # into its child counted from 0, and its child's slot (an int64's validity bit with it).
  defp union([], _bufs, _ni, _nf, t, o, i, _byte, 0, v, f), do: {t, o, i, v, f}

  defp union([], _bufs, _ni, _nf, t, o, i, byte, _k, v, f),
    do: {t, o, i, <<v::binary, byte>>, f}

  defp union(
         [{w, r} | rest],
         {types, offsets, ints, valid, floats, firsts} = bufs,
         ni,
         nf,
         t,
         o,
         i,
         byte,
         k,
         v,
         f
       ) do
    s = elem(firsts, w) + r
    at = int32(elem(offsets, w), s * 4)

    case :binary.at(elem(types, w), s) do
      0 ->
        byte = byte ||| bit(elem(valid, w), at) <<< k
        i = slot(i, elem(ints, w), at * 8, 8)
        o = <<o::binary, ni::little-32>>

        if k == 7,
          do: union(rest, bufs, ni + 1, nf, <<t::binary, 0>>, o, i, 0, 0, <<v::binary, byte>>, f),
          else: union(rest, bufs, ni + 1, nf, <<t::binary, 0>>, o, i, byte, k + 1, v, f)

      1 ->
        f = slot(f, elem(floats, w), at * 8, 8)
        o = <<o::binary, nf::little-32>>
        union(rest, bufs, ni, nf + 1, <<t::binary, 1>>, o, i, byte, k, v, f)
    end
  end

  # -- sources ----------------------------------------------------------------------------

  @spec firsts(tuple()) :: tuple()
  defp firsts(sources), do: map(sources, fn {_storage, first, _n} -> first end)

  @spec map(tuple(), (source() | term() -> term())) :: tuple()
  defp map(tuple, fun), do: tuple |> Tuple.to_list() |> Enum.map(fun) |> List.to_tuple()
end
