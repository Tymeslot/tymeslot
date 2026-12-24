defmodule Tymeslot.Integrations.Calendar.Runtime.EventFetcher do
  @moduledoc """
  Reads a user's events from their connected calendar providers.

  Responsibilities:
  - Range fetches with request coalescing
  - Event filtering and deduplication
  - Whether one integration can be read at all (`readable?/1`)

  Named a fetcher rather than a queries module because it performs no data
  access of its own: this is provider HTTP fan-out, metrics, and the
  fail-closed availability gate, on the live booking path. The `*_queries.ex`
  suffix would have exempted the whole file from `CredoChecks.RepoCallBoundary`
  for an exemption it never needed.
  """

  require Logger
  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Logging.LogLevel
  alias Tymeslot.Infrastructure.Tasks
  alias Tymeslot.Integrations.Calendar.AvailabilityView
  alias Tymeslot.Integrations.Calendar.CalDAV.Base
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.Runtime.ClientManager
  alias Tymeslot.Integrations.Calendar.Runtime.EventsRead
  alias Tymeslot.Integrations.Calendar.Runtime.RequestCoalescer
  alias Tymeslot.Integrations.Calendar.Shared.FetchAggregate
  alias Tymeslot.Integrations.Calendar.Shared.FetchAggregate.Outcome

  @type user_id :: pos_integer()

  @doc """
  Gets fresh events for a date range.
  Uses request coalescing to prevent duplicate API calls when multiple
  requests for the same date range occur simultaneously.
  """
  @spec get_events_for_range_fresh(user_id(), Date.t() | DateTime.t(), Date.t() | DateTime.t()) ::
          {:ok, list(map())} | {:error, term()}
  def get_events_for_range_fresh(user_id, start_date, end_date) when is_integer(user_id) do
    RequestCoalescer.coalesce(user_id, start_date, end_date, fn ->
      fetch_events_from_providers(user_id, start_date, end_date)
    end)
  end

  @doc """
  Whether the booking page can read `integration`: each of its calendars that
  blocks answers a read of the coming day, made as the page makes it. False
  when none of its calendars blocks, since the page then reads nothing of it.

  Calls the provider, so never to be called inside a transaction.
  """
  @spec readable?(map()) :: boolean()
  def readable?(integration) do
    now = Clock.utc_now()

    results =
      case AvailabilityView.of(integration) do
        nil ->
          []

        read ->
          read
          |> ClientManager.clients_for_integration()
          |> read_all(now, DateTime.add(now, 1, :day))
      end

    results != [] and Enum.all?(results, &match?({:ok, _events, _path}, &1))
  end

  # --- Private Implementation ---

  # Private function that does the actual fetching for range queries
  defp fetch_events_from_providers(user_id, start_date, end_date) do
    # Convert to DateTime for provider adapters (pass through if already DateTime)
    start_datetime = to_utc_datetime(start_date, ~T[00:00:00])
    end_datetime = to_utc_datetime(end_date, ~T[23:59:59])

    case ClientManager.availability_sources(user_id) do
      {clients, []} ->
        clients
        |> read_all(start_datetime, end_datetime)
        |> resolve_availability_fetch(user_id)

      {clients, unreadable_ids} ->
        refuse_unread(clients, unreadable_ids, user_id)
    end
  end

  # An integration whose credentials no longer decrypt, or that the system
  # paused, counts as a calendar that could not be read, which refuses the
  # whole answer (see `resolve_availability_fetch/2`). Nothing the other
  # calendars hold would change that, so they are not asked.
  defp refuse_unread(clients, unreadable_ids, user_id) do
    Logger.warning("A calendar cannot be read, so availability is unknown; reading none",
      user_id: user_id,
      unreadable_integration_ids: unreadable_ids,
      unread_client_count: length(clients)
    )

    if clients == [],
      do: {:error, :all_calendars_unavailable},
      else: {:error, :some_calendars_unavailable}
  end

  # Fetches events from each calendar in parallel. Each calendar runs unlinked
  # and is timed out individually via `async_stream_nolink/on_timeout:
  # :kill_task`, so one slow calendar can't discard every other calendar's
  # already-fetched result: it surfaces as a normal failed entry that
  # `resolve_availability_fetch/2` classifies, and the coalesced fetch does
  # not die with `{:error, :timeout}`.
  #
  # Streams over indices, not over the clients themselves. A crashing task
  # makes OTP log a termination report containing the task function's
  # arguments verbatim, and a client carries the integration's decrypted
  # CalDAV password: streaming the clients directly would put plaintext
  # credentials into the shipped logs every time a fetch raised. The
  # closure's captured environment is not part of that report, so resolving
  # the client inside the task keeps the credential out of it.
  defp read_all(clients, start_datetime, end_datetime) do
    clients_by_index =
      clients |> Enum.with_index() |> Map.new(fn {client, index} -> {index, client} end)

    Tymeslot.TaskSupervisor
    |> Tasks.async_stream_nolink(
      0..(length(clients) - 1)//1,
      fn index ->
        clients_by_index
        |> Map.fetch!(index)
        |> fetch_events_for_client_in_range(start_datetime, end_datetime)
      end,
      timeout: Base.task_await_timeout_ms(),
      on_timeout: :kill_task
    )
    |> unwrap_async_results()
  end

  # This is the availability path, so anything less than a complete picture
  # fails closed: offering slots built only from the calendars that happened to
  # respond would silently hide conflicts sitting in the ones that didn't, and
  # a partial `{:ok, _}` is indistinguishable from a complete one. The actual
  # "an unread calendar is not an empty calendar" policy lives once in
  # `FetchAggregate`; this function only classifies raw results and logs the
  # outcome for this call site.
  defp resolve_availability_fetch(results, user_id) do
    results
    |> FetchAggregate.collect(&classify_fetch_result/1, user_id: user_id)
    |> FetchAggregate.require_complete()
    |> log_and_dedupe_availability(user_id, length(results))
  end

  # `fetch_events_from_client/1` fails with the 3-tuple `{:error, reason, path}`
  # (see `EventsRead.wrap_events_result/3`); a killed/crashed task instead
  # surfaces as the 2-tuple `{:error, {:task_exit, reason}}` from
  # `unwrap_async_results/1`. Both must be classified or a failed fetch raises
  # here instead of degrading, defeating the fail-closed handling below.
  #
  # A Google/Outlook client whose own multi-calendar fetch (MultiCalendarFetch)
  # hard-failed on at least one selected calendar surfaces its `Outcome` as
  # `reason` here rather than a flattened atom; classifying it as `:aggregate`
  # merges its events/attempted/succeeded/failed straight into this level's
  # `Outcome` (via `FetchAggregate.collect/3`) instead of counting one
  # integration's several calendars as a single opaque source.
  defp classify_fetch_result({:ok, events, _path}), do: {:ok, events}

  defp classify_fetch_result({:error, %Outcome{} = outcome, _path}), do: {:aggregate, outcome}

  defp classify_fetch_result({:error, reason, path}), do: {:error, path, reason}
  defp classify_fetch_result({:error, reason}), do: {:error, :unknown, reason}

  defp log_and_dedupe_availability({:ok, events}, user_id, _client_count) do
    all_events = CalendarEvent.unique_copies(events)

    event_count = length(all_events)

    Logger.log(
      LogLevel.for_counts(event_count),
      "Total fresh events found across all calendars",
      user_id: user_id,
      event_count: event_count
    )

    {:ok, all_events}
  end

  defp log_and_dedupe_availability(
         {:error, :all_calendars_unavailable} = error,
         user_id,
         client_count
       ) do
    Logger.warning("All calendar fetches failed, cannot determine availability",
      user_id: user_id,
      client_count: client_count
    )

    error
  end

  defp log_and_dedupe_availability(
         {:error, :some_calendars_unavailable} = error,
         user_id,
         client_count
       ) do
    Logger.warning("Some calendar fetches failed, cannot safely determine availability",
      user_id: user_id,
      client_count: client_count
    )

    error
  end

  defp fetch_events_for_client_in_range(client, start_datetime, end_datetime) do
    EventsRead.fetch_events_with_fallback(client, start_datetime, end_datetime)
  end

  defp unwrap_async_results(stream) do
    Enum.map(stream, fn
      {:ok, res} -> res
      {:exit, reason} -> {:error, {:task_exit, reason}}
      {:error, reason} -> {:error, reason}
      _other -> {:error, :unknown_task_result}
    end)
  end

  defp to_utc_datetime(%DateTime{} = dt, _default_time), do: dt

  defp to_utc_datetime(%Date{} = date, default_time),
    do: DateTime.new!(date, default_time, "Etc/UTC")
end
