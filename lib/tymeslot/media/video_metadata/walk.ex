defmodule Tymeslot.Media.VideoMetadata.Walk do
  @moduledoc """
  What a pass over a video's structure has found so far, and the bounds that
  keep a crafted file from exhausting the node.

  A container's smallest structure is a few bytes long, so a 100 MB upload can
  hold tens of millions of them. Every one costs a read, and every one to
  remove costs patches held in memory until the walk has reached the end, so a
  file past any bound is refused as `:too_many_elements`.

  All sit far above what a video holds. The largest genuine count of elements
  is a browser recording's, whose clusters have no size and are walked frame by
  frame: some 400,000 an hour with sound. Metadata comes to a few dozen
  structures however long the video is, and tracks to a handful. A camera's
  data track is stored in at most one piece per frame: 108,000 in half an hour
  at 60 frames a second.
  """

  alias Tymeslot.Media.VideoMetadata

  @max_elements 2_000_000
  @max_removals 20_000
  @max_tracks 1_000
  @max_track_pieces 250_000

  @enforce_keys [:elements_left, :removals_left, :tracks_left, :track_pieces_left]
  defstruct [:elements_left, :removals_left, :tracks_left, :track_pieces_left, patches: []]

  @type t :: %__MODULE__{
          elements_left: non_neg_integer(),
          removals_left: non_neg_integer(),
          tracks_left: non_neg_integer(),
          track_pieces_left: non_neg_integer(),
          patches: [VideoMetadata.patch()]
        }

  @doc "A walk that has seen nothing yet."
  @spec new() :: t()
  def new do
    %__MODULE__{
      elements_left: @max_elements,
      removals_left: @max_removals,
      tracks_left: @max_tracks,
      track_pieces_left: @max_track_pieces
    }
  end

  @doc "Counts one structure read, or `count` entries of a table about to be."
  @spec step(t(), non_neg_integer()) :: {:ok, t()} | {:error, :too_many_elements}
  def step(walk, count \\ 1)

  def step(%__MODULE__{elements_left: left} = walk, count) when count <= left,
    do: {:ok, %{walk | elements_left: left - count}}

  def step(%__MODULE__{}, _count), do: {:error, :too_many_elements}

  @doc "Counts one track, whose details are held until the walk is over."
  @spec track(t()) :: {:ok, t()} | {:error, :too_many_elements}
  def track(%__MODULE__{tracks_left: 0}), do: {:error, :too_many_elements}
  def track(%__MODULE__{tracks_left: left} = walk), do: {:ok, %{walk | tracks_left: left - 1}}

  @doc """
  Records the `patches` that remove one structure, or part of one. They are
  applied ahead of every patch recorded earlier.
  """
  @spec remove(t(), [VideoMetadata.patch()]) :: {:ok, t()} | {:error, :too_many_elements}
  def remove(%__MODULE__{} = walk, []), do: {:ok, walk}
  def remove(%__MODULE__{removals_left: 0}, _patches), do: {:error, :too_many_elements}

  def remove(%__MODULE__{removals_left: left} = walk, patches),
    do: {:ok, %{walk | removals_left: left - 1, patches: patches ++ walk.patches}}

  @doc """
  As `remove/2`, for one contiguous piece of a removed track's media data.
  There are far more of those than of any other structure, so they are counted
  apart.
  """
  @spec remove_piece(t(), [VideoMetadata.patch()]) :: {:ok, t()} | {:error, :too_many_elements}
  def remove_piece(%__MODULE__{track_pieces_left: 0}, _patches), do: {:error, :too_many_elements}

  def remove_piece(%__MODULE__{track_pieces_left: left} = walk, patches),
    do: {:ok, %{walk | track_pieces_left: left - 1, patches: patches ++ walk.patches}}
end
