defmodule Tymeslot.Integrations.Calendar.CalDAV.ProxyDiscovery do
  @moduledoc """
  Finds the calendars other people delegated to the connected CalDAV account,
  through the calendarserver.org proxy extension (Nextcloud and Baïkal, both
  sabre/dav; Zimbra with Apple iCal delegation).

  The account's own principal names, under `calendar-proxy-write-for` and
  `calendar-proxy-read-for`, the principals that made it their delegate. Each
  delegator's calendars stay in the delegator's own calendar home, which the
  delegate's credentials can list. Every href resolves against the
  integration's own origin, like the rest of discovery, so the calendars
  found here are written through the same path as the account's own.

  Best-effort throughout: a server without the extension, or any step that
  fails, yields no delegated calendars for that step, and the account's own
  calendars come back exactly as they were.
  """

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalDAV.{Base, Http, UrlBuilder, XmlHandler}
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Utils.UriUtils

  require Logger

  # Each delegator costs two requests, made one after the other while the
  # account owner waits on discovery.
  @max_delegators 20

  @doc """
  `own` followed by the calendars delegated to the account, given the lookup
  of its own principal. A failed lookup leaves `own` as it is.

  A calendar already in `own` is not listed again: one shared into the
  account's own home and also reachable through a delegation appears once, as
  the account's own.
  """
  @spec with_delegated(Base.client(), {:ok, String.t()} | {:error, term()}, [CalendarEntry.t()]) ::
          [CalendarEntry.t()]
  def with_delegated(_client, {:error, reason}, own) do
    log_skipped(:principal, reason)
    own
  end

  def with_delegated(client, {:ok, principal_href}, own) do
    client
    |> delegated_calendars(principal_href)
    |> Enum.reduce(Enum.reverse(own), fn entry, listed ->
      if Enum.any?(listed, &same_calendar?(client, &1, entry)),
        do: listed,
        else: [entry | listed]
    end)
    |> Enum.reverse()
  end

  defp delegated_calendars(client, principal_href) do
    case delegators(client, principal_href) do
      {:ok, delegators} ->
        delegators
        |> Enum.reject(fn {href, _access} -> same_href?(client, href, principal_href) end)
        |> Enum.take(@max_delegators)
        |> Enum.flat_map(&delegator_calendars(client, &1))

      {:error, reason} ->
        log_skipped(:proxy_for, reason)
        []
    end
  end

  # Write delegators first, so the cap drops read-only ones before writable
  # ones.
  defp delegators(client, principal_href) do
    with {:ok, %Req.Response{body: body}} <-
           propfind(client, principal_href, [:calendar_proxy_write_for, :calendar_proxy_read_for]),
         {:ok, %{write: write, read: read}} <- XmlHandler.parse_proxy_for(body) do
      {:ok, Enum.map(write, &{&1, :write}) ++ Enum.map(read, &{&1, :read})}
    end
  end

  defp delegator_calendars(client, {principal_href, access}) do
    with {:ok, %Req.Response{body: principal_xml}} <-
           propfind(client, principal_href, [
             :displayname,
             :calendar_home_set,
             :calendar_user_address_set
           ]),
         {:ok, home_href} <- XmlHandler.parse_calendar_home_set(principal_xml),
         {:ok, %Req.Response{body: listing}} <-
           Http.propfind(
             UrlBuilder.build_calendar_url(client.base_url, home_href),
             client.username,
             client.password,
             max_attempts: 1
           ),
         {:ok, calendars} <- XmlHandler.parse_calendar_discovery(listing) do
      owner = owner(principal_xml, principal_href)
      Enum.map(calendars, &attribute(&1, owner, access))
    else
      {:error, reason} ->
        log_skipped(:delegator, reason)
        []
    end
  end

  # A server is free to report write privileges on a read delegator's
  # calendars; the delegation is the narrower grant, so it wins.
  defp attribute(entry, owner, :write), do: Map.merge(entry, owner)
  defp attribute(entry, owner, :read), do: %{Map.merge(entry, owner) | read_only: true}

  defp owner(principal_xml, principal_href) do
    name =
      case XmlHandler.parse_displayname(principal_xml) do
        {:ok, name} -> name
        {:error, _reason} -> last_segment(principal_href)
      end

    address =
      case XmlHandler.parse_calendar_user_address_set(principal_xml) do
        {:ok, [address | _rest]} -> address
        {:error, _reason} -> nil
      end

    %{owner_name: name, owner_address: address}
  end

  defp last_segment(href) do
    case String.split(href, "/", trim: true) do
      [] -> href
      segments -> segments |> List.last() |> UriUtils.safe_decode()
    end
  end

  defp propfind(client, href, properties) do
    Http.propfind(
      UrlBuilder.build_calendar_url(client.base_url, href),
      client.username,
      client.password,
      body: XmlHandler.build_propfind_request(properties: properties),
      depth: "0",
      max_attempts: 1
    )
  end

  defp same_calendar?(client, a, b), do: same_href?(client, a.path, b.path)

  defp same_href?(client, a, b) do
    UriUtils.uri_safe_match?(
      UrlBuilder.build_calendar_url(client.base_url, a),
      UrlBuilder.build_calendar_url(client.base_url, b)
    )
  end

  # The reason only: hrefs name the people involved and calendar names are
  # theirs, so neither is logged. A 401 here is not read as rejected
  # credentials: the account's own calendars were just listed with them.
  defp log_skipped(step, reason) do
    Logger.info("CalDAV delegated calendars skipped",
      step: step,
      reason: LogFormat.reason(reason)
    )
  end
end
