defmodule Macaw.Data.DetectorWatermarkTest do
  @moduledoc """
  Change detectors (macaw_data#408, #399, spec/01 §4.5): the behavior, an adapter's
  watermarks and the generic watermark detector, whose notices a source manager applies
  until it holds what a direct fetch answers.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Macaw.Data.{Delivery, Schema, Table}
  alias Macaw.Data.Source.{Change, Description, Detector, Finish, Manager, Request, Subscriptions}
  alias Macaw.Data.Source.Detector.Watermark

  @t0 ~U[2026-01-01 00:00:00Z]

  defmodule Rows do
    @moduledoc "A fixture adapter over rows an Agent holds, answering watermarks per window: a count and the greatest `u`."
    @behaviour Macaw.Data.Source.Detector.Watermarks
    defstruct [:agent, unknown: false]

    def new(rows) do
      {:ok, agent} = Agent.start_link(fn -> rows end)
      %__MODULE__{agent: agent}
    end

    def rows(%__MODULE__{agent: agent}), do: Agent.get(agent, & &1)
    def set(%__MODULE__{agent: agent}, rows), do: Agent.update(agent, fn _ -> rows end)

    @impl true
    def watermarks(%__MODULE__{unknown: true}, _windows, _context), do: {:ok, :unknown}

    def watermarks(%__MODULE__{} = source, windows, _context) do
      rows = rows(source)

      {:ok,
       for [from, to] = window <- windows do
         inside =
           Enum.filter(rows, &((from == nil or &1["t"] >= from) and (to == nil or &1["t"] < to)))

         {window,
          %{
            count: length(inside),
            marker: inside |> Enum.map(& &1["u"]) |> Enum.max(fn -> nil end)
          }}
       end}
    end
  end

  defp schema,
    do:
      Schema.new!(%{
        "t" => %{type: :number, window: true},
        "id" => %{type: :number, identity: true},
        "u" => %{type: :number}
      })

  defp axis do
    {:ok, axis} = Subscriptions.new(type: :number, span: 10)
    axis
  end

  defp detector(source, opts \\ []) do
    {:ok, d} = Detector.new(Watermark, source, nil, [name: :svc, axis: axis()] ++ opts)
    d
  end

  defp detect(d, ranges) do
    {:ok, notices, d} = Detector.detect(d, ranges)
    {Enum.map(notices, & &1.what), d}
  end

  defp row(id, t, u), do: %{"t" => t, "id" => id, "u" => u}

  @tag verifies: ["detector-watermark", "sources-detectors"]
  test "a moved watermark gives a notice for its slot alone, merged with changed neighbors" do
    source = Rows.new(for t <- 0..59, do: row(t, t, 1))
    d = detector(source)
    assert Detector.sees(d) == :all

    # First sight: every slot watched is a notice, merged.
    {first, d} = detect(d, [{0, 6}])
    assert first == [{:range, 0, 60}]
    assert detect(d, [{0, 6}]) |> elem(0) == []

    # An update moves slot 2's marker; a deletion slot 4's count; an insertion slot 5's.
    rows = Rows.rows(source)

    rows =
      rows
      |> Enum.map(&if(&1["id"] == 25, do: row(25, 25, 2), else: &1))
      |> Enum.reject(&(&1["id"] == 41))

    Rows.set(source, rows ++ [row(100, 57, 1)])
    {moved, d} = detect(d, [{0, 6}])
    assert moved == [{:range, 20, 30}, {:range, 40, 60}]

    # A slot no longer watched is forgotten; an open range is one window.
    {again, _d} = detect(d, [{0, 2}, {4, nil}])
    assert again == [{:range, 40, nil}]
  end

  @tag verifies: ["detector-watermark", "sources-detectors"]
  test "an unknown answer is all; a module that is no detector is refused" do
    d = detector(%{Rows.new([]) | unknown: true}, sees: [:inserts, :updates])
    assert Detector.sees(d) == [:inserts, :updates]
    assert {:ok, [%Change{source: :svc, what: :all}], _d} = Detector.detect(d, [{0, 3}])
    assert Detector.new(Enum, nil, nil, []) == {:error, :not_a_detector}

    assert Detector.new(Watermark, Rows.new([]), nil, []) ==
             {:error, [{[:name], :required}, {[:axis], :required}]}
  end

  # -- the manager applying a detector's notices ----------------------------------------------------

  defp version, do: Schema.version(schema())

  defp normal(rows),
    do:
      rows
      |> Enum.map(fn r -> Map.new(r, fn {k, v} -> {to_string(k), v} end) end)
      |> Enum.sort_by(&{&1["t"], &1["id"]})

  defp request(window), do: Request.new!(window: window, now: @t0)

  defp direct(rows, window) do
    d = Delivery.new!(rows, schema: version(), served: [resolution: 1])
    {:ok, f} = Finish.finish(d, %Description{schema: schema()}, request(window))
    normal(f.rows)
  end

  defp within?(_t, nil), do: true
  defp within?(t, [a, b]), do: (a == nil or t >= a) and (b == nil or t <= b)

  # Reads planned and answered from the source's rows, the detector polled over what is
  # held and its notices applied, until it has none.
  defp settle(w, rounds \\ 0) do
    {reads, m} = Manager.take_reads(w.m)

    m =
      Enum.reduce(reads, m, fn read, m ->
        rows = Enum.filter(Rows.rows(w.source), &within?(&1["t"], read.window))

        {:ok, m} =
          Manager.answer(
            m,
            read.id,
            {:ok, Delivery.new!(rows, schema: version(), served: [resolution: 1])}
          )

        m
      end)

    m = Manager.drain(m, fn _ -> {:error, :x} end)
    {notices, d} = detect_all(w.d, Manager.held(m))
    m = Enum.reduce(notices, m, fn n, m -> elem(Manager.notify(m, n), 1) end)
    w = %{w | m: m, d: d}

    if (reads != [] or notices != []) and rounds < 8, do: settle(w, rounds + 1), else: w
  end

  defp detect_all(d, ranges) do
    {:ok, notices, d} = Detector.detect(d, ranges)
    {notices, d}
  end

  defp op_gen do
    frequency([
      {3, map(list_of(integer(0..99), min_length: 1, max_length: 3), &{:insert, &1})},
      {2, map(integer(0..1_000), &{:update, &1})},
      {2, map(integer(0..1_000), &{:delete, &1})},
      {2,
       map(
         {integer(0..2),
          one_of([
            constant(nil),
            map({integer(0..99), integer(0..40)}, fn {a, n} -> [a, a + n] end)
          ])},
         fn {r, w} -> {:subscribe, r, w} end
       )},
      {2, constant(:settle)}
    ])
  end

  defp step(w, {:insert, ts}) do
    rows = for {t, i} <- Enum.with_index(ts), do: row(w.next + i, t, w.next + i)
    Rows.set(w.source, Rows.rows(w.source) ++ rows)
    %{w | next: w.next + length(ts)}
  end

  defp step(w, {kind, n}) when kind in [:update, :delete] do
    case Rows.rows(w.source) do
      [] ->
        w

      rows ->
        picked = Enum.at(rows, rem(n, length(rows)))
        rest = List.delete(rows, picked)

        Rows.set(
          w.source,
          if(kind == :update, do: rest ++ [%{picked | "u" => w.next}], else: rest)
        )

        %{w | next: w.next + 1}
    end
  end

  defp step(w, {:subscribe, r, window}) do
    m =
      with {:ok, m} <- Manager.subscribe(w.m, r, window, nil),
           do: m,
           else: (_ -> elem(Manager.move(w.m, r, window, nil), 1))

    %{w | m: m}
  end

  defp step(w, :settle), do: settle(w)

  @tag verifies: ["detector-integral", "sources-detectors", "sources-change-delivery"]
  property "a manager applying a detector's notices holds every window as a direct fetch answers it" do
    check all(
            initial <- list_of(integer(0..99), max_length: 30),
            ops <- list_of(op_gen(), max_length: 30)
          ) do
      source = Rows.new(for {t, i} <- Enum.with_index(initial), do: row(i, t, i))

      description =
        Description.new!(schema: schema(), supports: [:window], chunk_span: 10, sees: :all)

      {:ok, m} = Manager.new(:svc, description, resolution: 1)
      w = %{m: m, source: source, d: detector(source), next: 1_000}
      w = ops |> Enum.reduce(w, &step(&2, &1)) |> settle()

      {pub, _m} = Manager.take(w.m)
      store = Map.new(pub.put, fn {id, seq, view} -> {{id, seq}, view} end)
      subs = Manager.subscriptions(w.m)

      for r <- Subscriptions.readers(subs), window <- [Subscriptions.window(subs, r)] do
        {:ok, d} = Manager.read(pub.index, &Map.get(store, &1), request(window))

        assert normal(Table.rows!(d.rows)) == direct(Rows.rows(source), window),
               "reader #{inspect(r)} #{inspect(window)}"
      end
    end
  end
end
