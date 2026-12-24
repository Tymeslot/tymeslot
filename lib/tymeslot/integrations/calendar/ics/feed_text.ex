defmodule Tymeslot.Integrations.Calendar.Ics.FeedText do
  @moduledoc """
  Turns the bytes of a published feed into text PostgreSQL stores: valid UTF-8
  without null bytes.

  RFC 5545 makes UTF-8 the default, but publishers send older encodings, with
  or without saying so, and one character PostgreSQL refuses fails the save of
  every event in the feed. The document is cleaned as a whole, before it is
  parsed, because any property can carry such text: a uid or an attendee's name
  as well as a summary.

  A document may be megabytes long and crafted to be costly, so it is walked
  byte by byte: replacing by pattern would list every match first, at a hundred
  times the document's size.

  Publishers that fold long lines by counting bytes can break one inside a
  character. The two halves are joined first, or every such feed would look
  like one in another encoding.

  A byte order mark settles the encoding. Without one, a document that is valid
  UTF-8 is read as that whatever its publisher declares, since text in another
  encoding is almost never valid UTF-8 by accident. Anything else is UTF-8 with
  broken characters where the publisher declares UTF-8, or where more of its
  characters beyond ASCII are whole ones than not: servers name no encoding, or
  a default that is wrong, and one character cut short must not garble all the
  others. A document that is neither is Windows-1252. That also covers ISO-8859-1, of which it is a superset in
  practice, and is the usual encoding of a publisher that names none. An
  encoding it does not cover, such as ISO-8859-2, comes out with some letters
  wrong and every event's time right.
  """

  # What Windows-1252 has at the bytes where ISO-8859-1 has control characters.
  # Five of them stand for nothing (0x81, 0x8D, 0x8F, 0x90 and 0x9D).
  @windows_1252 "€�‚ƒ„…†‡ˆ‰Š‹Œ�Ž��‘’“”•–—˜™š›œ�žŸ"
                |> String.graphemes()
                |> List.to_tuple()

  # What follows the first byte of a UTF-8 character.
  defguardp is_continuation(byte) when byte in 0x80..0xBF

  defguardp is_blank(byte) when byte in [?\s, ?\t]

  @doc "The text of `body`, sent with `content_type` (its header, or nil)."
  @spec clean(binary(), String.t() | nil) :: String.t()
  def clean(body, content_type) do
    case :unicode.bom_to_encoding(body) do
      # What Erlang answers for a document without a byte order mark.
      {:latin1, 0} -> body |> without_null_bytes() |> to_utf8(charset(content_type))
      {:utf8, size} -> body |> after_mark(size) |> without_null_bytes() |> to_utf8("utf-8")
      {encoding, size} -> body |> after_mark(size) |> decode(encoding) |> without_null_bytes()
    end
  end

  defp after_mark(body, size), do: binary_part(body, size, byte_size(body) - size)

  # Text that breaks off or turns invalid ends there. A calendar cut short has
  # no end line, so the parser refuses it rather than reading it as the whole.
  defp decode(text, encoding) do
    case :unicode.characters_to_binary(text, encoding) do
      decoded when is_binary(decoded) -> decoded
      {_error_or_incomplete, decoded, _rest} -> decoded
    end
  end

  defp without_null_bytes(text) do
    if :binary.match(text, <<0>>) == :nomatch,
      do: text,
      else: for(<<byte <- text>>, byte != 0, into: <<>>, do: <<byte>>)
  end

  defp to_utf8(text, charset) do
    if String.valid?(text),
      do: text,
      else: text |> join_folded_characters(false, <<>>) |> repair(charset)
  end

  # Drops the line folds (RFC 5545 §3.1) between two bytes of one character.
  # `inside?` says whether the byte before `text` can be followed by another
  # of the same character.
  defp join_folded_characters(<<"\r\n", blank, byte, rest::binary>>, true, joined)
       when is_blank(blank) and is_continuation(byte),
       do: join_folded_characters(rest, true, <<joined::binary, byte>>)

  defp join_folded_characters(<<line_end, blank, byte, rest::binary>>, true, joined)
       when line_end in [?\r, ?\n] and is_blank(blank) and is_continuation(byte),
       do: join_folded_characters(rest, true, <<joined::binary, byte>>)

  defp join_folded_characters(<<byte, rest::binary>>, _inside?, joined),
    do: join_folded_characters(rest, byte >= 0x80, <<joined::binary, byte>>)

  defp join_folded_characters(<<>>, _inside?, joined), do: joined

  defp repair(text, charset) do
    cond do
      String.valid?(text) -> text
      charset in ["utf-8", "utf8"] or mostly_utf8?(text, 0, 0) -> String.replace_invalid(text)
      true -> from_windows_1252(text)
    end
  end

  # An accented letter of an older encoding is a byte no other follows, and so
  # a broken character here. Two that happen to make a whole one, such as a
  # capital É before a closing guillemet, are rare beside those.
  defp mostly_utf8?(<<byte, rest::binary>>, whole, broken) when byte < 0x80,
    do: mostly_utf8?(rest, whole, broken)

  defp mostly_utf8?(<<_character::utf8, rest::binary>>, whole, broken),
    do: mostly_utf8?(rest, whole + 1, broken)

  defp mostly_utf8?(<<_byte, rest::binary>>, whole, broken),
    do: rest |> after_continuations() |> mostly_utf8?(whole, broken + 1)

  defp mostly_utf8?(<<>>, whole, broken), do: whole > broken

  # A character cut short is one broken character, however many of its bytes
  # are left.
  defp after_continuations(<<byte, rest::binary>>) when is_continuation(byte),
    do: after_continuations(rest)

  defp after_continuations(text), do: text

  defp from_windows_1252(text),
    do: for(<<byte <- text>>, into: <<>>, do: windows_1252_character(byte))

  defp windows_1252_character(byte) when byte in 0x80..0x9F,
    do: elem(@windows_1252, byte - 0x80)

  defp windows_1252_character(byte), do: <<byte::utf8>>

  defp charset(nil), do: nil

  defp charset(content_type) do
    case Regex.run(~r/;\s*charset\s*=\s*"?([^\s";]+)/i, content_type) do
      [_match, charset] -> String.downcase(charset)
      nil -> nil
    end
  end
end
