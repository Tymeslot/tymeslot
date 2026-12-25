defmodule Tymeslot.Integrations.Calendar.CalDAV.XmlHandler do
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalDAV.Base, as: CalDAVBase
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Integrations.Calendar.Utils.SafeXml
  alias Tymeslot.Integrations.Calendar.Utils.XmlEscape
  alias Tymeslot.Utils.UriUtils

  @moduledoc """
  Secure XML parsing and building for CalDAV operations.

  Responses are parsed through `Utils.SafeXml`, which refuses DTDs (so no
  entity expansion) and keeps every name a binary, so a hostile server cannot
  grow the atom table. Values are read with namespace-agnostic xpaths.
  """

  import SweetXml, only: [sigil_x: 2, transform_by: 2]
  require Logger

  @typedoc "A parsed CalDAV event held by a `t:listing/0`."
  @type parsed_event :: %{
          required(:uid) => String.t(),
          required(:href) => String.t(),
          required(:etag) => String.t() | nil,
          required(:summary) => String.t() | nil,
          required(:description) => String.t() | nil,
          required(:location) => String.t() | nil,
          required(:attendees) => list(%{String.t() => String.t() | nil}),
          required(:recurrence_rule) => String.t() | nil,
          required(:recurrence_id) => String.t() | nil,
          required(:exdates) => list(),
          required(:start_time) => DateTime.t() | Date.t(),
          required(:end_time) => DateTime.t() | Date.t() | nil,
          required(:transparency) => String.t() | nil,
          required(:raw_ical) => String.t() | nil
        }

  @typedoc """
  What a listing answered: the events that could be read, the hrefs of the
  resources read whole, and the hrefs of the ones that were not. A resource
  is among the latter when any event in it could not be read; the events
  beside that one are still listed, and it is among `skipped`, with its href
  and whatever could be read of it.
  """
  @type listing :: %{
          required(:events) => [parsed_event()],
          required(:skipped) => [map()],
          required(:read_hrefs) => [String.t()],
          required(:unreadable_hrefs) => [String.t()]
        }

  @doc """
  Builds a PROPFIND request for calendar discovery.
  """
  @spec build_propfind_request(keyword()) :: String.t()
  def build_propfind_request(opts \\ []) do
    properties =
      Keyword.get(opts, :properties, [
        :displayname,
        :resourcetype,
        :calendar_color,
        :current_user_privilege_set,
        :supported_calendar_component_set
      ])

    prop_elements = Enum.map_join(properties, "\n", &build_prop_element/1)

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:prop>
        #{prop_elements}
      </d:prop>
    </d:propfind>
    """
  end

  @doc """
  Builds a calendar-query REPORT request for the resources whose VEVENT
  carries `uid` (RFC 4791, Section 7.8.6). `text-match` is a substring match,
  so the caller keeps only the events whose UID is `uid` itself.
  """
  @spec build_uid_query(String.t()) :: String.t()
  def build_uid_query(uid) do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:prop>
        <d:getetag/>
        <c:calendar-data/>
      </d:prop>
      <c:filter>
        <c:comp-filter name="VCALENDAR">
          <c:comp-filter name="VEVENT">
            <c:prop-filter name="UID">
              <c:text-match collation="i;octet">#{XmlEscape.escape(uid)}</c:text-match>
            </c:prop-filter>
          </c:comp-filter>
        </c:comp-filter>
      </c:filter>
    </c:calendar-query>
    """
  end

  @doc """
  Builds a calendar-query REPORT request for fetching events.
  """
  @spec build_calendar_query(DateTime.t(), DateTime.t()) :: String.t()
  def build_calendar_query(start_time, end_time) do
    start_str = format_caldav_datetime(start_time)
    end_str = format_caldav_datetime(end_time)

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:prop>
        <d:getetag/>
        <c:calendar-data/>
      </d:prop>
      <c:filter>
        <c:comp-filter name="VCALENDAR">
          <c:comp-filter name="VEVENT">
            <c:time-range start="#{start_str}" end="#{end_str}"/>
          </c:comp-filter>
        </c:comp-filter>
      </c:filter>
    </c:calendar-query>
    """
  end

  @doc """
  Builds a calendar-multiget REPORT request for the resources at `hrefs`
  (RFC 4791, Section 7.9), each named as the server named it.
  """
  @spec build_calendar_multiget([String.t()]) :: String.t()
  def build_calendar_multiget(hrefs) do
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <c:calendar-multiget xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
      <d:prop>
        <d:getetag/>
        <c:calendar-data/>
      </d:prop>
      #{Enum.map_join(hrefs, "\n  ", &"<d:href>#{XmlEscape.escape(&1)}</d:href>")}
    </c:calendar-multiget>
    """
  end

  @doc """
  Parses a calendar discovery response.

  Returns the discovered calendars as `CalendarEntry` structs, produced at
  this discovery boundary so every downstream caller reads a single
  canonical shape.
  """
  @spec parse_calendar_discovery(String.t(), keyword()) ::
          {:ok, [CalendarEntry.t()]} | {:error, String.t()}
  def parse_calendar_discovery(xml_body, opts \\ []) do
    # Parse with security limits
    doc = parse_with_security(xml_body, CalDAVBase.max_propfind_bytes())

    # Use namespace-agnostic approach for better compatibility
    # Different CalDAV servers use different namespace prefixes (C: vs c: vs cal:)
    calendars =
      doc
      |> SafeXml.xpath(
        ~x"//*[local-name()='response']"l,
        href: ~x"./*[local-name()='href']/text()"s,
        displayname: ~x".//*[local-name()='displayname']/text()"s,
        calendar_color: ~x".//*[local-name()='calendar-color']/text()"s,
        is_calendar:
          transform_by(
            ~x".//*[local-name()='resourcetype']/*[local-name()='calendar']",
            &(&1 != nil)
          ),
        component_names:
          ~x".//*[local-name()='supported-calendar-component-set']/*[local-name()='comp']/@name"sl,
        # Require an actual `<privilege>` child, not merely the element. A
        # server that does not implement RFC 3744 still echoes the property
        # NAME back inside a 404 `<propstat>` (RFC 4918 §9.1), and these
        # xpaths are not scoped to the 200 `<propstat>` — so matching the bare
        # element would read "privileges reported, none of them write" and
        # mark every calendar on such a server read-only.
        has_privilege_set:
          transform_by(
            ~x".//*[local-name()='current-user-privilege-set']/*[local-name()='privilege']",
            &(&1 != nil)
          ),
        # RFC 3744 §3.1 lets a server report the `DAV:all` aggregate, the
        # `DAV:write` aggregate, or only the leaves that `DAV:write`
        # aggregates. Any of them means the calendar is writable; matching
        # `write` alone marks a fully writable calendar read-only.
        has_write_privilege:
          transform_by(
            ~x".//*[local-name()='current-user-privilege-set']/*[local-name()='privilege']/*[local-name()='write' or local-name()='all' or local-name()='write-content' or local-name()='bind']",
            &(&1 != nil)
          ),
        # `DAV:read`, or the `DAV:all` aggregate holding it. A collection
        # shared for free/busy only (`CALDAV:read-free-busy`) answers the
        # calendar-query REPORT the sync and availability send with 403.
        has_read_privilege:
          transform_by(
            ~x".//*[local-name()='current-user-privilege-set']/*[local-name()='privilege']/*[local-name()='read' or local-name()='all']",
            &(&1 != nil)
          ),
        # `CALDAV:read-free-busy` alone: the calendar answers the RFC 4791
        # free-busy-query REPORT with its busy periods and nothing else.
        has_free_busy_privilege:
          transform_by(
            ~x".//*[local-name()='current-user-privilege-set']/*[local-name()='privilege']/*[local-name()='read-free-busy']",
            &(&1 != nil)
          )
      )
      |> Enum.filter(&include_calendar?/1)
      |> Enum.map(fn cal ->
        %CalendarEntry{
          id: cal.href,
          name: determine_calendar_name(cal),
          path: cal.href,
          color: cal.calendar_color,
          selected: Keyword.get(opts, :selected_default, false),
          read_only: read_only?(cal),
          free_busy_only: free_busy_only?(cal)
        }
      end)

    {:ok, calendars}
  rescue
    e ->
      Logger.error("XML parsing error", error: LogFormat.reason(e))
      {:error, "Failed to parse calendar discovery response"}
  end

  @doc """
  Parses a calendar-query or calendar-multiget response containing events.

  A resource whose calendar data is missing or is not iCalendar, or which
  holds a `VEVENT` without a readable UID or start, holds events that exist
  but are unknown. Its href is answered among `unreadable_hrefs`, so that the
  sync does not take its events for deleted, and the unreadable ones are
  logged once per response, with `log_context`. A resource that is iCalendar
  but holds no `VEVENT` was read, and is among `read_hrefs`.

  The answer is `{:error, :unreadable_calendar_data}` when the server listed
  resources and none of them was iCalendar, and when it cut the listing short
  (an error status for the calendar itself, 507 for one over its limits): the
  events it left out are not named, so nothing could tell them from deleted
  ones. An event that is iCalendar but malformed never fails the listing, as
  it would keep the whole calendar unread for as long as it exists.

  Options:

    * `:calendar_url` — the calendar asked. Some servers list it among its own
      events, as the only resource when there are none; it is then left out.
    * `:log_context` — metadata for the log line.
  """
  @spec parse_calendar_query(String.t(), keyword()) ::
          {:ok, listing()} | {:error, :unreadable_calendar_data | String.t()}
  def parse_calendar_query(xml_body, opts \\ []) do
    resources = listed_resources(xml_body, opts[:calendar_url])

    {parsed, unparsed} =
      resources
      |> Enum.map(&{&1, ICalParser.parse_with_skipped(&1.calendar_data)})
      |> Enum.split_with(&match?({_resource, {:ok, _events, _skipped}}, &1))

    {whole, partial} = Enum.split_with(parsed, &read_whole?/1)
    unreadable = unparsed ++ partial
    log_unreadable(unreadable, length(whole), Keyword.get(opts, :log_context, []))

    if (parsed == [] and unparsed != []) or cut_short?(resources, opts[:calendar_url]) do
      {:error, :unreadable_calendar_data}
    else
      {:ok,
       %{
         events: Enum.flat_map(parsed, &resource_events/1),
         skipped: Enum.flat_map(partial, &skipped_events/1),
         read_hrefs: hrefs_of(whole),
         unreadable_hrefs: hrefs_of(unreadable)
       }}
    end
  rescue
    e ->
      Logger.error("XML parsing error", error: LogFormat.reason(e))
      {:error, "Failed to parse calendar query response"}
  end

  defp read_whole?({_resource, {:ok, _events, skipped}}), do: skipped == []

  defp skipped_events({resource, {:ok, _events, skipped}}),
    do: Enum.map(skipped, &Map.put(&1, :href, String.trim(resource.href)))

  # Namespace-agnostic XPath throughout: CalDAV servers use many different
  # prefixes (D:, d:, none, C:, cal:), so only local-name() matches them all.
  defp listed_resources(xml_body, calendar_url) do
    xml_body
    |> parse_with_security(CalDAVBase.max_report_bytes())
    |> SafeXml.xpath(
      ~x"//*[local-name()='response']"l,
      href: ~x"./*[local-name()='href']/text()"s,
      etag: ~x".//*[local-name()='getetag']/text()"s,
      status: ~x"./*[local-name()='status']/text()"s,
      statuses: ~x".//*[local-name()='status']/text()"sl,
      calendar_data: ~x".//*[local-name()='calendar-data']/text()"s
    )
    |> Enum.reject(&calendar_itself?(&1, calendar_url))
  end

  @doc """
  Whether `resource`, one `response` of a multistatus, is the calendar at
  `calendar_url` rather than an event in it.

  A status of its own, outside a propstat, is the server's verdict on the
  request (507 for an answer cut short), so an entry with one is not.
  """
  @spec calendar_itself?(
          %{
            :href => String.t(),
            :status => String.t(),
            :calendar_data => String.t(),
            optional(atom()) => term()
          },
          String.t() | nil
        ) :: boolean()
  def calendar_itself?(%{status: ""} = resource, calendar_url),
    do: names_calendar?(resource, calendar_url)

  def calendar_itself?(_resource, _calendar_url), do: false

  # Whether the server answered for the calendar itself with an error: its
  # verdict on the listing as a whole, however many events stand beside it.
  # A 507 is that whatever href carries it, since the server may know the
  # calendar by another path than the one it was asked at. Only judged where
  # the calendar is known: a multiget names every resource it is asked for,
  # so its caller sees what is missing.
  defp cut_short?(_resources, nil), do: false

  defp cut_short?(resources, calendar_url) do
    Enum.any?(resources, fn resource ->
      case status_codes(%{statuses: [resource.status]}) do
        ["2" <> _success] -> false
        ["507"] -> true
        [_error] -> names_calendar?(resource, calendar_url)
        [] -> false
      end
    end)
  end

  defp names_calendar?(resource, calendar_url) when is_binary(calendar_url) do
    without_data?(resource) and
      UriUtils.uri_safe_match?(collection_path(resource.href), collection_path(calendar_url))
  end

  defp names_calendar?(_resource, _calendar_url), do: false

  defp collection_path(url) do
    with path when is_binary(path) <- URI.parse(String.trim(url)).path,
         do: String.trim_trailing(path, "/")
  end

  # One response, one calendar resource, but not one event: a recurring event's
  # resource holds the master VEVENT plus one per occurrence edited on its own,
  # in an order RFC 5545 does not fix, so every one of them is kept.
  defp resource_events({resource, {:ok, events, _skipped}}) do
    Enum.map(
      events,
      &Map.merge(&1, %{
        href: resource.href,
        etag: clean_etag(resource.etag),
        # Preserve the raw VCALENDAR body so it can be stored alongside
        # the parsed fields and re-parsed in place after a parser fix.
        # It is the whole resource, so every VEVENT in it carries the
        # same document.
        raw_ical: resource.calendar_data
      })
    )
  end

  defp log_unreadable([], _readable_count, _log_context), do: :ok

  # The counts, sizes and statuses tell a server that withholds the data from
  # one that sends something else. The bodies are the owner's calendar and are
  # never logged.
  defp log_unreadable(parsed, readable_count, log_context) do
    unreadable = Enum.map(parsed, &elem(&1, 0))

    Logger.warning(
      "CalDAV server returned resources without readable calendar data",
      Keyword.merge(log_context,
        response_count: readable_count + length(unreadable),
        unreadable_count: length(unreadable),
        without_data_count: Enum.count(unreadable, &without_data?/1),
        largest_unreadable_bytes:
          unreadable |> Enum.map(&byte_size(&1.calendar_data)) |> Enum.max(),
        unreadable_statuses: unreadable |> Enum.flat_map(&status_codes/1) |> Enum.uniq()
      )
    )
  end

  defp without_data?(%{calendar_data: data}), do: String.trim(data) == ""

  @doc """
  The hrefs of the resources a calendar-query response from `calendar_url`
  lists without any calendar data, in its order. A resource whose data is there
  but is not iCalendar is not among them: asking for it again brings the same.
  Nor is any resource of a listing the server cut short, which no request by
  href can complete.
  """
  @spec hrefs_without_data(String.t(), String.t()) :: [String.t()]
  def hrefs_without_data(xml_body, calendar_url) do
    resources = listed_resources(xml_body, calendar_url)

    if cut_short?(resources, calendar_url),
      do: [],
      else: resources |> Enum.filter(&without_data?/1) |> hrefs()
  end

  defp hrefs_of(parsed), do: parsed |> Enum.map(&elem(&1, 0)) |> hrefs()

  defp hrefs(resources) do
    resources
    |> Enum.map(&String.trim(&1.href))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  @doc """
  The hrefs of the resources a REPORT response gives calendar data for,
  whether or not that data is iCalendar.
  """
  @spec hrefs_with_data(String.t()) :: [String.t()]
  def hrefs_with_data(xml_body) do
    xml_body
    |> listed_resources(nil)
    |> Enum.reject(&without_data?/1)
    |> Enum.map(&String.trim(&1.href))
  end

  # Only the code of each status line, since the rest is free text.
  defp status_codes(%{statuses: statuses}) do
    Enum.flat_map(statuses, fn status ->
      case Regex.run(~r/\b[1-5]\d\d\b/, status) do
        [code] -> [code]
        nil -> []
      end
    end)
  end

  @doc """
  Parses the `current-user-principal` href from a PROPFIND response.

  Used for RFC 4791 CalDAV principal discovery: the href points to the
  principal resource from which `calendar-home-set` can be retrieved.
  """
  @spec parse_current_user_principal(String.t()) :: {:ok, String.t()} | {:error, term()}
  def parse_current_user_principal(xml_body) do
    doc = parse_with_security(xml_body, CalDAVBase.max_propfind_bytes())

    href =
      SafeXml.xpath(
        doc,
        ~x"//*[local-name()='current-user-principal']/*[local-name()='href']/text()"s
      )

    if is_binary(href) and href != "" do
      {:ok, href}
    else
      {:error, :not_found}
    end
  rescue
    e ->
      Logger.error("XML parsing error in current-user-principal", error: LogFormat.reason(e))
      {:error, "Failed to parse current-user-principal response"}
  end

  @doc """
  Parses the `calendar-home-set` href from a PROPFIND response.

  Used for RFC 4791 CalDAV discovery: the href is the root URL under which
  the user's calendars are listed.
  """
  @spec parse_calendar_home_set(String.t()) :: {:ok, String.t()} | {:error, term()}
  def parse_calendar_home_set(xml_body) do
    doc = parse_with_security(xml_body, CalDAVBase.max_propfind_bytes())

    href =
      SafeXml.xpath(
        doc,
        ~x"//*[local-name()='calendar-home-set']/*[local-name()='href']/text()"s
      )

    if is_binary(href) and href != "" do
      {:ok, href}
    else
      {:error, :not_found}
    end
  rescue
    e ->
      Logger.error("XML parsing error in calendar-home-set", error: LogFormat.reason(e))
      {:error, "Failed to parse calendar-home-set response"}
  end

  @doc """
  Parses the `calendar-user-address-set` (RFC 6638 §2.4.1) from a PROPFIND of
  a principal: the addresses the server counts as that principal's own.

  Answers the `mailto:` addresses only, normalised to lower case, with the one
  the server marks `preferred` first; a server that marks none keeps its own
  order. An empty set is `{:error, :not_found}`.
  """
  @spec parse_calendar_user_address_set(String.t()) ::
          {:ok, [String.t(), ...]} | {:error, term()}
  def parse_calendar_user_address_set(xml_body) do
    doc = parse_with_security(xml_body, CalDAVBase.max_propfind_bytes())

    addresses =
      doc
      |> SafeXml.xpath(~x"//*[local-name()='calendar-user-address-set']/*[local-name()='href']"l,
        href: ~x"./text()"s,
        preferred: ~x"./@preferred"s
      )
      |> Enum.sort_by(&(&1.preferred not in ["1", "true"]))
      |> Enum.flat_map(&mailto_address(&1.href))
      |> Enum.uniq()

    case addresses do
      [] -> {:error, :not_found}
      addresses -> {:ok, addresses}
    end
  rescue
    e ->
      Logger.error("XML parsing error in calendar-user-address-set", error: LogFormat.reason(e))
      {:error, "Failed to parse calendar-user-address-set response"}
  end

  @doc """
  Parses a principal's answer to the calendarserver.org proxy PROPFIND: the
  principals that made it their delegate, under `calendar-proxy-write-for`
  and `calendar-proxy-read-for`.

  Each list is de-duplicated, and a principal named in both counts as a write
  delegator only. A property the server does not support comes back empty in
  a 404 `propstat`, so a server without the extension yields two empty lists
  rather than an error.
  """
  @spec parse_proxy_for(String.t()) ::
          {:ok, %{write: [String.t()], read: [String.t()]}} | {:error, String.t()}
  def parse_proxy_for(xml_body) do
    doc = parse_with_security(xml_body, CalDAVBase.max_propfind_bytes())

    write = proxy_hrefs(doc, "calendar-proxy-write-for")
    read = proxy_hrefs(doc, "calendar-proxy-read-for") -- write

    {:ok, %{write: write, read: read}}
  rescue
    e ->
      Logger.error("XML parsing error in calendar-proxy-for", error: LogFormat.reason(e))
      {:error, "Failed to parse calendar-proxy-for response"}
  end

  defp proxy_hrefs(doc, property) do
    doc
    |> SafeXml.xpath(~x"//*[local-name()='#{property}']/*[local-name()='href']/text()"sl)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  @doc """
  Parses the `displayname` from a Depth 0 PROPFIND of a single resource,
  trimmed. A missing or blank name is `{:error, :not_found}`.
  """
  @spec parse_displayname(String.t()) :: {:ok, String.t()} | {:error, term()}
  def parse_displayname(xml_body) do
    doc = parse_with_security(xml_body, CalDAVBase.max_propfind_bytes())

    case String.trim(SafeXml.xpath(doc, ~x"//*[local-name()='displayname']/text()"s)) do
      "" -> {:error, :not_found}
      name -> {:ok, name}
    end
  rescue
    e ->
      Logger.error("XML parsing error in displayname", error: LogFormat.reason(e))
      {:error, "Failed to parse displayname response"}
  end

  defp mailto_address(href) do
    case Regex.run(~r/^\s*mailto:(.+?)\s*$/i, href) do
      [_match, address] -> [String.downcase(address)]
      _other -> []
    end
  end

  # Private helper functions

  defp parse_with_security(xml_string, max_bytes) do
    # Defensive only: every body reaching these parsers was already capped in
    # transit, a REPORT at `CalDAVBase.max_report_bytes/0` and a PROPFIND at
    # `CalDAVBase.max_propfind_bytes/0`. One past its own budget came from a
    # path that skipped the cap, and is refused like a malformed document
    # rather than parsed.
    if byte_size(xml_string) > max_bytes do
      raise "XML parse failed: :too_large"
    end

    # Raised rather than returned so the rescue clause in each public parser
    # handles malformed XML uniformly. The reason never quotes the document.
    case SafeXml.parse(xml_string) do
      {:ok, doc} -> doc
      {:error, reason} -> raise "XML parse failed: #{inspect(reason)}"
    end
  end

  defp build_prop_element(:displayname), do: "<d:displayname/>"
  defp build_prop_element(:resourcetype), do: "<d:resourcetype/>"

  defp build_prop_element(:calendar_color),
    do: "<apple:calendar-color xmlns:apple=\"http://apple.com/ns/ical/\"/>"

  defp build_prop_element(:calendar_order),
    do: "<apple:calendar-order xmlns:apple=\"http://apple.com/ns/ical/\"/>"

  defp build_prop_element(:supported_report_set), do: "<d:supported-report-set/>"
  defp build_prop_element(:current_user_principal), do: "<d:current-user-principal/>"
  defp build_prop_element(:owner), do: "<d:owner/>"
  defp build_prop_element(:share_access), do: "<d:share-access/>"

  defp build_prop_element(:calendar_home_set),
    do: "<c:calendar-home-set xmlns:c=\"urn:ietf:params:xml:ns:caldav\"/>"

  defp build_prop_element(:calendar_user_address_set),
    do: "<c:calendar-user-address-set xmlns:c=\"urn:ietf:params:xml:ns:caldav\"/>"

  defp build_prop_element(:current_user_privilege_set), do: "<d:current-user-privilege-set/>"

  defp build_prop_element(:supported_calendar_component_set),
    do: "<c:supported-calendar-component-set xmlns:c=\"urn:ietf:params:xml:ns:caldav\"/>"

  # The calendarserver.org proxy extension's delegate-side view, read on the
  # account's own principal (`parse_proxy_for/1`).
  defp build_prop_element(:calendar_proxy_write_for),
    do: "<cs:calendar-proxy-write-for xmlns:cs=\"http://calendarserver.org/ns/\"/>"

  defp build_prop_element(:calendar_proxy_read_for),
    do: "<cs:calendar-proxy-read-for xmlns:cs=\"http://calendarserver.org/ns/\"/>"

  # CTag lives in the calendarserver.org namespace, not DAV:. WebDAV property
  # identity is (namespace URI, local name), so a `<d:getctag/>` request never
  # matches on the server and Tier 2 CTag sync silently never fires.
  defp build_prop_element(:getctag),
    do: "<cs:getctag xmlns:cs=\"http://calendarserver.org/ns/\"/>"

  # The property is `DAV:sync-token` (hyphen); an underscore produces a
  # nonexistent property name the server can never match.
  defp build_prop_element(:sync_token), do: "<d:sync-token/>"

  # No further fallback: a new atom reaching here would silently emit a
  # `<d:...>` element that may not exist in the DAV: namespace at all (as
  # happened with :getctag and :sync_token above). Raising surfaces the
  # missing clause immediately instead of producing a request that silently
  # never matches on the server.
  defp build_prop_element(other),
    do: raise(ArgumentError, "unknown CalDAV property atom: #{inspect(other)}")

  # A calendar whose reported privilege set grants none of read, write and
  # read-free-busy cannot be read at all, so it is not offered. One granting
  # read-free-busy alone is kept as free/busy only (`free_busy_only?/1`). A
  # set listing write alone is taken as readable: a server is not known to
  # grant one without the other, and leaving out a writable calendar would
  # cost the organiser their booking calendar. Without a privilege set (most
  # servers send none), readable is assumed.
  defp include_calendar?(%{
         has_privilege_set: true,
         has_read_privilege: false,
         has_write_privilege: false,
         has_free_busy_privilege: false,
         href: href
       }) do
    Logger.debug("CalDAV calendar excluded: privilege set grants no read access", href: href)
    false
  end

  # Keep only calendar collections that support VEVENT. When the server omits
  # supported-calendar-component-set, accept the calendar by default: RFC 4791
  # treats VEVENT support as implied. Collections that explicitly declare
  # components without VEVENT are filtered out (e.g. mailbox.org's task-only
  # "Aufgaben" collection).
  defp include_calendar?(%{is_calendar: true, component_names: []}), do: true

  defp include_calendar?(%{is_calendar: true, component_names: names, href: href}) do
    if Enum.any?(names, &(String.upcase(&1) == "VEVENT")) do
      true
    else
      Logger.debug("CalDAV calendar excluded: no VEVENT in supported-calendar-component-set",
        href: href,
        component_names: names
      )

      false
    end
  end

  defp include_calendar?(_other), do: false

  # Only mark a calendar read-only when the server explicitly returned a
  # privilege set that omitted write access. Servers that don't advertise
  # privileges at all (most do not) are treated as writable.
  defp read_only?(%{has_privilege_set: true, has_write_privilege: false}), do: true
  defp read_only?(_other), do: false

  # Shared for free/busy only: the privilege set grants `read-free-busy` and
  # neither read nor write. Such a calendar is read through the
  # free-busy-query REPORT (`CalDAV.FreeBusy`), never synced, never written.
  defp free_busy_only?(%{
         has_privilege_set: true,
         has_read_privilege: false,
         has_write_privilege: false,
         has_free_busy_privilege: true
       }),
       do: true

  defp free_busy_only?(_other), do: false

  defp determine_calendar_name(%{displayname: displayname, href: _calendar_href})
       when displayname != "" do
    displayname
  end

  defp determine_calendar_name(%{href: href}) do
    # Extract calendar name from href
    href
    |> String.split("/")
    |> Enum.reject(&(&1 == ""))
    |> List.last()
    |> String.replace(~r/\.(ics|cal)$/, "")
    |> String.replace("_", " ")
    |> String.capitalize()
  end

  defp format_caldav_datetime(datetime) do
    datetime
    |> DateTime.shift_zone!("Etc/UTC")
    |> DateTime.to_iso8601()
    |> String.replace(~r/[-:]/, "")
    |> String.replace(~r/\.\d+/, "")
    |> String.replace("+00:00", "Z")
  end

  defp clean_etag(etag) do
    etag
    |> String.trim()
    |> String.trim("\"")
  end
end
