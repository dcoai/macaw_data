defmodule Macaw.Data.Source.Detector do
  @moduledoc """
  A change detector (spec/01 §4.5, dco-tek/macaw/macaw#108): for a source with no change
  events of its own, a value that polls something cheap and answers change notices
  (`Macaw.Data.Source.Change`) for what moved, which a source manager applies as refreshes
  of exactly that (`Macaw.Data.Source.Manager.notify/2`).

  A module implementing the behavior answers `init/3`, `detect/2` and `sees/1`.
  `new/4`, `detect/2` and `sees/1` here dispatch to it through a `%Detector{}` holding the
  module and its state. It is not a process; macaw_live runs detectors, each poll in a
  turn.
  """

  alias Macaw.Data.Source.{Change, Description, Ranges}

  @doc "The detector's state for `source`, with the host's `context` and its options."
  @callback init(source :: term(), context :: term(), opts :: keyword()) ::
              {:ok, term()} | {:error, term()}

  @doc "The notices for what moved over the slot ranges watched, and the state after."
  @callback detect(state :: term(), ranges :: [Ranges.range()]) ::
              {:ok, [Change.t()], term()} | {:error, term(), term()}

  @doc "What the detector observes, as a description's `sees` (spec/01 §2.1)."
  @callback sees(state :: term()) :: Description.sees()

  @enforce_keys [:module, :state]
  defstruct [:module, :state]

  @type t :: %__MODULE__{module: module(), state: term()}

  @doc """
  A detector of `module` for `source`: `{:ok, detector}`, the module's `init/3` error, or
  `{:error, :not_a_detector}` for a module implementing no detector.
  """
  @spec new(module(), term(), term(), keyword()) :: {:ok, t()} | {:error, term()}
  def new(module, source, context, opts \\ []) when is_atom(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :init, 3) and
         function_exported?(module, :detect, 2) and function_exported?(module, :sees, 1) do
      with {:ok, state} <- module.init(source, context, opts),
           do: {:ok, %__MODULE__{module: module, state: state}}
    else
      {:error, :not_a_detector}
    end
  end

  @doc """
  The notices for what moved over the slot ranges watched: `{:ok, notices, detector}`, or
  `{:error, reason, detector}` with nothing lost, the next poll asking again.
  """
  @spec detect(t(), [Ranges.range()]) :: {:ok, [Change.t()], t()} | {:error, term(), t()}
  def detect(%__MODULE__{module: module, state: state} = d, ranges) do
    case module.detect(state, ranges) do
      {:ok, notices, state} -> {:ok, notices, %{d | state: state}}
      {:error, reason, state} -> {:error, reason, %{d | state: state}}
    end
  end

  @doc "What the detector observes."
  @spec sees(t()) :: Description.sees()
  def sees(%__MODULE__{module: module, state: state}), do: module.sees(state)
end
