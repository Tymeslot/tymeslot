defmodule Tymeslot.Integrations.Calendar.CalDAV.CalendarOwnership do
  @moduledoc """
  Whether a calendar the account can write to is the account's own, asked of the
  server before something is deleted there that the account may have no business
  deleting: a colleague's copy of an event has the event's UID.

  Where a calendar is listed does not say whose it is. Nextcloud and sabre/dav
  put one that somebody shares with the account into the account's own calendar
  home, with nothing in its listing to tell it by. So it is the account's own only
  when the server says both:

    * its `DAV:owner` (RFC 3744 §5.1) is the account's principal
      (`DAV:current-user-principal`, RFC 5397);
    * it is not one shared with the account, which sabre/dav gives the account as
      its owner: neither its `resourcetype` nor its `DAV:share-access` says so.

  A server that says less leaves it unproven.
  """

  import SweetXml, only: [sigil_x: 2]

  alias Tymeslot.Integrations.Calendar.CalDAV.Base
  alias Tymeslot.Integrations.Calendar.CalDAV.Http
  alias Tymeslot.Integrations.Calendar.CalDAV.UrlBuilder
  alias Tymeslot.Integrations.Calendar.CalDAV.XmlHandler
  alias Tymeslot.Integrations.Calendar.Utils.SafeXml
  alias Tymeslot.Utils.UriUtils

  @properties [:owner, :current_user_principal, :resourcetype, :share_access]

  @doc "Asks the server whose calendar the one at `path` is."
  @spec ask(Base.client(), String.t()) :: :own | :unproven | {:error, term()}
  def ask(client, path) do
    with {:ok, %Req.Response{body: body}} <-
           Http.propfind(
             UrlBuilder.build_calendar_url(client.base_url, path),
             client.username,
             client.password,
             body: XmlHandler.build_propfind_request(properties: @properties),
             depth: "0",
             max_attempts: 1
           ) do
      if own?(client, body), do: :own, else: :unproven
    end
  end

  defp own?(client, body) do
    case SafeXml.parse(body) do
      {:ok, doc} -> owned?(client, doc) and not shared?(doc)
      {:error, _reason} -> false
    end
  end

  defp owned?(client, doc) do
    owners = hrefs(client, doc, ~x"//*[local-name()='owner']/*[local-name()='href']/text()"sl)

    account =
      hrefs(
        client,
        doc,
        ~x"//*[local-name()='current-user-principal']/*[local-name()='href']/text()"sl
      )

    match?([_principal], owners) and owners == account
  end

  defp shared?(doc) do
    Enum.any?(
      [
        ~x"//*[local-name()='resourcetype']/*[local-name()='shared']"l,
        ~x"//*[local-name()='share-access']/*[local-name()='read' or local-name()='read-write' or local-name()='no-access']"l
      ],
      &(SafeXml.xpath(doc, &1) != [])
    )
  end

  # A server is free to spell one principal as a path or as a URL, encoded or
  # not, and with or without the slash at its end.
  defp hrefs(client, doc, xpath) do
    doc
    |> SafeXml.xpath(xpath)
    |> Enum.map(fn href ->
      client.base_url
      |> UrlBuilder.build_calendar_url(String.trim(href))
      |> UriUtils.safe_decode()
      |> String.trim_trailing("/")
    end)
    |> Enum.uniq()
  end
end
