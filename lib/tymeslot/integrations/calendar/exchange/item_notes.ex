defmodule Tymeslot.Integrations.Calendar.Exchange.ItemNotes do
  @moduledoc """
  Reads the notes of one Exchange item (its `t:Body`) from the server.

  The sync leaves bodies out, since they run to tens of kilobytes each and the
  grid shows none, so a write that would otherwise lose an item's notes reads
  them here first.

  The notes are asked for as plain text, the form they are written in. A
  server that answers with HTML all the same has its markup taken off.
  """

  # Only the sigil: every xpath goes through `Soap.xpath/2,3`, which binds the
  # EWS namespace prefixes onto the spec and onto every subspec.
  import SweetXml, only: [sigil_x: 2]

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Exchange.Client
  alias Tymeslot.Integrations.Calendar.Exchange.ClientConfig
  alias Tymeslot.Integrations.Calendar.Exchange.Requests
  alias Tymeslot.Integrations.Calendar.Exchange.Soap

  @doc """
  The item's notes, `nil` when it has none. `{:error, :item_not_returned}`
  when the server claims success without answering the item, which says
  nothing about its notes.
  """
  @spec fetch(CalendarIntegrationSchema.t() | map(), String.t()) ::
          {:ok, String.t() | nil} | {:error, term()}
  def fetch(integration, item_id) do
    with {:ok, doc} <- Client.call(ClientConfig.new(integration), Requests.get_item_body(item_id)),
         {:ok, messages} <- Soap.require_success(doc, "GetItemResponseMessage") do
      case Enum.flat_map(messages, &Soap.xpath(&1, ~x"./m:Items/t:CalendarItem"l)) do
        [item | _rest] -> {:ok, notes(item)}
        [] -> {:error, :item_not_returned}
      end
    end
  end

  defp notes(item) do
    text = Soap.text(item, ~x"./t:Body/text()") || ""

    case item |> Soap.text(~x"./t:Body/@BodyType") |> plain_text(text) |> String.trim() do
      "" -> nil
      notes -> notes
    end
  end

  defp plain_text("HTML", html) do
    html
    |> String.replace(~r/<(head|style)\b.*?<\/\1>/is, "")
    |> String.replace(~r/\s+/, " ")
    |> String.replace(~r/<br\b[^>]*>|<\/(p|div|li|tr|h[1-6])>/i, "\n")
    |> HtmlSanitizeEx.strip_tags()
    |> unescape()
  end

  defp plain_text(_text, text), do: String.replace(text, "\r\n", "\n")

  # `strip_tags/1` answers HTML, with these three still escaped. The ampersand
  # goes last, or "&amp;lt;" would become "<".
  defp unescape(text) do
    text
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&amp;", "&")
  end
end
