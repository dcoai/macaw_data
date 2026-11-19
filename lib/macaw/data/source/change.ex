defmodule Macaw.Data.Source.Change do
  @moduledoc """
  A change notice: a source's name and what changed (spec/01 §5.1, dco-tek/macaw/macaw#108),
  so a reader re-reads only that.

  `what` is `{:range, from, to}`, the window field's values from `from` up to but not
  including `to`, either `nil` for open, as a range replacement's (spec/01 §4.2);
  `{:identities, ids}`, the rows of those identities wherever they lie; or `:all`.
  `concerns?/2` says, without I/O, whether a notice concerns a reader's request or window.

      iex> alias Macaw.Data.Source.Change
      iex> {:ok, change} = Change.new(:services, {:range, 10, 20})
      iex> Change.concerns?(change, [15, 40])
      true
      iex> Change.concerns?(change, [20, 40])
      false
      iex> Change.concerns?(change, {:hosts, [15, 40]})
      false
      iex> Change.new(:services, {:range, 20, 10})
      {:error, [{[:what], {:window, :inverted}}]}
  """

  alias Macaw.Data.Source.Request
  alias Macaw.Data.Window

  @enforce_keys [:source, :what]
  defstruct [:source, :what]

  @typedoc "What changed: a range of the window field, identities, or everything."
  @type what :: {:range, term(), term()} | {:identities, list()} | :all

  @type t :: %__MODULE__{source: term(), what: what()}

  @doc """
  A notice that `what` of `source` changed: `{:ok, change}`, or every fault at once. A
  range whose ends are not both times or both numbers (an open end aside) is
  `{[:what], {:type, :range}}`, one whose `from` is after its `to`
  `{[:what], {:window, :inverted}}`; identities that are no list
  `{[:what], {:type, :identities}}`; any other `what` `{[:what], {:type, :what}}`.
  """
  @spec new(term(), term()) :: {:ok, t()} | {:error, [{list(), term()}, ...]}
  def new(source, {:range, from, to} = what) do
    cond do
      not (bound?(from) and bound?(to)) or
          not (from == nil or to == nil or Window.comparable?(from, to)) ->
        {:error, [{[:what], {:type, :range}}]}

      from != nil and to != nil and Window.compare(from, to) == :gt ->
        {:error, [{[:what], {:window, :inverted}}]}

      true ->
        {:ok, %__MODULE__{source: source, what: what}}
    end
  end

  def new(source, {:identities, ids} = what) when is_list(ids),
    do: {:ok, %__MODULE__{source: source, what: what}}

  def new(_source, {:identities, _ids}), do: {:error, [{[:what], {:type, :identities}}]}
  def new(source, :all), do: {:ok, %__MODULE__{source: source, what: :all}}
  def new(_source, _what), do: {:error, [{[:what], {:type, :what}}]}

  defp bound?(nil), do: true
  defp bound?(value), do: Window.time?(value)

  @doc "A notice that `[from, to)` of `source`'s window field changed, unchecked."
  @spec range(term(), term(), term()) :: t()
  def range(source, from, to), do: %__MODULE__{source: source, what: {:range, from, to}}

  @doc "A notice that the rows of `ids` changed, wherever they lie."
  @spec identities(term(), list()) :: t()
  def identities(source, ids) when is_list(ids),
    do: %__MODULE__{source: source, what: {:identities, ids}}

  @doc "A notice that everything of `source` changed."
  @spec all(term()) :: t()
  def all(source), do: %__MODULE__{source: source, what: :all}

  @doc """
  Whether the notice concerns a reader: `subject` a `Source.Request`, a window (`nil` for
  everything, or `[from, to]`, both ends inclusive, either `nil` for open), or
  `{source, request_or_window}`, which a notice for another source never concerns. `:all`
  and identities concern every reader of the source; a range concerns a window it meets,
  compared by instant whatever the kinds of time.
  """
  @spec concerns?(t(), term()) :: boolean()
  def concerns?(%__MODULE__{source: source} = change, {other, subject}),
    do: source == other and concerns?(change, subject)

  def concerns?(%__MODULE__{} = change, %Request{window: window}), do: concerns?(change, window)
  def concerns?(%__MODULE__{what: :all}, _window), do: true
  def concerns?(%__MODULE__{what: {:identities, _ids}}, _window), do: true
  def concerns?(%__MODULE__{} = change, nil), do: concerns?(change, [nil, nil])

  def concerns?(%__MODULE__{what: {:range, from, to}}, [a, b]) do
    lo = Window.latest(from, a)

    not empty?(from, to) and (to == nil or lo == nil or Window.compare(lo, to) == :lt) and
      (b == nil or lo == nil or Window.compare(lo, b) != :gt)
  end

  def concerns?(%__MODULE__{}, _subject), do: false

  defp empty?(from, to), do: from != nil and to != nil and Window.compare(from, to) != :lt
end
