defmodule Tymeslot.Integrations.Calendar.CalDAV.MissingBookings do
  @moduledoc """
  Decides what becomes of the bookings whose events a CalDAV sync finds
  missing from their calendar, whether by a full listing or by a delta.

  Missing from one calendar does not mean deleted. An event the host moved to
  another calendar leaves the first one in the same way, and the calendar it
  went to may be read later in the run, or not be synced at all. So every
  calendar of the account the host can write to is asked for the event, and
  the booking is cancelled, and its guest told, only when none of them has it.

  Even then not at the first sync to miss the event. A move that a client
  makes in two steps, a delete and a create, leaves a moment in which no
  calendar has the event, and a cancellation cannot be taken back. So the
  event has to have been missing for `settle_seconds/0`, counted from an
  earlier sync that recorded it so (`missing_since` on the cached row). Until
  then the check stays outstanding. An event that turns up again is written
  afresh by the sync that reads it, which clears `missing_since`. The same
  wait applies to a refused lookup, since the host is told of that one.

  The bulk-deletion breaker (`SyncReconciler`) comes first: a batch it refuses
  is neither looked up nor recorded missing, so this wait starts once it lets
  the batch through.

  `SyncReconciler` takes the three steps in turn:

    1. `look_up/2`, before its transaction, since it asks the server.
    2. `outstanding/3`, inside the transaction, names the events whose cached
       rows have to stay. The row is the only link from a deleted resource to
       its booking, so once it is gone the question cannot be asked again.
    3. `settle/3`, after the commit, cancels the bookings whose events are
       gone, points the moved ones at their new calendar, and tells the host
       of those it could not decide about.

  A moved event read in its new calendar first is never missing: its cached
  row is the new calendar's by the time the old one is read. Its booking is
  followed from the arrival instead (`follow_arrivals/2`).

  ## Whose calendar

  An event found in another person's calendar may be their own copy of it: an
  imported invitation carries the same uid. It keeps the booking, as nothing
  proves the host's event deleted, but the booking is not pointed at it, or
  later changes would be written to that person's calendar.

  ## Always reaching an end

  A sync with checks outstanding holds its sync token back, so none may stay
  outstanding for ever:

    * A run makes at most `@max_lookups` lookups per calendar, for at most
      `@lookup_budget_ms`, and leaves the rest for the next one. It picks them
      at random, so lookups that keep failing, or take the whole budget,
      cannot keep the others from their turn. The first is always begun.
    * A lookup the server still refuses after `settle_seconds/0` is final:
      the booking stands, its host is emailed that the event is gone, to
      cancel the booking if the meeting is off, and the sync carries on.
    * A lookup that only ever fails for the moment is given up as refused once
      its check has been outstanding for `@give_up_after_hours`, counted from
      the first sync that left it so (`missing_since` on the cached row).
  """

  require Logger

  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.Providers.CaldavCommon
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck
  alias Tymeslot.Integrations.Calendar.Shared.EventSearch
  alias Tymeslot.Integrations.Calendar.Shared.ProviderCommon
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Shared.FailureLevel
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Profiles
  alias Tymeslot.Utils.UriUtils

  @max_lookups 20

  # How long the lookups for one calendar may go on asking, after which a
  # request already sent is still waited for. A server that answers slowly
  # could otherwise take the sync job past its 15-minute timeout, which ends
  # it with nothing of the read applied.
  @lookup_budget_ms :timer.minutes(2)

  @settle_seconds 60

  @give_up_after_hours 72
  @give_up_after_seconds @give_up_after_hours * 3600

  @typedoc "A cached event missing from its calendar."
  @type ref :: %{uid: String.t(), provider_event_id: String.t() | nil}

  @typedoc """
  What the account said of a booking's event: `:gone` from every calendar, and
  missing for `settle_seconds/0`, `{:found, events}` as they stand now,
  `:refused` for good, or `:unanswered` for now.
  """
  @type answer :: :gone | {:found, [CalendarEvent.t()]} | :refused | :unanswered

  @typedoc "Answers by meeting id. A booking not asked about has none."
  @type answers :: %{optional(String.t()) => answer()}

  @doc """
  How long after a sync first found an event missing its booking may be
  cancelled, or its host told, so how much later a sync has to run to settle
  the check.
  """
  @spec settle_seconds() :: pos_integer()
  def settle_seconds, do: @settle_seconds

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
        deadline = lookup_deadline()

        for {meeting, refs} <- bookings, before?(deadline), into: %{} do
          answer =
            case find_event(integration, client, calendars, meeting, deadline) do
              {:failed, reason} -> failed(integration, meeting, refs, reason)
              :gone -> gone(integration, meeting, refs)
              found -> found
            end

          {meeting.id, answer}
        end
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

    for {meeting, _refs} <- bookings, {:found, events} <- [answers[meeting.id]] do
      if follow_move(integration, meeting, found_in(events)) do
        # Its calendar may not be synced, so a change of time made along with
        # the move is reconciled here.
        Sync.post_commit_reconciliation(integration, events)
      end
    end

    gone = for {meeting, refs} <- bookings, answers[meeting.id] == :gone, ref <- refs, do: ref
    :ok = Sync.reconcile_deletions(integration, gone, delete_cache: false)

    for {meeting, _refs} <- bookings,
        answers[meeting.id] == :refused,
        do: ExternalCalendar.notify_event_missing(meeting)

    :ok
  end

  @doc """
  Points the bookings linked to `arrived`, the events a sync has just read, at
  the calendar they were read from, when it is not the one a booking names and
  that one no longer has the event. The event may stand in both: a copy is no
  move, so the calendar the booking names is asked first. Unless it answers
  that the event is gone, within `@lookup_budget_ms` for them all, the booking
  stays as it is until the event is next read, at the daily full fetch at the
  latest.

  Calls the server, so never to be called inside a transaction.
  """
  @spec follow_arrivals(CalendarIntegrationSchema.t(), [CalendarEvent.t()]) :: :ok
  def follow_arrivals(integration, arrived) do
    case integration |> misplaced_bookings(arrived) |> Enum.take_random(@max_lookups) do
      [] ->
        :ok

      moves ->
        client = search_client(integration)
        deadline = lookup_deadline()

        for {meeting, path} <- moves,
            named = {:ok, [meeting.calendar_path]},
            find_event(integration, client, named, meeting, deadline) == :gone,
            do: follow_move(integration, meeting, path)

        :ok
    end
  end

  # The bookings whose event was read from another calendar than they name,
  # with that calendar. A booking that names none is in the default one, which
  # its writes find by themselves.
  defp misplaced_bookings(integration, arrived) do
    for {meeting, [%CalendarEvent{provider_calendar_id: path} | _occurrences]} <-
          linked_bookings(integration, arrived),
        is_binary(path) and is_binary(meeting.calendar_path),
        not UriUtils.uri_safe_match?(path, meeting.calendar_path),
        do: {meeting, path}
  end

  # The bookings a deletion would cancel, each with the refs that name its
  # event. A booking is linked by the UID its event was created with, and a
  # series' occurrences are cached under UIDs of their own (`<UID>_<suffix>`),
  # so a booking whose event was made into a series is linked to none of them.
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
      | known_calendars: integration.calendar_list || [],
        owner_timezone: Profiles.get_user_timezone(integration.user_id)
    }
  end

  # Discovered once for all the lookups. The integration's own calendars are
  # asked too, in case the server's discovery does not list one of them. The
  # search stops at the first calendar with the event, so other people's, which
  # may hold a copy of it, come last.
  defp calendars_to_ask(integration, client) do
    with {:ok, discovered} <- CaldavCommon.searchable_calendars(client) do
      {:ok,
       (discovered ++ ProviderCommon.caldav_writable_paths(integration))
       |> Enum.uniq()
       |> Enum.sort_by(&(owner_of(integration, &1) != nil))}
    end
  end

  defp lookup_deadline, do: Clock.monotonic_ms() + @lookup_budget_ms

  defp before?(deadline), do: Clock.monotonic_ms() < deadline

  # Failing to list the calendars, or finding none, says nothing about the
  # event, and neither does a calendar not asked for want of time.
  defp find_event(_integration, _client, {:error, reason}, _meeting, _deadline),
    do: {:failed, reason}

  defp find_event(_integration, _client, {:ok, []}, _meeting, _deadline),
    do: {:failed, :no_writable_calendars}

  defp find_event(integration, client, {:ok, paths}, meeting, deadline) do
    event_ref = %{uid: meeting.calendar_uid, calendar_integration_id: integration.id}

    answer =
      EventSearch.first_found(paths, fn path ->
        if before?(deadline),
          do: CaldavCommon.find_event_in(client, [path], event_ref),
          else: {:error, :out_of_time}
      end)

    case answer do
      {:ok, events} -> {:found, events}
      {:error, :not_found} -> :gone
      {:error, reason} -> {:failed, reason}
    end
  end

  defp gone(integration, meeting, refs) do
    if missing_for?(integration, refs, @settle_seconds) do
      :gone
    else
      Logger.info("A booking's CalDAV event is in no calendar; asking again before cancelling",
        calendar_integration_id: integration.id,
        meeting_id: meeting.id
      )

      :unanswered
    end
  end

  defp failed(integration, meeting, refs, reason) do
    wait = if passing?(reason), do: @give_up_after_seconds, else: @settle_seconds

    if missing_for?(integration, refs, wait) do
      Logger.warning("Could not look up a booking's missing CalDAV event; leaving it booked",
        calendar_integration_id: integration.id,
        meeting_id: meeting.id,
        error: LogFormat.reason(reason)
      )

      :refused
    else
      Logger.log(
        FailureLevel.of(reason),
        "Could not look up a booking's missing CalDAV event; asking again next sync",
        calendar_integration_id: integration.id,
        meeting_id: meeting.id,
        error: LogFormat.reason(reason)
      )

      :unanswered
    end
  end

  # The sync has just read this account with the same credentials, so a 401, a
  # redirect (a provider in maintenance) or an answer that cannot be read is
  # taken for a passing one too. `@give_up_after_hours` bounds a wrong guess.
  defp passing?(reason) when reason in [:unauthorized, :invalid_response, :out_of_time], do: true
  defp passing?(:unreadable_calendar_data), do: true
  defp passing?({:unexpected_status, status}) when status in 300..399, do: true
  defp passing?(reason), do: CancellationCheck.passing_failure?(reason)

  # Whether an earlier sync recorded the event missing that long ago.
  defp missing_for?(integration, refs, seconds) do
    uids = Enum.map(refs, & &1.uid)
    cutoff = DateTime.add(Clock.utc_now(), -seconds, :second)

    case ProviderCalendarEventQueries.min_missing_since_for_uids(integration.id, uids) do
      nil -> false
      missing_since -> DateTime.before?(missing_since, cutoff)
    end
  end

  defp found_in(events), do: Enum.find_value(events, & &1.provider_calendar_id)

  # Whether the event at `path` is taken for the booking's own, and the booking
  # pointed there. Later changes to the booking are written to its
  # `calendar_path`, which resolves only to a calendar the integration lists.
  # The search can find the event in one it does not list, and the path is then
  # left as it is, as for a calendar of another person's than the booking was
  # in already.
  defp follow_move(integration, meeting, path) do
    listed = listed_calendar(integration, path)

    followed? =
      listed != nil and
        owner_of(integration, path) in [nil, owner_of(integration, meeting.calendar_path)]

    if followed? and not UriUtils.uri_safe_match?(listed.id, meeting.calendar_path),
      do: ExternalCalendar.record_calendar_path(meeting, listed.id)

    Logger.info("A booking's CalDAV event is in another calendar; keeping the booking",
      calendar_integration_id: integration.id,
      meeting_id: meeting.id,
      calendar_path: path,
      followed: followed?
    )

    followed?
  end

  defp listed_calendar(integration, path),
    do: Enum.find(integration.calendar_list || [], &UriUtils.uri_safe_match?(&1.id, path))

  # The person whose calendar `path` is, `nil` for the account's own.
  defp owner_of(integration, path) do
    case listed_calendar(integration, path) do
      nil -> nil
      listed -> CalendarEntry.owner_label(listed)
    end
  end
end
