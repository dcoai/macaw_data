defmodule Macaw.Data.Table.Apply.Laid do
  @moduledoc false
  # The chunks an apply lays, by place (macaw_data#407): the table's whole views held as a
  # tuple, so the chunk at place `k` is read, written, laid before or dropped by the
  # runtime's tuple operations (`elem/2`, `put_elem/3`, `:erlang.insert_element/3`,
  # `:erlang.delete_element/2`), never by a walk of the chunk list; and the places written,
  # so finishing visits only them. A change that touches k chunks of n costs k such
  # operations and, to find them, a bisection of the places, not a pass over the n.
  #
  # `at` is the places written, or `:all` where the table came with views to make whole or
  # with chunks no id names alone (a table of no origin, whose chunks are named by their
  # digests): finishing then visits every chunk, as it always did. `size` is the rows the
  # views hold, kept in step with each write; `nil` where it is not known, when the views
  # count it as `Reshape` always did.

  alias Macaw.Data.Table
  alias Macaw.Data.Table.Chunk

  @enforce_keys [:views, :size, :at]
  defstruct [:views, :size, :at]

  @type t :: %__MODULE__{
          views: tuple(),
          size: non_neg_integer() | nil,
          at: %{non_neg_integer() => true} | :all
        }

  # Whole views, `{chunk, 0, size}` each, with rows, and the rows `size` they hold: the
  # places written are kept.
  @spec new(tuple(), non_neg_integer()) :: t()
  def new(views, size), do: %__MODULE__{views: views, size: size, at: %{}}

  # Chunks laid as a list, every one whole: the places written are every place.
  @spec of_chunks([Chunk.t()]) :: t()
  def of_chunks(chunks),
    do: %__MODULE__{views: List.to_tuple(Enum.map(chunks, &view/1)), size: nil, at: :all}

  @spec count(t()) :: non_neg_integer()
  def count(%__MODULE__{views: views}), do: tuple_size(views)

  @spec chunk(t(), non_neg_integer()) :: Chunk.t()
  def chunk(%__MODULE__{views: views}, k), do: elem(elem(views, k), 0)

  # The last chunk, `nil` for none.
  @spec last(t()) :: Chunk.t() | nil
  def last(%__MODULE__{views: {}}), do: nil
  def last(%__MODULE__{views: views}), do: elem(elem(views, tuple_size(views) - 1), 0)

  # Every chunk, in order: a pass over them all, for a change that reads every chunk.
  @spec chunks(t()) :: [Chunk.t()]
  def chunks(%__MODULE__{views: views}),
    do: for({chunk, _first, _n} <- Tuple.to_list(views), do: chunk)

  # `chunk` written at place `k`.
  @spec put(t(), non_neg_integer(), Chunk.t()) :: t()
  def put(%__MODULE__{views: views} = laid, k, chunk) do
    {_held, _first, n} = elem(views, k)

    %{
      laid
      | views: put_elem(views, k, view(chunk)),
        size: grown(laid.size, n, Chunk.size(chunk)),
        at: written(laid.at, k)
    }
  end

  # `chunk` laid after the last.
  @spec append(t(), Chunk.t()) :: t()
  def append(%__MODULE__{views: views} = laid, chunk) do
    %{
      laid
      | views: :erlang.append_element(views, view(chunk)),
        size: grown(laid.size, 0, Chunk.size(chunk)),
        at: written(laid.at, tuple_size(views))
    }
  end

  # New chunks, each `{p, chunk}` laid before the chunk at place `p` (`p` the count for
  # after the last), the places ascending and those at one place in the order given; and
  # where a held place `k` moves to, up by the new chunks laid at or before it. The j-th
  # new chunk lands at `p + j`: every one before it was laid at or before its place.
  @spec insert(t(), [{non_neg_integer(), Chunk.t()}]) ::
          {t(), (non_neg_integer() -> non_neg_integer())}
  def insert(laid, []), do: {laid, & &1}

  def insert(%__MODULE__{} = laid, placed) do
    places = List.to_tuple(Enum.map(placed, &elem(&1, 0)))
    moved = &moved_up(&1, places)
    shifted = shift(laid, moved)

    {laid, _j} =
      Enum.reduce(placed, {shifted, 0}, fn {p, chunk}, {laid, j} ->
        at = p + j

        {%{
           laid
           | views: :erlang.insert_element(at + 1, laid.views, view(chunk)),
             size: grown(laid.size, 0, Chunk.size(chunk)),
             at: written(laid.at, at)
         }, j + 1}
      end)

    {laid, moved}
  end

  # The chunks at the places `gone` (ascending) dropped, and where a place left moves to,
  # down by the places dropped before it.
  @spec drop(t(), [non_neg_integer()]) :: {t(), (non_neg_integer() -> non_neg_integer())}
  def drop(laid, []), do: {laid, & &1}

  def drop(%__MODULE__{} = laid, gone) do
    places = List.to_tuple(gone)

    laid =
      gone
      |> Enum.reverse()
      |> Enum.reduce(laid, fn k, laid ->
        {_chunk, _first, n} = elem(laid.views, k)
        %{laid | views: :erlang.delete_element(k + 1, laid.views), size: grown(laid.size, n, 0)}
      end)

    left = fn k -> k - before(places, k, 0, tuple_size(places)) end

    at =
      if laid.at == :all,
        do: :all,
        else: for({k, true} <- laid.at, not gone?(places, k), into: %{}, do: {left.(k), true})

    {%{laid | at: at}, left}
  end

  # The first place in [lo, hi) whose chunk `pred` holds for, `hi` when none does: `pred`
  # is false for every chunk before some place and true from it on.
  @spec first(t(), (Chunk.t() -> boolean()), non_neg_integer(), non_neg_integer()) ::
          non_neg_integer()
  def first(_laid, _pred, lo, lo), do: lo

  def first(laid, pred, lo, hi) do
    mid = div(lo + hi, 2)

    if pred.(chunk(laid, mid)),
      do: first(laid, pred, lo, mid),
      else: first(laid, pred, mid + 1, hi)
  end

  # The places written, ascending, or `:all`.
  @spec written(t()) :: [non_neg_integer()] | :all
  def written(%__MODULE__{at: :all}), do: :all
  def written(%__MODULE__{at: at}), do: at |> Map.keys() |> Enum.sort()

  # The views the table holds after the change, each chunk left with rows, and their
  # rows: where only some places were written, those alone are read, an empty one
  # dropped; else every chunk, as `Reshape` laid them before macaw_data#407.
  @spec views(t()) :: {[Table.view()], non_neg_integer() | nil}
  def views(%__MODULE__{at: :all, views: views}) do
    views =
      for {chunk, _first, _n} <- Tuple.to_list(views), Chunk.size(chunk) != 0, do: view(chunk)

    counts = Enum.map(views, &elem(&1, 2))
    {views, if(nil in counts, do: nil, else: Enum.sum(counts))}
  end

  def views(%__MODULE__{} = laid) do
    empty = for k <- written(laid), Chunk.size(chunk(laid, k)) == 0, do: k
    {laid, _left} = drop(laid, empty)
    views = Tuple.to_list(laid.views)

    # A chunk written whose size is not known (a cold one's delta read in) leaves the
    # count to the views, as every chunk's is.
    case laid.size do
      nil ->
        {views,
         views |> Enum.map(&elem(&1, 2)) |> then(&if(nil in &1, do: nil, else: Enum.sum(&1)))}

      size ->
        {views, size}
    end
  end

  defp view(chunk), do: {chunk, 0, Chunk.size(chunk)}

  defp grown(size, was, now) when is_integer(size) and is_integer(was) and is_integer(now),
    do: size - was + now

  defp grown(_size, _was, _now), do: nil

  defp written(:all, _k), do: :all
  defp written(at, k), do: Map.put(at, k, true)

  defp shift(%__MODULE__{at: :all} = laid, _moved), do: laid

  defp shift(%__MODULE__{at: at} = laid, moved),
    do: %{laid | at: Map.new(at, fn {k, true} -> {moved.(k), true} end)}

  # `k` moved up by the new chunks laid at or before it: the places, ascending, before the
  # first after `k`.
  defp moved_up(k, places), do: k + after_(places, k, 0, tuple_size(places))

  defp after_(_places, _k, lo, lo), do: lo

  defp after_(places, k, lo, hi) do
    mid = div(lo + hi, 2)
    if elem(places, mid) > k, do: after_(places, k, lo, mid), else: after_(places, k, mid + 1, hi)
  end

  # How many of the places, ascending, are before `k`.
  defp before(_places, _k, lo, lo), do: lo

  defp before(places, k, lo, hi) do
    mid = div(lo + hi, 2)

    if elem(places, mid) >= k,
      do: before(places, k, lo, mid),
      else: before(places, k, mid + 1, hi)
  end

  defp gone?(places, k) do
    i = before(places, k, 0, tuple_size(places))
    i < tuple_size(places) and elem(places, i) == k
  end
end
