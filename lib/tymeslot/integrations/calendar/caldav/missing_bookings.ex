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

  ## A booking that moves meanwhile

  The booker may reschedule after the host deleted the event, before a sync
  settles it or while one is asking the server. What was found is about the
  event as it was, and the booking's own job is about to write it anew. So an
  answer counts only for the booking it was asked about, at the time and with
  the event it had then; any other booking's check stays outstanding. And the
  wait is counted from the last change of the booking if that came later.

  The bulk-deletion breaker (`SyncReconciler`) comes first: a batch it refuses
  is neither looked up nor recorded missing, so this wait starts once it lets
  the batch through.

  ## A booking made into a series

  Once the host has its event repeat, a booking is cached as one row for each
  occurrence, none of them under the UID the booking is linked by. It is then
  linked to them by the UID of their series (`with_series/3`), and its event
  counts as missing only with every occurrence. One the host removed, even that
  at the booking's own time, may have been moved.

  `SyncReconciler` takes the steps in turn:

    1. `with_series/3` and `look_up/2`, before its transaction, since the
       latter asks the server.
    2. `outstanding/3`, inside the transaction, names the events whose cached
       rows have to stay. The row is the only link from a deleted resource to
       its booking, so once it is gone the question cannot be asked again.
    3. `record_settled/3`, in the same transaction, records on the bookings
       that their events were deleted, and queues the email telling the host of
       those it could not decide about, so that a run that stops at any point
       after the rows are gone still has the first cancelled and the host told
       of the others.
    4. `settle/4`, after the commit, cancels the bookings recorded deleted, and
       points the moved ones at their new calendar.

  A moved event may be read in its new calendar first. Its booking is then
  followed from the arrival (`follow_arrivals/2`), and its cached row is the new
  calendar's by the time the old one is read, which finds nothing missing.

  ## Whose calendar

  An event found in another person's calendar may be their own copy of it
  (`BookedEvent`). It keeps the booking, as nothing proves the host's event
  deleted, but the booking is not pointed at it.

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
  alias Tymeslot.Integrations.Calendar.CalDAV.BookedEvent
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarResourceQueries
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Shared.FailureLevel
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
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

  @typedoc """
  A cached event missing from its calendar. `series_uid` names the series it is
  an occurrence of, when that is missing whole (`with_series/3`).
  """
  @type ref :: %{
          required(:uid) => String.t(),
          required(:provider_event_id) => String.t() | nil,
          optional(:series_uid) => String.t()
        }

  @typedoc """
  What the account said of a booking's event: `:gone` from every calendar, and
  missing for `settle_seconds/0`, `{:found, events}` as they stand now,
  `:refused` for good, or `:unanswered` for now.
  """
  @type answer :: :gone | {:found, [CalendarEvent.t()]} | :refused | :unanswered

  @typedoc """
  Answers by meeting id, each with the event and the time it was asked about
  (`CalendarEventMapping.missing_notice/1`). A booking not asked about has none.
  """
  @type answers :: %{optional(String.t()) => {String.t(), answer()}}

  @doc """
  How long after a sync first found an event missing its booking may be
  cancelled, or its host told, so how much later a sync has to run to settle
  the check.
  """
  @spec settle_seconds() :: pos_integer()
  def settle_seconds, do: @settle_seconds

  @doc """
  `missing` with the `series_uid` of each occurrence of a series of which none
  is left, neither cached beside `missing` nor among `arrived`, the events of
  the same read.
  """
  @spec with_series(CalendarIntegrationSchema.t(), [ref()], [CalendarEvent.t()]) :: [ref()]
  def with_series(_integration, [], _arrived), do: []

  def with_series(integration, missing, arrived) do
    uids = Enum.map(missing, & &1.uid)
    series = ProviderCalendarResourceQueries.series_uids(integration.id, uids)
    read = arrived |> MapSet.new(& &1.uid) |> MapSet.union(Sync.series_uids(arrived))

    case series |> Map.values() |> Enum.uniq() |> Enum.reject(&(&1 in read)) do
      [] ->
        missing

      unread ->
        cached =
          ProviderCalendarResourceQueries.series_cached_beside(integration.id, unread, uids)

        whole = MapSet.difference(MapSet.new(unread), cached)

        Enum.map(missing, fn ref ->
          if series[ref.uid] in whole, do: Map.put(ref, :series_uid, series[ref.uid]), else: ref
        end)
    end
  end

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
        client = BookedEvent.search_client(integration)
        calendars = BookedEvent.calendars(integration, client)
        deadline = lookup_deadline()

        for {meeting, refs} <- bookings, BookedEvent.before?(deadline), into: %{} do
          answer =
            case BookedEvent.find(
                   integration,
                   client,
                   calendars,
                   meeting.calendar_uid,
                   deadline
                 ) do
              {:failed, reason} -> failed(integration, meeting, refs, reason)
              :gone -> gone(integration, meeting, refs)
              found -> found
            end

          {meeting.id, {CalendarEventMapping.missing_notice(meeting), answer}}
        end
    end
  end

  @doc """
  Those of `refs` linked to a booking whose event `answers` does not settle,
  a booking linked or moved since the lookups included.
  """
  @spec outstanding(CalendarIntegrationSchema.t(), [ref()], answers()) :: [ref()]
  def outstanding(integration, refs, answers) do
    for {meeting, refs} <- linked_bookings(integration, refs),
        answer(answers, meeting) == :unanswered,
        ref <- refs,
        do: ref
  end

  @doc """
  Records the deletion of the events of the bookings linked to `refs` that
  `answers` says are gone, and answers those bookings, for `settle/4`. The
  hosts of those whose lookup was refused are told their event is missing.

  To be called in the transaction that deletes their cached rows, which it
  rolls back when a host's email cannot be queued: with the rows gone, no
  later sync would ask again.
  """
  @spec record_settled(CalendarIntegrationSchema.t(), [ref()], answers()) :: [MeetingSchema.t()]
  def record_settled(_integration, _refs, answers) when answers == %{}, do: []

  def record_settled(integration, refs, answers) do
    # In one order, as every transaction holding several meetings takes them.
    for {meeting, _refs} <- integration |> linked_bookings(refs) |> Enum.sort_by(&booking_id/1),
        recorded = record(answer(answers, meeting), meeting),
        do: recorded
  end

  defp record(:gone, meeting), do: ExternalCalendar.record_deletion(meeting)

  defp record(:refused, meeting) do
    with {:error, reason} <- ExternalCalendar.notify_event_missing(meeting),
         do: Repo.rollback(reason)

    nil
  end

  defp record(_moved_or_unanswered, _meeting), do: nil

  defp booking_id({meeting, _refs}), do: meeting.id

  # What `answers` says of `meeting` as it stands.
  defp answer(answers, meeting) do
    with {asked_about, answer} <- answers[meeting.id],
         true <- asked_about == CalendarEventMapping.missing_notice(meeting) do
      answer
    else
      _not_asked_about -> :unanswered
    end
  end

  @doc """
  Acts on `answers` for the bookings linked to `refs`, whose cached rows are
  deleted, and cancels those `record_settled/3` answered. Calls the server, so
  only to be called once that transaction is committed.
  """
  @spec settle(CalendarIntegrationSchema.t(), [ref()], answers(), [MeetingSchema.t()]) :: :ok
  def settle(_integration, _refs, answers, _gone) when answers == %{}, do: :ok

  def settle(integration, refs, answers, gone) do
    bookings = linked_bookings(integration, refs)

    for {meeting, _refs} <- bookings, {:found, events} <- [answer(answers, meeting)] do
      if follow_move(integration, meeting, found_in(events)) do
        # Its calendar may not be synced, so a change of time made along with
        # the move is reconciled here.
        Sync.post_commit_reconciliation(integration, events)
      end
    end

    Enum.each(gone, &ExternalCalendar.cancel_recorded_deletion/1)
  end

  @doc """
  Points the bookings linked to `arrived`, the events a sync has just read, at
  the calendar they were read from, when it is not the one a booking names and
  that one no longer has the event. The event may stand in both: a copy is no
  move, so the calendar the booking names is asked first. Unless it answers
  that the event is gone, within `@lookup_budget_ms` for them all, the booking
  stays as it is until the event is next read, at the daily full fetch at the
  latest. Answers the bookings pointed elsewhere.

  A booking made into a series is followed by any of its occurrences.

  Calls the server, so never to be called inside a transaction.
  """
  @spec follow_arrivals(CalendarIntegrationSchema.t(), [CalendarEvent.t()]) :: [
          MeetingSchema.t()
        ]
  def follow_arrivals(integration, arrived) do
    bookings = linked_bookings(integration, Enum.map(arrived, &arrival/1))

    # That of a single event is withdrawn as the event is reconciled.
    for {meeting, [%{series_uid: series_uid, provider_calendar_id: path} | _occurrences]}
        when is_binary(series_uid) <- bookings,
        do: ExternalCalendar.withdraw_missing_notice(meeting, path)

    case bookings |> misplaced() |> Enum.take_random(@max_lookups) do
      [] ->
        []

      moves ->
        client = BookedEvent.search_client(integration)
        deadline = lookup_deadline()

        for {meeting, path} <- moves,
            named = {:ok, [meeting.calendar_path]},
            BookedEvent.find(integration, client, named, meeting.calendar_uid, deadline) ==
              :gone,
            follow_move(integration, meeting, path),
            do: meeting
    end
  end

  defp arrival(event) do
    event
    |> Map.take([:uid, :provider_event_id, :provider_calendar_id])
    |> Map.put(:series_uid, Sync.series_uid(event))
  end

  # The bookings whose event was read from another calendar than they name,
  # with that calendar. A booking that names none is in the default one, which
  # its writes find by themselves.
  defp misplaced(bookings) do
    for {meeting, [%{provider_calendar_id: path} | _occurrences]} <- bookings,
        is_binary(path) and is_binary(meeting.calendar_path),
        not UriUtils.uri_safe_match?(path, meeting.calendar_path),
        do: {meeting, path}
  end

  # The bookings a deletion would cancel, each with the refs that name its
  # event, by itself or as its series.
  defp linked_bookings(_integration, []), do: []

  defp linked_bookings(integration, refs) do
    identifiers = refs |> Enum.flat_map(&identifiers/1) |> Enum.uniq()

    meetings =
      ExternalCalendar.list_meetings_by_calendar_identifiers(integration.id, identifiers)

    refs
    |> Enum.group_by(fn ref -> ref |> identifiers() |> Enum.find_value(&meetings[&1]) end)
    |> Enum.filter(fn {meeting, _refs} -> meeting && CancellationCheck.cancellable?(meeting) end)
  end

  defp identifiers(ref),
    do: ExternalCalendar.calendar_event_identifiers(ref) ++ List.wrap(ref[:series_uid])

  defp lookup_deadline, do: Clock.monotonic_ms() + @lookup_budget_ms

  defp gone(integration, meeting, refs) do
    if settled?(integration, meeting, refs) do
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
    final? =
      if BookedEvent.passing?(reason),
        do: missing_since_before?(integration, refs, seconds_ago(@give_up_after_seconds)),
        else: settled?(integration, meeting, refs)

    if final? do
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

  # Whether the event has been missing for as long as a client takes to move it,
  # and the booking unchanged for as long. Any change to the booking counts, as
  # none says that it moved: at worst the next sync settles it instead.
  defp settled?(integration, meeting, refs) do
    cutoff = seconds_ago(@settle_seconds)

    DateTime.before?(meeting.updated_at, cutoff) and
      missing_since_before?(integration, refs, cutoff)
  end

  # Whether an earlier sync, before `cutoff`, recorded the event missing.
  defp missing_since_before?(integration, refs, cutoff) do
    uids = Enum.map(refs, & &1.uid)

    case ProviderCalendarEventQueries.min_missing_since_for_uids(integration.id, uids) do
      nil -> false
      missing_since -> DateTime.before?(missing_since, cutoff)
    end
  end

  defp seconds_ago(seconds), do: DateTime.add(Clock.utc_now(), -seconds, :second)

  defp found_in(events), do: Enum.find_value(events, & &1.provider_calendar_id)

  # Whether the event at `path` is taken for the booking's own, and the booking
  # pointed there. The search can find the event in a calendar the integration
  # does not list, or in another person's, and the path is then left as it is.
  defp follow_move(integration, meeting, path) do
    calendar_id = BookedEvent.own_calendar(integration, meeting.calendar_path, path)

    if calendar_id && not UriUtils.uri_safe_match?(calendar_id, meeting.calendar_path),
      do: ExternalCalendar.record_calendar_path(meeting, calendar_id)

    Logger.info("A booking's CalDAV event is in another calendar; keeping the booking",
      calendar_integration_id: integration.id,
      meeting_id: meeting.id,
      calendar_path: path,
      followed: calendar_id != nil
    )

    calendar_id != nil
  end
end
