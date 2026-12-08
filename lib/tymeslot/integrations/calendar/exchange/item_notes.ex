defmodule Tymeslot.Integrations.Calendar.Exchange.ItemNotes do
  @moduledoc """
  The notes of one Exchange item (its `t:Body`), read from the server as plain
  text and turned into HTML for an item that holds them so.

  The sync leaves bodies out, since they run to tens of kilobytes each and the
  grid shows none, so a write that would otherwise lose an item's notes reads
  them here first.

  They are read in the form the server holds them, not asked for as text:
  grommunio converts nothing, and answers the text of notes written as HTML,
  as Outlook's are, with an empty body and no error.
  """

  # Only the sigil: every xpath goes through `Soap.xpath/2,3`, which binds the
  # EWS namespace prefixes onto the spec and onto every subspec.
  import SweetXml, only: [sigil_x: 2]

  alias Plug.HTML
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Exchange.Client
  alias Tymeslot.Integrations.Calendar.Exchange.ClientConfig
  alias Tymeslot.Integrations.Calendar.Exchange.Requests
  alias Tymeslot.Integrations.Calendar.Exchange.Soap

  # In escaped text, where the only entity an address holds is its ampersand.
  # Punctuation at the end belongs to the sentence.
  @web_address ~r{https?://(?:&amp;|[^\s&])*(?:&amp;|[^\s&.,;:!?)])}u
  @link ~r/<a\b[^>]*?\bhref=(["'])(.*?)\1[^>]*>(.*?)<\/a>/iu

  @doc """
  The item's notes, `nil` when it has none. `{:error, :item_not_returned}`
  when the server claims success without answering the item, which says
  nothing about its notes.
  """
  @spec fetch(CalendarIntegrationSchema.t() | map(), String.t()) ::
          {:ok, String.t() | nil} | {:error, term()}
  def fetch(integration, item_id) do
    with {:ok, {type, body}} <- fetch_body(integration, item_id) do
      case type |> plain_text(body) |> String.trim() do
        "" -> {:ok, nil}
        notes -> {:ok, notes}
      end
    end
  end

  @doc "Whether the server holds the item's notes as HTML."
  @spec html?(CalendarIntegrationSchema.t() | map(), String.t()) ::
          {:ok, boolean()} | {:error, term()}
  def html?(integration, item_id) do
    with {:ok, {type, _body}} <- fetch_body(integration, item_id), do: {:ok, type == "HTML"}
  end

  @doc """
  Plain-text `notes` as an HTML document, with their web addresses as links.
  A document without text stands for no notes.
  """
  @spec to_html(String.t() | nil) :: String.t()
  def to_html(notes) do
    body =
      (notes || "")
      |> HTML.html_escape()
      |> String.replace(@web_address, ~S(<a href="\0">\0</a>))
      |> String.replace(~r/\r?\n/, "<br>")

    "<html><body>#{body}</body></html>"
  end

  defp fetch_body(integration, item_id) do
    with {:ok, doc} <- Client.call(ClientConfig.new(integration), Requests.get_item_body(item_id)),
         {:ok, messages} <- Soap.require_success(doc, "GetItemResponseMessage") do
      case Enum.flat_map(messages, &Soap.xpath(&1, ~x"./m:Items/t:CalendarItem"l)) do
        [item | _rest] -> {:ok, body(item)}
        [] -> {:error, :item_not_returned}
      end
    end
  end

  defp body(item),
    do: {Soap.text(item, ~x"./t:Body/@BodyType"), Soap.text(item, ~x"./t:Body/text()") || ""}

  defp plain_text("HTML", html) do
    html
    |> String.replace(~r/<!--.*?-->|<(head|style)\b.*?<\/\1>/isu, "")
    |> String.replace(~r/\s+/u, " ")
    |> then(
      &Regex.replace(@link, &1, fn _link, _quote, href, label -> link_text(href, label) end)
    )
    |> String.replace(~r/<br\b[^>]*>|<\/(p|div|li|tr|h[1-6])>/i, "\n")
    |> HtmlSanitizeEx.strip_tags()
    |> unescape()
  end

  defp plain_text(_text, text), do: String.replace(text, "\r\n", "\n")

  # A link's address goes with its tag, so it is put in the text, the way
  # Outlook does it, unless the text already says it.
  defp link_text(href, label) do
    address = String.replace_prefix(href, "mailto:", "")

    if address == "" or String.starts_with?(address, "#") or String.contains?(label, address),
      do: label,
      else: "#{label} &lt;#{address}&gt;"
  end

  # `strip_tags/1` answers HTML, with these three still escaped. The ampersand
  # goes last, or "&amp;lt;" would become "<".
  defp unescape(text) do
    text
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&amp;", "&")
  end
end
