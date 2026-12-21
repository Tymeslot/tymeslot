defmodule Tymeslot.Media.VideoMetadata.Walk do
  @moduledoc """
  What a pass over a video's structure has found so far, and the bounds that
  keep a crafted file from exhausting the node.

  A container's smallest structure is a few bytes long, so a 100 MB upload can
  hold tens of millions of them. Every one costs a read, and every one to
  remove costs patches held in memory until the walk has reached the end, so a
  file past either bound is refused as `:too_many_elements`.

  Both sit far above what a video holds. The largest genuine count is a
  browser recording's, whose clusters have no size and are walked frame by
  frame: some 400,000 an hour with sound. Metadata comes to a few dozen
  structures however long the video is.
  """

  alias Tymeslot.Media.VideoMetadata

  @max_elements 2_000_000
  @max_removals 20_000

  @enforce_keys [:elements_left, :removals_left]
  defstruct [:elements_left, :removals_left, patches: []]

  @type t :: %__MODULE__{
          elements_left: non_neg_integer(),
          removals_left: non_neg_integer(),
          patches: [VideoMetadata.patch()]
        }

  @doc "A walk that has seen nothing yet."
  @spec new() :: t()
  def new, do: %__MODULE__{elements_left: @max_elements, removals_left: @max_removals}

  @doc "Counts one structure read."
  @spec step(t()) :: {:ok, t()} | {:error, :too_many_elements}
  def step(%__MODULE__{elements_left: 0}), do: {:error, :too_many_elements}
  def step(%__MODULE__{elements_left: left} = walk), do: {:ok, %{walk | elements_left: left - 1}}

  @doc "Records the `patches` that remove one structure, or part of one."
  @spec remove(t(), [VideoMetadata.patch()]) :: {:ok, t()} | {:error, :too_many_elements}
  def remove(%__MODULE__{} = walk, []), do: {:ok, walk}
  def remove(%__MODULE__{removals_left: 0}, _patches), do: {:error, :too_many_elements}

  def remove(%__MODULE__{removals_left: left} = walk, patches),
    do: {:ok, %{walk | removals_left: left - 1, patches: patches ++ walk.patches}}
end
