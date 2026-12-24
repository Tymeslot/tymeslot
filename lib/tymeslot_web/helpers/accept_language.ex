defmodule TymeslotWeb.Helpers.AcceptLanguage do
  @moduledoc """
  Reads the language tags of a request's `Accept-Language` header.

  The tags come back as sent (`en-US`), not matched against any locale:
  `Tymeslot.Locales.normalize/1` and `Tymeslot.Locales.resolve/3` do that. The
  header is untrusted, so its length, its number of tags and each tag's length
  are capped.
  """

  import Plug.Conn, only: [get_req_header: 2]

  # Generous for any real language tag (BCP 47 tags in the wild stay well
  # under this); a longer one in the header is dropped unread.
  @max_tag_length 35
  @max_header_length 1000
  @max_tags_count 20

  @doc """
  The header's language tags, highest weight first; ties keep header order.

  `{:ok, []}` when the header is absent, and `{:error, header}` when it is
  oversized or not valid UTF-8, for the caller to log or ignore.
  """
  @spec tags(Plug.Conn.t()) :: {:ok, [String.t()]} | {:error, binary()}
  def tags(conn) do
    case get_req_header(conn, "accept-language") do
      [header | _rest] -> parse(header)
      [] -> {:ok, []}
    end
  end

  defp parse(header) do
    if byte_size(header) <= @max_header_length and String.valid?(header) do
      tags =
        header
        |> String.split(",")
        |> Enum.take(@max_tags_count)
        |> Enum.flat_map(&parse_language_range/1)
        |> Enum.sort_by(fn {_tag, weight} -> weight end, :desc)
        |> Enum.map(fn {tag, _weight} -> tag end)
        |> Enum.filter(&(byte_size(&1) <= @max_tag_length))

      {:ok, tags}
    else
      {:error, header}
    end
  end

  # RFC 9110: `language-range weight`, where
  # `weight = OWS ";" OWS "q=" qvalue`. A weight of 0 means "not acceptable",
  # so such a range is dropped rather than ranked last.
  defp parse_language_range(range) do
    case range |> String.split(";") |> Enum.map(&String.trim/1) do
      [tag] -> weighted(tag, 1.0)
      [tag, weight] -> weighted(tag, parse_qvalue(weight))
      _malformed -> []
    end
  end

  defp weighted(tag, weight) when is_float(weight) and weight > 0.0 and tag != "",
    do: [{tag, weight}]

  defp weighted(_tag, _weight), do: []

  # The "q" is case-insensitive; the qvalue must lie in 0..1.
  defp parse_qvalue(<<q, "=", value::binary>>) when q in [?q, ?Q] do
    case Float.parse(value) do
      {weight, ""} when weight >= 0.0 and weight <= 1.0 -> weight
      _invalid -> nil
    end
  end

  defp parse_qvalue(_weight), do: nil
end
