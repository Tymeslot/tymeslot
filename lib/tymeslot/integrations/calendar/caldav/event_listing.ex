defmodule Tymeslot.Integrations.Calendar.CalDAV.EventListing do
  @moduledoc """
  Reads the events out of a calendar-query answer, whichever way the server
  hands them over.

  Most servers answer with each resource's calendar data inline. Some list the
  resources and leave the data out, although the query asked for it. When none
  of a listing could be read, the resources listed without data are asked for
  by href instead, with calendar-multiget REPORTs (RFC 4791, Section 7.9).

  A listing that stays unreadable is `{:error, :unreadable_calendar_data}`,
  never an empty list: the server did list events, and the sync deletes the
  cached events a listing does not hold.

  A sync-collection delta that names changed resources without their data is
  completed the same way (`fetch_changed/3`), but there every resource counts:
  the sync token moves past the delta once it is applied, so a resource left
  unread would be missed for good.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalDAV.{Base, Http, UrlBuilder, XmlHandler}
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

  @doc "The deadline of a read that starts now; see `Base.read_budget_ms/0`."
  @spec deadline() :: deadline()
  def deadline, do: now_ms() + Base.read_budget_ms()

  @doc """
  Parses `body`, the answer to a calendar-query on `calendar_path`, fetching
  the events by href when the listing came without their data. Those requests
  end by `deadline`, or the read is `{:error, :timeout}`.
  """
  @spec read(Base.client(), String.t(), String.t(), deadline()) ::
          {:ok, [XmlHandler.parsed_event()]} | {:error, Base.error_reason()}
  def read(client, calendar_path, body, deadline) do
    log_context = [
      calendar_integration_id: Map.get(client, :calendar_integration_id),
      calendar_path: calendar_path
    ]

    url = UrlBuilder.build_calendar_url(client.base_url, calendar_path)

    with {:error, :unreadable_calendar_data} = unreadable <-
           XmlHandler.parse_calendar_query(body, calendar_url: url, log_context: log_context) do
      case XmlHandler.hrefs_without_data(body, url) do
        [] -> unreadable
        hrefs -> fetch_by_href(client, url, hrefs, deadline, log_context)
      end
    end
  end

  @doc """
  Reads the changed resources at `hrefs` from the calendar at `calendar_url`,
  within a read budget of their own.

  Answers their events only when the server gave data for every one of them;
  one it no longer has or still withholds is `{:error, :incomplete}`. Data that
  is not iCalendar counts as given: asking again brings the same.
  """
  @spec fetch_changed(map(), String.t(), [String.t()]) ::
          {:ok, [XmlHandler.parsed_event()]} | {:error, :incomplete | Base.error_reason()}
  def fetch_changed(client, calendar_url, hrefs) do
    log_context = [calendar_integration_id: Map.get(client, :calendar_integration_id)]
    deadline = deadline()

    hrefs
    |> Enum.chunk_every(@batch_size)
    |> fetch_batches(fn batch ->
      with {:ok, body} <- request_batch(client, calendar_url, batch, deadline),
           {:ok, events} <- batch_events(body, log_context),
           :ok <- all_given(batch, XmlHandler.hrefs_with_data(body)) do
        {:ok, events}
      end
    end)
  end

  defp all_given(requested, given) do
    if Enum.all?(requested, fn href -> Enum.any?(given, &UriUtils.uri_safe_match?(&1, href)) end),
      do: :ok,
      else: {:error, :incomplete}
  end

  defp fetch_by_href(client, url, hrefs, deadline, log_context) do
    batches = Enum.chunk_every(hrefs, @batch_size)

    case fetch_batches(batches, &fetch_batch(client, url, &1, deadline, log_context)) do
      {:ok, events} -> fetched(events, length(hrefs), log_context)
      {:error, reason} -> failed(reason, log_context)
    end
  end

  # One batch failing fails the read: the events in it are unknown, and the
  # rest alone would present them as deleted.
  defp fetch_batches([], _fetch), do: {:ok, []}

  defp fetch_batches([batch | rest], fetch) do
    with {:ok, events} <- fetch.(batch),
         {:ok, more} <- fetch_batches(rest, fetch) do
      {:ok, events ++ more}
    end
  end

  defp fetch_batch(client, url, hrefs, deadline, log_context) do
    with {:ok, body} <- request_batch(client, url, hrefs, deadline),
         do: batch_events(body, log_context)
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

  defp batch_events(body, log_context) do
    case XmlHandler.parse_calendar_query(body, log_context: log_context) do
      # Judged over all the batches, so that one bad event alone in the last
      # of them does not fail a calendar that was otherwise read.
      {:error, :unreadable_calendar_data} -> {:ok, []}
      result -> result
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
  defp fetched([], _requested_count, _log_context), do: {:error, :unreadable_calendar_data}

  defp fetched(events, requested_count, log_context) do
    Logger.info(
      "CalDAV events listed without data were read by href",
      Keyword.merge(log_context,
        requested_count: requested_count,
        read_count: events |> Enum.uniq_by(& &1.href) |> length()
      )
    )

    {:ok, events}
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
