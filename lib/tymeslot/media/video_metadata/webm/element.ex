defmodule Tymeslot.Media.VideoMetadata.Webm.Element do
  @moduledoc """
  Reads the elements a WebM (Matroska) file is built of, and writes the `Void`
  ones that replace them, for `Tymeslot.Media.VideoMetadata.Webm` and the
  modules below it.

  An element is an ID, a size and its contents. Every size comes from the
  file, so each is checked against the end of whatever holds the element
  before anything is read by it.
  """

  import Bitwise

  alias Tymeslot.Media.VideoMetadata

  @void 0xEC

  # The longest element header: a 4-byte ID and an 8-byte size.
  @max_header_bytes 12

  # The longest unsigned integer, and the longest variable-length one.
  @max_integer_bytes 8

  @type header ::
          {:ok, id :: pos_integer(), header_length :: pos_integer(),
           data_size :: non_neg_integer() | :unknown}

  @type error :: {:error, :malformed | term()}

  @doc """
  Reads the header of the element at `position`, which must end by `limit`.
  """
  @spec header(VideoMetadata.reader(), non_neg_integer(), non_neg_integer()) :: header() | error()
  def header(read, position, limit) do
    with {:ok, bytes} <- read(read, position, @max_header_bytes),
         do: parse_header(bytes, position, limit)
  end

  @doc """
  Reads an element's contents as an unsigned integer. The format allows up to
  8 bytes, and none for zero.
  """
  @spec unsigned(VideoMetadata.reader(), non_neg_integer(), non_neg_integer() | :unknown) ::
          {:ok, non_neg_integer()} | error()
  def unsigned(_read, _payload, 0), do: {:ok, 0}

  def unsigned(read, payload, data_size) when data_size in 1..@max_integer_bytes do
    case read(read, payload, data_size) do
      {:ok, bytes} when byte_size(bytes) == data_size -> {:ok, :binary.decode_unsigned(bytes)}
      {:ok, _short} -> {:error, :malformed}
      {:error, reason} -> {:error, reason}
    end
  end

  def unsigned(_read, _payload, _data_size), do: {:error, :malformed}

  @doc """
  Reads the variable-length integer that opens an element's contents.
  """
  @spec leading_vint(VideoMetadata.reader(), non_neg_integer(), non_neg_integer()) ::
          {:ok, non_neg_integer()} | error()
  def leading_vint(_read, _payload, 0), do: {:error, :malformed}

  def leading_vint(read, payload, data_size) do
    with {:ok, bytes} <- read(read, payload, min(data_size, @max_integer_bytes)),
         {:ok, length} <- vint_length(bytes, @max_integer_bytes),
         <<raw::size(^length * 8), _rest::binary>> <- bytes do
      {:ok, raw &&& (1 <<< (length * 7)) - 1}
    else
      {:error, reason} -> {:error, reason}
      _short -> {:error, :malformed}
    end
  end

  defp read(read, position, length) do
    case read.(position, length) do
      {:ok, bytes} -> {:ok, bytes}
      :eof -> {:error, :malformed}
      {:error, reason} -> {:error, reason}
    end
  end

  # An ID is a variable-length integer read with its length marker kept; a
  # size is one read with the marker removed, all value bits set meaning
  # "unknown".
  defp parse_header(bytes, position, limit) do
    with {:ok, id_length} <- vint_length(bytes, 4),
         <<id::size(^id_length * 8), size_bytes::binary>> <- bytes,
         {:ok, size_length} <- vint_length(size_bytes, 8),
         <<raw_size::size(^size_length * 8), _rest::binary>> <- size_bytes do
      header_length = id_length + size_length
      data_size = data_size(raw_size, size_length)
      checked_header(id, header_length, data_size, position, limit)
    else
      _malformed -> {:error, :malformed}
    end
  end

  # The length is one more than the number of leading zero bits in the first
  # byte: 0b1xxxxxxx is one byte long, 0b01xxxxxx two, and so on.
  defp vint_length(<<first, _rest::binary>>, max_length) do
    case Enum.find(1..max_length, &(first >= 0x100 >>> &1)) do
      nil -> {:error, :malformed}
      length -> {:ok, length}
    end
  end

  defp vint_length(<<>>, _max_length), do: {:error, :malformed}

  defp data_size(raw_size, length) do
    value_bits = length * 7
    value = raw_size &&& (1 <<< value_bits) - 1

    if value == (1 <<< value_bits) - 1, do: :unknown, else: value
  end

  defp checked_header(id, header_length, :unknown, position, limit)
       when position + header_length <= limit,
       do: {:ok, id, header_length, :unknown}

  defp checked_header(id, header_length, data_size, position, limit)
       when is_integer(data_size) and position + header_length + data_size <= limit,
       do: {:ok, id, header_length, data_size}

  defp checked_header(_id, _header_length, _data_size, _position, _limit),
    do: {:error, :malformed}

  @doc """
  The patches that put a `Void` element over exactly `start..element_end`: the
  one-byte Void ID, then a size written in the fewest bytes that make the
  lengths add up, then zeros.
  """
  @spec void(non_neg_integer(), non_neg_integer()) :: [VideoMetadata.patch()]
  def void(start, element_end) do
    total = element_end - start
    header = <<@void>> <> void_size(total)

    [{start, header}, {start + byte_size(header), {:zeros, total - byte_size(header)}}]
  end

  defp void_size(total) do
    size_length =
      Enum.find(1..8, fn length ->
        value = total - 1 - length
        value >= 0 and value < (1 <<< (length * 7)) - 1
      end)

    <<0::size(size_length - 1), 1::1, total - 1 - size_length::size(size_length * 7)>>
  end
end
