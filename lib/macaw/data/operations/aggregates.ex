defmodule Macaw.Data.Operations.Aggregates do
  @moduledoc """
  The statistics of `macaw_data`'s package (spec/04 §5), each an aggregate
  (`Macaw.Data.Aggregate`) ported from visualize's `Visualize.Data`:

  | Name | Value | Of no readings | Output type | Unit |
  |---|---|---|---|---|
  | `count` | the number of readings | `0` | `:number` | dropped |
  | `distinct` | the number of distinct readings (`===`, a category by spelling) | `0` | `:number` | dropped |
  | `min`, `max` | the least, the greatest reading, numbers or times of any kinds | `nil` | the input's | kept |
  | `extent` | `[min, max]` | `nil` | `:term` | kept |
  | `sum` | the sum of numbers | `0` | `:number` | kept |
  | `mean` | the arithmetic mean | `nil` | `:number` | kept |
  | `median` | the middle reading, or the mean of the two middles | `nil` | `:number` | kept |
  | `quantile` | linear interpolation at `(n − 1) · p` | `nil` | `:number` | kept |
  | `variance` | the sample variance | `nil`, and of one | `:number` | dropped |
  | `deviation` | its square root | `nil`, and of one | `:number` | kept |
  | `slope` | the least-squares slope; a number is the point `[i, v]` | `nil`, of one, or every `x` equal | `:number` | dropped |
  | `delta` | the last reading minus the first | `nil` (`0` of one) | `:number` | kept |
  | `first`, `last` | the reading at the first, the last place, of any kind | `nil` | the input's | kept |
  | `box` | `%{q1, median, q3, low, high, outliers}`, by `quantile` and `whisker` IQRs | `nil` | `:term` | kept |

  The readings come with every `nil` dropped. `min`, `max` and `extent` order times of any
  kinds together, as instants on one scale (`Macaw.Data.Window.compare/2`), and answer the
  reading itself, of its own kind; of two at one instant, the first (macaw_data#141). A
  reading of the wrong kind is refused before
  the fold, by what each statistic `reads/0` (spec/04 §5): `Macaw.Data.Operations.aggregate/4`
  answers `{["values"], {:reads, kind}}`, and the step naming it refuses the column the same
  way. Every statistic but `median`,
  `quantile` and `box` has the streaming form, and its `reduce/2` **is** that form folded over the
  readings, so the two are equal by construction: the mean is a running sum over a count,
  the variance and the slope Welford's one-pass updates, which agree with visualize's
  two-pass values to within floating-point rounding.
  """

  alias Macaw.Data.Window

  @doc "The modules of the sixteen statistics, in spec/04 §5's order."
  @spec all() :: [module()]
  def all do
    [
      __MODULE__.Count,
      __MODULE__.Distinct,
      __MODULE__.Min,
      __MODULE__.Max,
      __MODULE__.Extent,
      __MODULE__.Sum,
      __MODULE__.Mean,
      __MODULE__.Median,
      __MODULE__.Quantile,
      __MODULE__.Variance,
      __MODULE__.Deviation,
      __MODULE__.Slope,
      __MODULE__.Delta,
      __MODULE__.First,
      __MODULE__.Last,
      __MODULE__.Box
    ]
  end

  @doc false
  # Every reading a number, else ArgumentError naming the aggregate and the first other.
  @spec numbers!(String.t(), [term()]) :: [number()]
  def numbers!(name, values) do
    case Enum.find(values, &(not is_number(&1))) do
      nil -> values
      other -> wrong!(name, other, "a number")
    end
  end

  @doc false
  @spec number!(String.t(), term()) :: number()
  def number!(_name, value) when is_number(value), do: value
  def number!(name, value), do: wrong!(name, value, "a number")

  @doc false
  # A reading min and max can order against the first: a number with a number, or a time
  # of any kind with a time, both on the one scale `Window.compare/2` compares them on
  # (macaw_data#141). The step's reading check (`Transforms.readings/3`) and
  # `Operations.aggregate/4` refuse any other before the fold, so this is an invariant.
  @spec comparable!(String.t(), term(), term()) :: term()
  def comparable!(name, value, nil) do
    if Window.time?(value), do: value, else: wrong!(name, value, "a number or a time")
  end

  def comparable!(name, value, first) do
    if Window.comparable?(value, first),
      do: value,
      else: wrong!(name, value, "a number with numbers, or a time with times")
  end

  @doc false
  @spec wrong!(String.t(), term(), String.t()) :: no_return()
  def wrong!(name, value, kind) do
    raise ArgumentError,
          "aggregate #{inspect(name)}: #{inspect(value)} is not #{kind} (spec/04 §5)"
  end

  @doc false
  # The canonical form distinct compares by: an atom naming a category is its string.
  @spec spelled(term()) :: term()
  def spelled(value) when is_atom(value) and value not in [nil, true, false],
    do: Atom.to_string(value)

  def spelled(value), do: value

  @doc false
  # A streaming aggregate's reduce: its own form folded over the readings.
  @spec fold(module(), [term()], map()) :: term()
  def fold(module, values, options),
    do:
      module.finish(
        Enum.reduce(values, module.init(options), &module.step(&2, &1, options)),
        options
      )

  @doc false
  # A statistic's value from `Macaw.Data.Checked`: the number, or the fault no float holds
  # (spec/04 §5, macaw_data#181).
  @spec checked(Macaw.Data.Checked.t()) :: number() | {:error, :overflow}
  def checked(:overflow), do: {:error, :overflow}
  def checked(value), do: value

  @doc false
  # The sorted readings median and quantile interpolate between, as a tuple.
  @spec sorted(String.t(), [term()]) :: tuple()
  def sorted(name, values), do: name |> numbers!(values) |> Enum.sort() |> List.to_tuple()

  # -- the statistics ---------------------------------------------------------------------

  defmodule Count do
    @moduledoc "`count`: the number of readings (spec/04 §5)."
    @behaviour Macaw.Data.Aggregate
    alias Macaw.Data.Operations.Aggregates

    @impl true
    def name, do: "count"

    @impl true
    def reads, do: :any
    @impl true
    def options, do: []
    @impl true
    def output(_type, _options), do: :number
    @impl true
    def keeps_unit?, do: false
    @impl true
    def reduce(values, options), do: Aggregates.fold(__MODULE__, values, options)
    @impl true
    def init(_options), do: 0
    @impl true
    def step(n, _value, _options), do: n + 1
    @impl true
    def finish(n, _options), do: n
    @impl true
    def merge(a, b, _options), do: a + b
    @impl true
    def retract(n, removed, _options), do: {:ok, n - removed}
  end

  defmodule Distinct do
    @moduledoc "`distinct`: the number of distinct readings, a category by spelling (spec/04 §5)."
    @behaviour Macaw.Data.Aggregate
    alias Macaw.Data.Operations.Aggregates

    @impl true
    def name, do: "distinct"

    @impl true
    def reads, do: :any
    @impl true
    def options, do: []
    @impl true
    def output(_type, _options), do: :number
    @impl true
    def keeps_unit?, do: false
    @impl true
    def reduce(values, options), do: Aggregates.fold(__MODULE__, values, options)
    @impl true
    def init(_options), do: MapSet.new()
    @impl true
    def step(seen, value, _options), do: MapSet.put(seen, Aggregates.spelled(value))
    @impl true
    def finish(seen, _options), do: MapSet.size(seen)
  end

  defmodule Min do
    @moduledoc "`min`: the least reading, numbers or times (spec/04 §5)."
    @behaviour Macaw.Data.Aggregate
    alias Macaw.Data.Operations.Aggregates
    alias Macaw.Data.Window

    @impl true
    def name, do: "min"

    @impl true
    def reads, do: :comparable
    @impl true
    def options, do: []
    @impl true
    def output(type, _options), do: type
    @impl true
    def keeps_unit?, do: true
    @impl true
    def reduce(values, options), do: Aggregates.fold(__MODULE__, values, options)
    @impl true
    def init(_options), do: nil
    @impl true
    def step(least, value, _options) do
      value = Aggregates.comparable!(name(), value, least)
      if least == nil or Window.compare(value, least) == :lt, do: value, else: least
    end

    @impl true
    def finish(least, _options), do: least

    # The earlier run's least on a tie, as the stream keeps the first.
    @impl true
    def merge(least, nil, _options), do: least
    def merge(nil, other, _options), do: other
    def merge(least, other, options), do: step(least, other, options)
  end

  defmodule Max do
    @moduledoc "`max`: the greatest reading, numbers or times (spec/04 §5)."
    @behaviour Macaw.Data.Aggregate
    alias Macaw.Data.Operations.Aggregates
    alias Macaw.Data.Window

    @impl true
    def name, do: "max"

    @impl true
    def reads, do: :comparable
    @impl true
    def options, do: []
    @impl true
    def output(type, _options), do: type
    @impl true
    def keeps_unit?, do: true
    @impl true
    def reduce(values, options), do: Aggregates.fold(__MODULE__, values, options)
    @impl true
    def init(_options), do: nil
    @impl true
    def step(greatest, value, _options) do
      value = Aggregates.comparable!(name(), value, greatest)
      if greatest == nil or Window.compare(value, greatest) == :gt, do: value, else: greatest
    end

    @impl true
    def finish(greatest, _options), do: greatest

    # The earlier run's greatest on a tie, as the stream keeps the first.
    @impl true
    def merge(greatest, nil, _options), do: greatest
    def merge(nil, other, _options), do: other
    def merge(greatest, other, options), do: step(greatest, other, options)
  end

  defmodule Extent do
    @moduledoc "`extent`: `[min, max]` of the readings (spec/04 §5)."
    @behaviour Macaw.Data.Aggregate
    alias Macaw.Data.Operations.Aggregates
    alias Macaw.Data.Window

    @impl true
    def name, do: "extent"

    @impl true
    def reads, do: :comparable
    @impl true
    def options, do: []
    @impl true
    def output(_type, _options), do: :term
    @impl true
    def keeps_unit?, do: true
    @impl true
    def reduce(values, options), do: Aggregates.fold(__MODULE__, values, options)
    @impl true
    def init(_options), do: nil
    @impl true
    def step(nil, value, _options) do
      value = Aggregates.comparable!(name(), value, nil)
      [value, value]
    end

    def step([low, high], value, _options) do
      value = Aggregates.comparable!(name(), value, low)

      [
        if(Window.compare(value, low) == :lt, do: value, else: low),
        if(Window.compare(value, high) == :gt, do: value, else: high)
      ]
    end

    @impl true
    def finish(extent, _options), do: extent

    @impl true
    def merge(extent, nil, _options), do: extent
    def merge(nil, other, _options), do: other

    def merge(extent, [low, high], options),
      do: extent |> step(low, options) |> step(high, options)
  end

  defmodule Sum do
    @moduledoc """
    `sum`: the sum of numbers, `0` of none (spec/04 §5): exact, so any order and any
    grouping of the readings give the same value. Integers add as integers; with a float
    among them, the exact sum is rounded once to the nearest float.
    """
    @behaviour Macaw.Data.Aggregate
    alias Macaw.Data.Exact
    alias Macaw.Data.Operations.Aggregates

    @impl true
    def name, do: "sum"

    @impl true
    def reads, do: :number
    @impl true
    def options, do: []
    @impl true
    def output(_type, _options), do: :number
    @impl true
    def keeps_unit?, do: true
    @impl true
    def reduce(values, options), do: Aggregates.fold(__MODULE__, values, options)
    @impl true
    def init(_options), do: Exact.zero()
    @impl true
    def step(sum, value, _options), do: Exact.add(sum, Aggregates.number!(name(), value))
    @impl true
    def finish(sum, _options) do
      case Exact.value(sum) do
        {:ok, value} -> value
        {:error, :overflow} = beyond -> beyond
      end
    end

    @impl true
    def merge(a, b, _options), do: Exact.merge(a, b)
    # Exact for integers alone: once a float is among the readings, the sum is a float
    # whatever is removed, where the remaining integers' would be an integer.
    @impl true
    def retract({a, nil}, {b, nil}, _options), do: {:ok, {a - b, nil}}
    def retract(_sum, _removed, _options), do: :inexact
  end

  defmodule Mean do
    @moduledoc "`mean`: the arithmetic mean, a float, the exact sum over the count (spec/04 §5)."
    @behaviour Macaw.Data.Aggregate
    alias Macaw.Data.Exact
    alias Macaw.Data.Operations.Aggregates

    @impl true
    def name, do: "mean"

    @impl true
    def reads, do: :number
    @impl true
    def options, do: []
    @impl true
    def output(_type, _options), do: :number
    @impl true
    def keeps_unit?, do: true
    @impl true
    def reduce(values, options), do: Aggregates.fold(__MODULE__, values, options)
    @impl true
    def init(_options), do: {Exact.zero(), 0}
    @impl true
    def step({sum, n}, value, _options),
      do: {Exact.add(sum, Aggregates.number!(name(), value)), n + 1}

    @impl true
    def finish({_sum, 0}, _options), do: nil

    def finish({sum, n}, _options) do
      case Exact.value(sum) do
        {:ok, value} -> Aggregates.checked(Macaw.Data.Checked.divide(value, n))
        {:error, :overflow} = beyond -> beyond
      end
    end

    @impl true
    def merge({a, m}, {b, n}, _options), do: {Exact.merge(a, b), m + n}
  end

  defmodule Median do
    @moduledoc "`median`: the middle reading, or the mean of the two middles (spec/04 §5)."
    @behaviour Macaw.Data.Aggregate
    alias Macaw.Data.Checked
    alias Macaw.Data.Operations.Aggregates

    @impl true
    def name, do: "median"

    @impl true
    def reads, do: :number
    @impl true
    def options, do: []
    @impl true
    def output(_type, _options), do: :number
    @impl true
    def keeps_unit?, do: true

    @impl true
    def reduce([], _options), do: nil

    def reduce(values, _options) do
      sorted = Aggregates.sorted(name(), values)
      n = tuple_size(sorted)
      mid = div(n, 2)

      if rem(n, 2) == 0 do
        elem(sorted, mid - 1)
        |> Checked.add(elem(sorted, mid))
        |> Checked.divide(2)
        |> Aggregates.checked()
      else
        elem(sorted, mid)
      end
    end
  end

  defmodule Quantile do
    @moduledoc """
    `quantile`: the `p`-quantile by linear interpolation between the sorted readings, at
    `i = (n − 1) · p`, the last index clamped (spec/04 §5).
    """
    @behaviour Macaw.Data.Aggregate
    alias Macaw.Data.Checked
    alias Macaw.Data.Operations.Aggregates
    alias Macaw.Data.Operations.Option

    @impl true
    def name, do: "quantile"

    @impl true
    def reads, do: :number

    @impl true
    def options,
      do: [{"p", %Option{type: {:number, 0, 1}, required: true, doc: "the quantile, 0 to 1"}}]

    @impl true
    def output(_type, _options), do: :number
    @impl true
    def keeps_unit?, do: true

    @impl true
    def reduce([], _options), do: nil

    def reduce(values, %{"p" => p}), do: at(Aggregates.sorted(name(), values), p)

    @doc false
    # The `p`-quantile of readings already sorted into a tuple, at least one: `box` reads
    # its quartiles here, so the two agree by construction.
    @spec at(tuple(), number()) :: number() | {:error, :overflow}
    def at(sorted, p) do
      n = tuple_size(sorted)
      i = (n - 1) * p
      i0 = trunc(i)
      v0 = elem(sorted, i0)
      v1 = elem(sorted, min(i0 + 1, n - 1))

      v1
      |> Checked.subtract(v0)
      |> Checked.multiply(i - i0)
      |> Checked.add(v0)
      |> Aggregates.checked()
    end
  end

  defmodule Variance do
    @moduledoc "`variance`: the sample variance, `Σ(v − mean)² / (n − 1)` (spec/04 §5)."
    @behaviour Macaw.Data.Aggregate
    alias Macaw.Data.Checked
    alias Macaw.Data.Operations.Aggregates

    @impl true
    def name, do: "variance"

    @impl true
    def reads, do: :number
    @impl true
    def options, do: []
    @impl true
    def output(_type, _options), do: :number
    @impl true
    def keeps_unit?, do: false
    @impl true
    def reduce(values, options), do: Aggregates.fold(__MODULE__, values, options)

    # Welford's update: the count, the running mean and the sum of squared deviations.
    @impl true
    def init(_options), do: {0, 0.0, 0.0}

    @impl true
    def step(:overflow, value, _options) do
      Aggregates.number!(name(), value)
      :overflow
    end

    def step({n, mean, m2}, value, _options) do
      value = Aggregates.number!(name(), value)

      # Below these no term can pass a float's range: the update as it is, at its own cost.
      if abs(value) < 1.0e150 and abs(mean) < 1.0e150 and m2 < 1.0e307 do
        n = n + 1
        delta = value - mean
        mean = mean + delta / n
        {n, mean, m2 + delta * (value - mean)}
      else
        checked_step(n, mean, m2, value)
      end
    end

    defp checked_step(n, mean, m2, value) do
      n = n + 1
      delta = Checked.subtract(value, mean)
      mean = Checked.add(mean, Checked.divide(delta, n))
      m2 = Checked.add(m2, Checked.multiply(delta, Checked.subtract(value, mean)))
      if mean == :overflow or m2 == :overflow, do: :overflow, else: {n, mean, m2}
    end

    @impl true
    def finish(:overflow, _options), do: {:error, :overflow}
    def finish({n, _mean, _m2}, _options) when n < 2, do: nil
    def finish({n, _mean, m2}, _options), do: Aggregates.checked(Checked.divide(m2, n - 1))
  end

  defmodule Deviation do
    @moduledoc "`deviation`: the square root of the sample variance (spec/04 §5)."
    @behaviour Macaw.Data.Aggregate
    alias Macaw.Data.Operations.Aggregates
    alias Macaw.Data.Operations.Aggregates.Variance

    @impl true
    def name, do: "deviation"

    @impl true
    def reads, do: :number
    @impl true
    def options, do: []
    @impl true
    def output(_type, _options), do: :number
    @impl true
    def keeps_unit?, do: true
    @impl true
    def reduce(values, options), do: Aggregates.fold(__MODULE__, values, options)
    @impl true
    def init(options), do: Variance.init(options)

    @impl true
    def step(state, value, options) do
      Aggregates.number!(name(), value)
      Variance.step(state, value, options)
    end

    @impl true
    def finish(state, options) do
      case Variance.finish(state, options) do
        nil -> nil
        {:error, :overflow} = beyond -> beyond
        variance -> :math.sqrt(variance)
      end
    end
  end

  defmodule Slope do
    @moduledoc """
    `slope`: the least-squares slope of the points the readings are (spec/04 §5): a number
    `v` at place `i` is the point `[i, v]`, a reading `[x, y]` (or `{x, y}`) the point
    itself. `nil` for fewer than two points, or when every `x` is equal.
    """
    @behaviour Macaw.Data.Aggregate
    alias Macaw.Data.Checked
    alias Macaw.Data.Operations.Aggregates

    @impl true
    def name, do: "slope"

    @impl true
    def reads, do: :point
    @impl true
    def options, do: []
    @impl true
    def output(_type, _options), do: :number
    @impl true
    def keeps_unit?, do: false
    @impl true
    def reduce(values, options), do: Aggregates.fold(__MODULE__, values, options)

    # The place, the count and the running means, the co-moment and the x moment: the
    # one-pass covariance update.
    @impl true
    def init(_options), do: {0, 0, 0.0, 0.0, 0.0, 0.0}

    @impl true
    def step(:overflow, value, _options) do
      point(value, 0)
      :overflow
    end

    def step({place, n, mx, my, c, m2x}, value, _options) do
      {x, y} = point(value, place)

      # Below these no term can pass a float's range: the update as it is, at its own cost.
      if abs(x) < 1.0e150 and abs(y) < 1.0e150 and abs(mx) < 1.0e150 and abs(my) < 1.0e150 and
           abs(c) < 1.0e307 and m2x < 1.0e307 do
        n = n + 1
        dx = x - mx
        mx = mx + dx / n
        my = my + (y - my) / n
        {place + 1, n, mx, my, c + dx * (y - my), m2x + dx * (x - mx)}
      else
        checked_step(place, n, {x, y}, {mx, my, c, m2x})
      end
    end

    defp checked_step(place, n, {x, y}, {mx, my, c, m2x}) do
      n = n + 1
      dx = Checked.subtract(x, mx)
      mx = Checked.add(mx, Checked.divide(dx, n))
      my = Checked.add(my, Checked.divide(Checked.subtract(y, my), n))
      c = Checked.add(c, Checked.multiply(dx, Checked.subtract(y, my)))
      m2x = Checked.add(m2x, Checked.multiply(dx, Checked.subtract(x, mx)))

      if :overflow in [mx, my, c, m2x],
        do: :overflow,
        else: {place + 1, n, mx, my, c, m2x}
    end

    @impl true
    def finish(:overflow, _options), do: {:error, :overflow}
    def finish({_place, n, _mx, _my, _c, _m2x}, _options) when n < 2, do: nil
    def finish({_place, _n, _mx, _my, _c, m2x}, _options) when m2x == 0, do: nil

    def finish({_place, _n, _mx, _my, c, m2x}, _options),
      do: Aggregates.checked(Checked.divide(c, m2x))

    defp point(v, place) when is_number(v), do: {place, v}
    defp point([x, y], _place) when is_number(x) and is_number(y), do: {x, y}
    defp point({x, y}, _place) when is_number(x) and is_number(y), do: {x, y}
    defp point(other, _place), do: Aggregates.wrong!(name(), other, "a number or a point [x, y]")
  end

  defmodule Delta do
    @moduledoc "`delta`: the last reading minus the first (spec/04 §5)."
    @behaviour Macaw.Data.Aggregate
    alias Macaw.Data.Operations.Aggregates

    @impl true
    def name, do: "delta"

    @impl true
    def reads, do: :number
    @impl true
    def options, do: []
    @impl true
    def output(_type, _options), do: :number
    @impl true
    def keeps_unit?, do: true
    @impl true
    def reduce(values, options), do: Aggregates.fold(__MODULE__, values, options)
    @impl true
    def init(_options), do: nil
    @impl true
    def step(nil, value, _options), do: {Aggregates.number!(name(), value), value}
    def step({first, _last}, value, _options), do: {first, Aggregates.number!(name(), value)}
    @impl true
    def finish(nil, _options), do: nil

    def finish({first, last}, _options),
      do: Aggregates.checked(Macaw.Data.Checked.subtract(last, first))
  end

  defmodule First do
    @moduledoc """
    `first`: the reading at the first place, of any kind and kept as it is (spec/04 §5).
    Its combining form keeps the earlier run's, so chunks merged in order give the first.
    """
    @behaviour Macaw.Data.Aggregate
    alias Macaw.Data.Operations.Aggregates

    @impl true
    def name, do: "first"

    @impl true
    def reads, do: :any
    @impl true
    def options, do: []
    @impl true
    def output(type, _options), do: type
    @impl true
    def keeps_unit?, do: true
    @impl true
    def reduce(values, options), do: Aggregates.fold(__MODULE__, values, options)
    # A reading is never `nil` (spec/04 §1.2), so `nil` is the state of none.
    @impl true
    def init(_options), do: nil
    @impl true
    def step(nil, value, _options), do: value
    def step(first, _value, _options), do: first
    @impl true
    def finish(first, _options), do: first
    @impl true
    def merge(nil, other, _options), do: other
    def merge(first, _other, _options), do: first
  end

  defmodule Last do
    @moduledoc """
    `last`: the reading at the last place, of any kind and kept as it is (spec/04 §5). Its
    combining form keeps the later run's, so chunks merged in order give the last.
    """
    @behaviour Macaw.Data.Aggregate
    alias Macaw.Data.Operations.Aggregates

    @impl true
    def name, do: "last"

    @impl true
    def reads, do: :any
    @impl true
    def options, do: []
    @impl true
    def output(type, _options), do: type
    @impl true
    def keeps_unit?, do: true
    @impl true
    def reduce(values, options), do: Aggregates.fold(__MODULE__, values, options)
    # A reading is never `nil` (spec/04 §1.2), so `nil` is the state of none.
    @impl true
    def init(_options), do: nil
    @impl true
    def step(_last, value, _options), do: value
    @impl true
    def finish(last, _options), do: last
    @impl true
    def merge(last, nil, _options), do: last
    def merge(_last, other, _options), do: other
  end

  defmodule Box do
    @moduledoc """
    `box`: a box plot's summary of numbers, `%{q1, median, q3, low, high, outliers}`
    (spec/04 §5). The quartiles are `quantile`'s at 0.25, 0.5 and 0.75. The fences lie
    `whisker` IQRs (`q3 − q1`) beyond the box: `low` and `high` are the least and the
    greatest readings within them, and `outliers` the readings beyond them, in the
    readings' order. A fence past a float's range bounds no reading. It needs every
    reading, so it has no streaming form.
    """
    @behaviour Macaw.Data.Aggregate
    alias Macaw.Data.Checked
    alias Macaw.Data.Operations.Aggregates
    alias Macaw.Data.Operations.Aggregates.Quantile
    alias Macaw.Data.Operations.Option

    @impl true
    def name, do: "box"

    @impl true
    def reads, do: :number

    @impl true
    def options,
      do: [
        {"whisker", %Option{type: :positive, default: 1.5, doc: "the whiskers' reach, in IQRs"}}
      ]

    @impl true
    def output(_type, _options), do: :term
    @impl true
    def keeps_unit?, do: true

    @impl true
    def columns, do: ["q1", "median", "q3", "low", "high"]

    @impl true
    def reduce([], _options), do: nil

    def reduce(values, options) do
      case summarized(values, options) do
        {{q1, median, q3, low, high}, fences} ->
          %{
            q1: q1,
            median: median,
            q3: q3,
            low: low,
            high: high,
            outliers: Enum.reject(values, &within?(&1, fences))
          }

        fault ->
          fault
      end
    end

    @doc """
    The summary a step writes as five float columns (spec/04 §4.10): `{q1, median, q3,
    low, high}`, `low` and `high` `nil` when no reading is within the fences; `nil` of no
    readings; `{:error, :overflow}` for a quartile past a float's range.
    """
    @impl true
    def summary([], _options), do: nil

    def summary(values, options) do
      case summarized(values, options) do
        {:error, _reason} = fault -> fault
        {summary, _fences} -> summary
      end
    end

    @doc """
    The fences of the readings, `{below, above}`, each `:overflow` when it is past a
    float's range and so bounds none; `nil` of no readings; `{:error, :overflow}` for a
    quartile past the range. `outliers` keeps the rows whose reading lies beyond them.
    """
    @spec fences([number()], map()) ::
            {number() | :overflow, number() | :overflow} | nil | {:error, :overflow}
    def fences([], _options), do: nil

    def fences(values, %{"whisker" => whisker}) do
      with {:ok, _sorted, [q1, _median, q3]} <- quartiles(values),
           do: fenced(q1, q3, whisker)
    end

    @doc "Whether a reading lies beyond the fences `fences/2` answers."
    @spec outlier?(number(), {number() | :overflow, number() | :overflow}) :: boolean()
    def outlier?(value, fences), do: not within?(value, fences)

    defp summarized(values, %{"whisker" => whisker}) do
      with {:ok, sorted, [q1, median, q3]} <- quartiles(values) do
        fences = fenced(q1, q3, whisker)
        within = sorted |> Tuple.to_list() |> Enum.filter(&within?(&1, fences))
        {{q1, median, q3, List.first(within), List.last(within)}, fences}
      end
    end

    defp quartiles(values) do
      sorted = Aggregates.sorted(name(), values)

      case Enum.map([0.25, 0.5, 0.75], &Quantile.at(sorted, &1)) do
        [q1, median, q3] when is_number(q1) and is_number(median) and is_number(q3) ->
          {:ok, sorted, [q1, median, q3]}

        quartiles ->
          Enum.find(quartiles, &(not is_number(&1)))
      end
    end

    defp fenced(q1, q3, whisker) do
      reach = reach(q1, q3, whisker)
      {Checked.subtract(q1, reach), Checked.add(q3, reach)}
    end

    # `whisker · (q3 − q1)`, or `:overflow` past a float's range. An IQR past the range
    # is read by halves, so a whisker below one still reaches as far as it says.
    defp reach(q1, q3, whisker) do
      case Checked.subtract(q3, q1) do
        :overflow ->
          q3
          |> Checked.divide(2)
          |> Checked.subtract(Checked.divide(q1, 2))
          |> Checked.multiply(Checked.multiply(whisker, 2))

        iqr ->
          Checked.multiply(iqr, whisker)
      end
    end

    # Whether a reading lies within the fences; a fence past a float's range bounds none.
    defp within?(value, {below, above}),
      do: (below == :overflow or value >= below) and (above == :overflow or value <= above)
  end
end
