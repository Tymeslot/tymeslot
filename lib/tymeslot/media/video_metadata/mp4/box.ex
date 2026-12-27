defmodule Tymeslot.Media.VideoMetadata.Mp4.Box do
  @moduledoc """
  Reads the boxes an MP4 file is built of, for
  `Tymeslot.Media.VideoMetadata.Mp4` and the modules below it.

  Every size comes from the file, so each is checked against the box's parent
  before anything is read by it: a box that overruns its parent, or is shorter
  than its own header, is `:malformed`.
  """

  alias Tymeslot.Media.VideoMetadata
  alias Tymeslot.Media.VideoMetadata.Walk

  @enforce_keys [:start, :payload, :end]
  defstruct [:start, :payload, :end]

  @typedoc "Where a box starts, where its contents do, and where it ends."
  @type t :: %__MODULE__{
          start: non_neg_integer(),
          payload: non_neg_integer(),
          end: non_neg_integer()
        }

  @doc """
  Reads the header of the box at `position`, which must end by `limit`.

  A box opens with a 32-bit size and its type. A size of 1 means a 64-bit
  size follows the type; 0 means the box runs to the end of its parent.
  """
  @spec header(VideoMetadata.reader(), non_neg_integer(), non_neg_integer()) ::
          {:ok, binary(), t()} | {:error, :malformed | term()}
  def header(read, position, limit) do
    case read.(position, 16) do
      {:ok, <<1::32, type::binary-size(4), size::64, _rest::binary>>} ->
        checked_header(type, 16, size, position, limit)

      {:ok, <<0::32, type::binary-size(4), _rest::binary>>} ->
        checked_header(type, 8, limit - position, position, limit)

      {:ok, <<size::32, type::binary-size(4), _rest::binary>>} ->
        checked_header(type, 8, size, position, limit)

      {:ok, _short} ->
        {:error, :malformed}

      :eof ->
        {:error, :malformed}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp checked_header(type, header_length, size, position, limit)
       when size >= header_length and position + size <= limit do
    {:ok, type,
     %__MODULE__{start: position, payload: position + header_length, end: position + size}}
  end

  defp checked_header(_type, _header_length, _size, _position, _limit), do: {:error, :malformed}

  @doc """
  Finds the boxes of the given `types` directly inside `parent`, by type. Each
  is one the format allows once, so a second is `:malformed`.
  """
  @spec children(VideoMetadata.reader(), t(), [binary()], Walk.t()) ::
          {:ok, %{binary() => t()}, Walk.t()} | {:error, :malformed | :too_many_elements | term()}
  def children(read, %__MODULE__{} = parent, types, walk),
    do: children(read, parent.payload, parent.end, types, walk, %{})

  defp children(_read, position, limit, _types, walk, found) when position == limit,
    do: {:ok, found, walk}

  defp children(read, position, limit, types, walk, found) do
    with {:ok, walk} <- Walk.step(walk),
         {:ok, type, box} <- header(read, position, limit),
         {:ok, found} <- collect(type in types, type, box, found) do
      children(read, box.end, limit, types, walk, found)
    end
  end

  defp collect(false, _type, _box, found), do: {:ok, found}
  defp collect(true, type, _box, found) when is_map_key(found, type), do: {:error, :malformed}
  defp collect(true, type, box, found), do: {:ok, Map.put(found, type, box)}

  @doc """
  Reads `length` bytes of the box's contents, from `offset` into them. Asking
  for more than the box holds is `:malformed`.
  """
  @spec contents(VideoMetadata.reader(), t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, binary()} | {:error, :malformed | term()}
  def contents(_read, %__MODULE__{} = box, offset, length)
      when box.payload + offset + length > box.end,
      do: {:error, :malformed}

  def contents(_read, _box, _offset, 0), do: {:ok, ""}

  def contents(read, box, offset, length) do
    case read.(box.payload + offset, length) do
      {:ok, bytes} when byte_size(bytes) == length -> {:ok, bytes}
      {:ok, _short} -> {:error, :malformed}
      :eof -> {:error, :malformed}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The patches that turn the box into a `free` one of the same size, with its
  contents zeroed. The type always follows the 32-bit size field, whichever
  form the size takes, so renaming it leaves the size, and every offset,
  intact.
  """
  @spec erase(t()) :: [VideoMetadata.patch()]
  def erase(%__MODULE__{} = box),
    do: [{box.start + 4, "free"}, {box.payload, {:zeros, box.end - box.payload}}]
end
