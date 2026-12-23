defmodule Tymeslot.Integrations.Calendar.CalDAV.MissingBookings do
  @moduledoc """
  Decides what becomes of the bookings whose events a CalDAV sync finds
  missing from their calendar, whether by a full listing or by a delta.

  Missing from one calendar does not mean deleted. An event the host moved to
  another calendar leaves the first one in the same way, and the calendar it
  went to may be read later in the run, or not be synced at all. So every
  calendar of the account the host can write to is asked for the event, and
  the booking is cancelled, and its guest told, only when none of them has it.

  `SyncReconciler` takes the three steps in turn:

    1. `look_up/2`, before its transaction, since it asks the server.
    2. `outstanding/3`, inside the transaction, names the events whose cached
       rows have to stay. The row is the only link from a deleted resource to
       its booking, so once it is gone the question cannot be asked again.
    3. `settle/3`, after the commit, cancels the bookings whose events are
       gone and points the moved ones at their new calendar.

  ## Always reaching an end

  A sync with checks outstanding holds its sync token back, so none may stay
  outstanding for ever:

    * A run makes at most `@max_lookups` lookups per calendar and leaves the
      rest for the next one. It picks them at random, so lookups that keep
      failing cannot keep the others from their turn.
    * A lookup the server refuses is final: the booking is left alone and the
      sync carries on.
    * A lookup that only ever fails for the moment is given up as refused once
      the cached event has gone `@give_up_after_hours` without the server
      returning it.
  """

  require Logger

  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.Providers.CaldavCommon
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck
  alias Tymeslot.Integrations.Calendar.Shared.ProviderCommon
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Shared.FailureLevel
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Utils.UriUtils

  @max_lookups 20

  # The daily full fetch confirms every cached event in the sync window, so
  # one that has just been deleted was last confirmed up to a day ago, and its
  # lookup is tried for two days at the least.
  @give_up_after_hours 72

  @typedoc "A cached event missing from its calendar."
  @type ref :: %{uid: String.t(), provider_event_id: String.t() | nil}

  @typedoc """
  What the account said of a booking's event: `:gone` from every calendar,
  `{:found, calendar_path}`, `:refused` for good, or `:unanswered` for now.
  """
  @type answer :: :gone | {:found, String.t() | nil} | :refused | :unanswered

  @typedoc "Answers by meeting id. A booking not asked about has none."
  @type answers :: %{optional(String.t()) => answer()}

  @doc """
  Looks up the events of the bookings linked to `refs` in the whole account.
  Only bookings a deletion would cancel are looked up. Calls the server, so
  never to be called inside a transaction.
  """
  @spec look_up(CalendarIntegrationSchema.t(), [ref()]) :: answers()
  def look_up(integration, refs) do
    case integration |> linked_bookings(refs) |> Enum.take_random(@max_lookups) do
      [] ->
        %{}

      bookings ->
        client = search_client(integration)
        calendars = calendars_to_ask(integration, client)

        Map.new(bookings, fn {meeting, refs} ->
          answer =
            case find_event(client, calendars, meeting) do
              {:failed, reason} -> failed(integration, meeting, refs, reason)
              answer -> answer
            end

          {meeting.id, answer}
        end)
    end
  end

  @doc """
  Those of `refs` linked to a booking whose event `answers` does not settle,
  a booking linked since the lookups included.
  """
  @spec outstanding(CalendarIntegrationSchema.t(), [ref()], answers()) :: [ref()]
  def outstanding(integration, refs, answers) do
    for {meeting, refs} <- linked_bookings(integration, refs),
        Map.get(answers, meeting.id, :unanswered) == :unanswered,
        ref <- refs,
        do: ref
  end

  @doc """
  Acts on `answers` for the bookings linked to `refs`, whose cached rows are
  deleted. Sends emails, so only to be called once that deletion is committed.
  """
  @spec settle(CalendarIntegrationSchema.t(), [ref()], answers()) :: :ok
  def settle(_integration, _refs, answers) when answers == %{}, do: :ok

  def settle(integration, refs, answers) do
    bookings = linked_bookings(integration, refs)

    for {meeting, _refs} <- bookings, {:found, path} <- [answers[meeting.id]] do
      follow_move(integration, meeting, path)
    end

    gone = for {meeting, refs} <- bookings, answers[meeting.id] == :gone, ref <- refs, do: ref
    Sync.reconcile_deletions(integration, gone, delete_cache: false)
  end

  # The bookings a deletion would cancel, each with the refs that name its
  # event: every occurrence of a series is one.
  defp linked_bookings(_integration, []), do: []

  defp linked_bookings(integration, refs) do
    identifiers = refs |> ExternalCalendar.calendar_identifier_set() |> MapSet.to_list()

    meetings =
      ExternalCalendar.list_meetings_by_calendar_identifiers(integration.id, identifiers)

    refs
    |> Enum.group_by(fn ref ->
      ref |> ExternalCalendar.calendar_event_identifiers() |> Enum.find_value(&meetings[&1])
    end)
    |> Enum.filter(fn {meeting, _refs} -> meeting && CancellationCheck.cancellable?(meeting) end)
  end

  # Knowing the stored calendars, discovery keeps one delegated to the account
  # whose server does not answer, instead of leaving it out unasked.
  defp search_client(integration) do
    %{
      CaldavCommon.client_for_integration(integration)
      | known_calendars: integration.calendar_list || []
    }
  end

  # Discovered once for all the lookups. The integration's own calendars are
  # asked too, in case the server's discovery does not list one of them.
  defp calendars_to_ask(integration, client) do
    with {:ok, discovered} <- CaldavCommon.searchable_calendars(client) do
      {:ok, Enum.uniq(discovered ++ ProviderCommon.caldav_writable_paths(integration))}
    end
  end

  # Failing to list the calendars, or finding none, says nothing about the
  # event.
  defp find_event(_client, {:error, reason}, _meeting), do: {:failed, reason}
  defp find_event(_client, {:ok, []}, _meeting), do: {:failed, :no_writable_calendars}

  defp find_event(client, {:ok, paths}, meeting) do
    case CaldavCommon.find_event_in(client, paths, %{uid: meeting.calendar_uid}) do
      {:ok, events} -> {:found, Enum.find_value(events, & &1.provider_calendar_id)}
      {:error, :not_found} -> :gone
      {:error, reason} -> {:failed, reason}
    end
  end

  defp failed(integration, meeting, refs, reason) do
    if passing?(reason) and not overdue?(integration, refs) do
      Logger.log(
        FailureLevel.of(reason),
        "Could not look up a booking's missing CalDAV event; asking again next sync",
        calendar_integration_id: integration.id,
        meeting_id: meeting.id,
        error: LogFormat.reason(reason)
      )

      :unanswered
    else
      Logger.warning("Could not look up a booking's missing CalDAV event; leaving it booked",
        calendar_integration_id: integration.id,
        meeting_id: meeting.id,
        error: LogFormat.reason(reason)
      )

      :refused
    end
  end

  # The sync has just read this account with the same credentials, so a 401, a
  # redirect (a provider in maintenance) or an answer that cannot be read is
  # taken for a passing one too. `overdue?/2` bounds a wrong guess.
  defp passing?(reason) when reason in [:unauthorized, :invalid_response], do: true
  defp passing?(:unreadable_calendar_data), do: true
  defp passing?({:unexpected_status, status}) when status in 300..399, do: true
  defp passing?(reason), do: CancellationCheck.passing_failure?(reason)

  # `synced_at` stands still from the last read that returned the event.
  defp overdue?(integration, refs) do
    uids = Enum.map(refs, & &1.uid)
    cutoff = DateTime.add(Clock.utc_now(), -@give_up_after_hours, :hour)

    case ProviderCalendarEventQueries.max_synced_at_for_uids(integration.id, uids) do
      nil -> false
      last_confirmed_at -> DateTime.before?(last_confirmed_at, cutoff)
    end
  end

  # Later changes to the booking are written to its `calendar_path`, which
  # resolves only to a calendar the integration lists. The search can find the
  # event in one it does not list, and the path is then left as it is.
  defp follow_move(integration, meeting, path) do
    listed = Enum.find(integration.calendar_list || [], &UriUtils.uri_safe_match?(&1.id, path))

    if listed && not UriUtils.uri_safe_match?(listed.id, meeting.calendar_path) do
      ExternalCalendar.record_calendar_path(meeting, listed.id)
    end

    Logger.info("A booking's CalDAV event is in another calendar; keeping the booking",
      calendar_integration_id: integration.id,
      meeting_id: meeting.id,
      calendar_path: path,
      listed: listed != nil
    )
  end
end
