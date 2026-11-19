defmodule Macaw.Data.Source.Manager.Answer do
  @moduledoc false
  # A source manager's reads as changes (spec/01 §6.4.4): an answer as a range replacement
  # of exactly the slots its read covered, and an increment cut to a range of slots, for
  # an answer the stream passed. Pure functions of the slot axis and the schema.

  alias Macaw.Data.{Delivery, Schema, Table, Window}
  alias Macaw.Data.Source.Subscriptions

  @doc false
  # An answer as a range replacement of the slots `range`: its rows in them, the rest
  # dropped. Its `complete_until` kept unless behind `held`, the claim held, which a late
  # answer's may be.
  @spec change(Subscriptions.t(), Schema.t(), Subscriptions.range(), Delivery.t(), term()) ::
          {:ok, Delivery.t()} | {:error, term()}
  def change(axis, schema, range, %Delivery{} = d, held) do
    with {:ok, rows} <- Delivery.named_rows(d) do
      {from, to} = bounds(axis, range)

      Delivery.new([],
        schema: d.schema,
        served: [
          resolution: d.served.resolution,
          stale: d.served.stale,
          note: d.served.note,
          complete_until: claim(d.served.complete_until, held)
        ],
        replace: [
          %{
            from: from,
            to: to,
            identities: nil,
            rows: Enum.filter(rows, &in_range?(axis, schema, &1, range))
          }
        ]
      )
    end
  end

  @doc false
  # An increment cut to the slots `range`: its rows and retractions in them, its
  # replacements narrowed to them, no claim.
  @spec clipped(Subscriptions.t(), Schema.t(), Delivery.t(), Subscriptions.range()) ::
          {:ok, Delivery.t()} | {:error, term()}
  def clipped(axis, schema, %Delivery{} = d, range) do
    {s, e} = bounds(axis, range)
    inside? = &in_range?(axis, schema, &1, range)

    with {:ok, rows} <- Delivery.named_rows(d) do
      replace =
        for r <- d.replace,
            from <- [Window.latest(r.from, s)],
            to <- [Window.earliest(r.to, e)],
            not (from != nil and to != nil and Window.compare(from, to) != :lt),
            do: %{r | from: from, to: to, rows: Enum.filter(r.rows, inside?)}

      Delivery.new(Enum.filter(rows, inside?),
        schema: d.schema,
        served: [resolution: d.served.resolution, stale: d.served.stale, note: d.served.note],
        retracted: Enum.filter(d.retracted, inside?),
        replace: replace
      )
    end
  end

  @doc false
  # Where a range of slots starts and ends on the window field, `nil` for unbounded.
  @spec bounds(Subscriptions.t(), Subscriptions.range()) :: {term(), term()}
  def bounds(axis, {lo, hi}), do: {Subscriptions.start(axis, lo), Subscriptions.start(axis, hi)}

  @doc false
  # Whether a row lies in a range of slots: every row in `{nil, nil}`, else a row whose
  # window value's slot is in it.
  @spec in_range?(Subscriptions.t(), Schema.t(), map(), Subscriptions.range()) :: boolean()
  def in_range?(_axis, _schema, _row, {nil, nil}), do: true

  def in_range?(axis, schema, row, {lo, hi}) do
    case value_slot(axis, schema, row) do
      k when is_integer(k) -> (lo == nil or k >= lo) and (hi == nil or k < hi)
      _none -> false
    end
  end

  defp value_slot(axis, schema, row) do
    with field when field != nil <- Schema.window_field(schema),
         value when value != nil <- Table.get(row, field),
         true <- Window.time?(value),
         {k, _next} <- Subscriptions.slots_of(axis, [value, value], :outer) do
      k
    else
      _none -> nil
    end
  end

  defp claim(nil, _held), do: nil

  defp claim(claim, held) do
    if held != nil and Window.comparable?(held, claim) and Window.compare(claim, held) == :lt,
      do: nil,
      else: claim
  end
end
