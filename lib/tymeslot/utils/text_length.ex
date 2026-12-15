defmodule Tymeslot.Utils.TextLength do
  @moduledoc """
  Measures and shortens text in codepoints, the unit both a `varchar(n)`
  column and `Ecto.Changeset.validate_length/3` count in.

  `String.length/1` and `String.slice/3` count graphemes, and one grapheme can
  be many codepoints (a family emoji is seven), so text cut with them can still
  be over the limit it was cut for. Shorten with `cut/2` any text whose length
  is validated or stored afterwards.
  """

  @doc """
  The length of `text` in codepoints.

  ## Examples

      iex> Tymeslot.Utils.TextLength.count("café")
      4

      iex> Tymeslot.Utils.TextLength.count("👨‍👩‍👧‍👦")
      7
  """
  @spec count(String.t()) :: non_neg_integer()
  def count(text) when is_binary(text), do: text |> String.codepoints() |> length()

  @doc """
  The longest start of `text` that is at most `max` codepoints and ends on a
  whole grapheme, so an emoji or an accented letter is kept or dropped, never
  split.

  ## Examples

      iex> Tymeslot.Utils.TextLength.cut("Quarterly review", 9)
      "Quarterly"

      iex> Tymeslot.Utils.TextLength.cut("Hi 👨‍👩‍👧‍👦", 9)
      "Hi "
  """
  @spec cut(String.t(), non_neg_integer()) :: String.t()
  def cut(text, max) when is_binary(text) and is_integer(max) and max >= 0 do
    if byte_size(text) <= max,
      do: text,
      else: binary_part(text, 0, fitting_bytes(text, max, 0))
  end

  defp fitting_bytes(text, room, size) do
    with {grapheme, rest} <- String.next_grapheme(text),
         length when length <= room <- count(grapheme) do
      fitting_bytes(rest, room - length, size + byte_size(grapheme))
    else
      _end_or_full -> size
    end
  end
end
