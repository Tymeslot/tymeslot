defmodule Tymeslot.Integrations.Calendar.CalDAV.EventListing do
  @moduledoc """
  Reads the events out of a calendar-query answer, whichever way the server
  hands them over.

  Most servers answer with each resource's calendar data inline. Some list
  resources, all of them or a few, and leave the data out, although the query
  asked for it. Those are asked for by href instead, with calendar-multiget
  REPORTs (RFC 4791, Section 7.9).

  A listing that stays unreadable, or that the server cut short, is
  `{:error, :unreadable_calendar_data}`, never an empty list: the server did
  list events, and the sync deletes the cached events a listing does not hold.
  When only some of its resources stay unreadable, whatever the reason, their
  hrefs are answered beside the events, so that the sync can tell them from
  deleted ones, and live availability can keep their time busy, without one
  bad event failing the calendar. A sync is also told what it could not read
  (`UnreadEvents.unparsed/2`).

  A sync-collection delta that names changed resources without their data is
  completed the same way (`fetch_changed/3`), but there every resource counts:
  the sync token moves past the delta once it is applied, so a resource left
  unread would be missed for good.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalDAV.{Base, Http, UrlBuilder, XmlHandler}
  alias Tymeslot.Integrations.Calendar.UnreadEvents
  alias Tymeslot.Utils.UriUtils

  # Bounds each answer, which is parsed whole under the REPORT byte budget,
  # while a calendar of several hundred events still takes a handful of
  # requests: the live availability read waits for them.
  @batch_size 100

  # Failures that say the server could not answer just now. Any other is its
  # answer to this kind of request, and is not passed on under its own name:
  # callers read a 404 as the calendar being gone and a 401 or 403 as
  # credentials to renew, and the calendar-query just succeeded; a 5xx from a
  # server that cannot handle the report would open its host's breaker.
  @passing_failures [
    :network_error,
    :timeout,
    :service_unavailable,
    :rate_limited,
    :response_too_large
  ]

  @typedoc "The monotonic time, in milliseconds, by which a read has to end."
  @type deadline :: integer()

  @typedoc "The events read, and the hrefs of the resources that could not be."
  @type listing :: %{
          required(:events) => [XmlHandler.parsed_event()],
          required(:unreadable_hrefs) => [String.t()]
        }

  @doc "The deadline of a read that starts now; see `Base.read_budget_ms/0`."
  @spec deadline() :: deadline()
  def deadline, do: now_ms() + Base.read_budget_ms()

  @doc """
  Parses `body`, the answer to a calendar-query on `calendar_path`, fetching
  by href the events it lists without their data. Those requests end by
  `deadline`. One that fails or runs out of time fails the read when the
  listing held nothing readable (`{:error, :timeout}` for the deadline), and
  otherwise leaves its events among the unreadable.
  """
  @spec read(Base.client(), String.t(), String.t(), deadline()) ::
          {:ok, listing()} | {:error, Base.error_reason()}
  def read(client, calendar_path, body, deadline) do
    log_context = [
      calendar_integration_id: Map.get(client, :calendar_integration_id),
      calendar_path: calendar_path
    ]

    url = UrlBuilder.build_calendar_url(client.base_url, calendar_path)

    case XmlHandler.parse_calendar_query(body, calendar_url: url, log_context: log_context) do
      {:ok, listing} ->
        listing = Map.take(listing, [:events, :skipped, :unreadable_hrefs])
        {:ok, listing |> complete(client, url, body, deadline, log_context) |> report_unread()}

      {:error, :unreadable_calendar_data} = unreadable ->
        with [_first | _rest] = hrefs <- XmlHandler.hrefs_without_data(body, url),
             {:ok, listing} <- fetch_by_href(client, url, hrefs, deadline, log_context) do
          {:ok, report_unread(listing)}
        else
          [] -> unreadable
          {:error, _reason} = error -> error
        end

      {:error, _reason} = error ->
        error
    end
  end

  # Tells whoever syncs this calendar what stayed unread, once nothing more can
  # be fetched: each event of which something is known, and each other resource.
  defp report_unread(%{skipped: skipped, unreadable_hrefs: unreadable} = listing) do
    unknown = unreadable -- Enum.map(skipped, & &1.href)
    UnreadEvents.unparsed(:caldav, skipped ++ Enum.map(unknown, fn _href -> %{} end))
    Map.delete(listing, :skipped)
  end

  defp complete(%{unreadable_hrefs: []} = listing, _client, _url, _body, _deadline, _log_context),
    do: listing

  defp complete(listing, client, url, body, deadline, log_context) do
    with [_first | _rest] = withheld <- XmlHandler.hrefs_without_data(body, url),
         {:ok, fetched} <- fetch_by_href(client, url, withheld, deadline, log_context) do
      %{
        events: listing.events ++ fetched.events,
        skipped: listing.skipped ++ fetched.skipped,
        unreadable_hrefs: (listing.unreadable_hrefs -- withheld) ++ fetched.unreadable_hrefs
      }
    else
      _nothing_more_read -> listing
    end
  end

  @doc """
  Reads the changed resources at `hrefs` from the calendar at `calendar_url`,
  within a read budget of their own.

  Answers their events only when the server gave data for every one of them;
  one it no longer has or still withholds is `{:error, :incomplete}`. Data that
  is not iCalendar counts as given: asking again brings the same. An event is
  `partly_read` when its resource holds another that could not be read.
  """
  @spec fetch_changed(map(), String.t(), [String.t()]) ::
          {:ok, [XmlHandler.parsed_event()]} | {:error, :incomplete | Base.error_reason()}
  def fetch_changed(client, calendar_url, hrefs) do
    log_context = [calendar_integration_id: Map.get(client, :calendar_integration_id)]
    deadline = deadline()

    result =
      hrefs
      |> Enum.chunk_every(@batch_size)
      |> fetch_batches(fn batch ->
        with {:ok, body} <- request_batch(client, calendar_url, batch, deadline),
             {:ok, listing} <- batch_listing(body, batch, log_context),
             :ok <- all_given(batch, XmlHandler.hrefs_with_data(body)) do
          {:ok, listing}
        end
      end)

    with {:ok, listing} <- result do
      %{events: events, unreadable_hrefs: unreadable} = report_unread(listing)

      {:ok, Enum.map(events, &Map.put(&1, :partly_read, not_among([&1.href], unreadable) == []))}
    end
  end

  defp all_given(requested, given) do
    if not_among(requested, given) == [], do: :ok, else: {:error, :incomplete}
  end

  defp not_among(requested, given) do
    Enum.reject(requested, fn href -> Enum.any?(given, &UriUtils.uri_safe_match?(&1, href)) end)
  end

  defp fetch_by_href(client, url, hrefs, deadline, log_context) do
    batches = Enum.chunk_every(hrefs, @batch_size)

    case fetch_batches(batches, &fetch_batch(client, url, &1, deadline, log_context)) do
      {:ok, listing} -> fetched(listing, length(hrefs), log_context)
      {:error, reason} -> failed(reason, log_context)
    end
  end

  # One batch failing fails the read: the events in it are unknown, and the
  # rest alone would present them as deleted.
  defp fetch_batches([], _fetch), do: {:ok, %{events: [], skipped: [], unreadable_hrefs: []}}

  defp fetch_batches([batch | rest], fetch) do
    with {:ok, listing} <- fetch.(batch),
         {:ok, more} <- fetch_batches(rest, fetch) do
      {:ok, Map.merge(listing, more, fn _key, these, others -> these ++ others end)}
    end
  end

  defp fetch_batch(client, url, hrefs, deadline, log_context) do
    with {:ok, body} <- request_batch(client, url, hrefs, deadline),
         do: batch_listing(body, hrefs, log_context)
  end

  defp request_batch(client, url, hrefs, deadline) do
    with {:ok, timeout} <- time_left(deadline),
         {:ok, %Req.Response{body: body}} <-
           Http.report(
             url,
             client.username,
             client.password,
             XmlHandler.build_calendar_multiget(hrefs),
             # RFC 4791, Section 7.9: the client should send no Depth header.
             depth: nil,
             timeout: timeout,
             max_response_bytes: Base.max_report_bytes()
           ),
         do: {:ok, body}
  end

  # Every href asked for and not read is unreadable, one the answer leaves out
  # included.
  defp batch_listing(body, requested, log_context) do
    case XmlHandler.parse_calendar_query(body, log_context: log_context) do
      {:ok, %{events: events, skipped: skipped, read_hrefs: read}} ->
        {:ok, %{events: events, skipped: skipped, unreadable_hrefs: not_among(requested, read)}}

      # Judged over all the batches, so that one bad event alone in the last
      # of them does not fail a calendar that was otherwise read.
      {:error, :unreadable_calendar_data} ->
        {:ok, %{events: [], skipped: [], unreadable_hrefs: requested}}

      {:error, _reason} = error ->
        error
    end
  end

  defp time_left(deadline) do
    case deadline - now_ms() do
      left when left > 0 -> {:ok, min(left, Base.report_timeout_ms())}
      _none -> {:error, :timeout}
    end
  end

  # The calendar-query matched each of these resources for its VEVENT, so no
  # events at all means they were not read, an answer listing nothing included.
  defp fetched(%{events: []}, _requested_count, _log_context),
    do: {:error, :unreadable_calendar_data}

  defp fetched(%{events: events} = listing, requested_count, log_context) do
    Logger.info(
      "CalDAV events listed without data were read by href",
      Keyword.merge(log_context,
        requested_count: requested_count,
        read_count: events |> Enum.uniq_by(& &1.href) |> length()
      )
    )

    {:ok, listing}
  end

  defp failed(reason, _log_context) when reason in @passing_failures, do: {:error, reason}

  defp failed(reason, log_context) do
    Logger.warning(
      "CalDAV server refused to return events by href",
      Keyword.put(log_context, :error, LogFormat.reason(reason))
    )

    {:error, :unreadable_calendar_data}
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
