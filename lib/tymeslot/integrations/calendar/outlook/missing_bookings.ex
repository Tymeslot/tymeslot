defmodule Tymeslot.Integrations.Calendar.Outlook.MissingBookings do
  @moduledoc """
  Decides what becomes of the bookings whose Outlook events are reported
  gone, by a change notification answering 404 or by a delta's `@removed`.

  Graph gives an event a new id when it moves to another calendar, so the old
  id is gone exactly as for a deleted event. The event is therefore looked for
  by its iCalendar UID, which a move keeps, before the booking is cancelled
  and its guest told (`Outlook.BookedEvent`). Found, the booking follows it to
  its new id and calendar.

  The lookup is a job's (`Tymeslot.Workers.CheckOutlookBookingWorker`), not
  the sync's. A delta reports a removal once, and its link is also replaced by
  a weekly bootstrap or an expiry, so holding the link back until Graph has
  answered would not keep the removal; a job does, and holds up neither the
  delta nor the notification. A sync takes the first step, the job the second:

    1. `hold_back/3` queues a check for each removal of a live booking's event
       and answers the other removals, which the sync applies at once. The
       cached row stays until the check is done.
    2. `check/3` looks the event up, acts on the answer and drops the row.

  A row holds one event of a meeting (`Outlook.FeedHoldings`), and for a
  booking that has not kept its event's UID is the only link from the event id
  to it. The notification for a moved event's new id can come before the one
  for the old, and the row is then written over, so `watch/2` queues the check
  at that moment, with the UID still at hand.

  A booking is cancelled only when its event's id is gone, every calendar the
  account can write to answered that it has no event with the UID, and the
  booking's own calendar is still one the account reaches. Anything else
  leaves the booking standing: see `Shared.CancellationCheck`. Where that is
  final, because Graph refuses to say, the event's UID is not known or only a
  guest's copy is left, the host is emailed that the event is gone, to cancel
  the booking if the meeting is off. Two reports of one event, a notification
  and a delta say, are two checks, but one email
  (`ExternalCalendar.notify_event_missing/1`).
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Outlook.BookedEvent
  alias Tymeslot.Integrations.Calendar.Outlook.EventNormaliser
  alias Tymeslot.Integrations.Calendar.Outlook.FeedHoldings
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Calendar.SyncBroadcast
  alias Tymeslot.Integrations.Shared.FailureLevel
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Workers.CheckOutlookBookingWorker

  @typedoc """
  Why an event is checked: a feed or a notification reported it gone, or
  another event of the meeting took its row (`:replaced`).
  """
  @type cause :: FeedHoldings.writer() | :replaced

  @typedoc "An event to look for, by its id alone when its UID is not known."
  @type missing :: %{event_id: String.t(), uid: String.t() | nil, cause: cause()}

  @doc """
  Queues a check for each of `removals`, reported by `writer`, whose event a
  live booking is linked to, and answers the others. An event whose UID is not
  known cannot be told moved from deleted: its check only asks whether its id
  is gone, for the host to be told, and its removal is among those answered.
  """
  @spec hold_back(CalendarIntegrationSchema.t(), FeedHoldings.writer(), [FeedHoldings.removal()]) ::
          {:ok, [FeedHoldings.removal()]} | {:error, term()}
  def hold_back(integration, writer, removals) do
    bookings = live_bookings(integration, removals)
    {booked, others} = Enum.split_with(removals, &is_map_key(bookings, &1.provider_event_id))
    uids = known_uids(integration, bookings, booked)
    {known, unknown} = Enum.split_with(booked, &is_map_key(uids, &1.provider_event_id))

    checks = Enum.map(known ++ unknown, &{&1.provider_event_id, uids[&1.provider_event_id]})
    with :ok <- queue(integration, checks, writer), do: {:ok, others ++ unknown}
  end

  @doc """
  Queues a check for each of `replaced`, events whose rows another event of
  the same meeting is taking, that a live booking is linked to. A database
  write only, so it may run in the transaction that writes the rows.
  """
  @spec watch(CalendarIntegrationSchema.t(), [FeedHoldings.removal()]) :: :ok | {:error, term()}
  def watch(integration, replaced) do
    bookings = live_bookings(integration, replaced)

    checks =
      for %{provider_event_id: event_id, uid: uid} <- replaced,
          is_map_key(bookings, event_id),
          uid != event_id,
          do: {event_id, uid}

    queue(integration, checks, :replaced)
  end

  defp queue(integration, checks, cause) do
    Enum.reduce_while(checks, :ok, fn {event_id, uid}, :ok ->
      case CheckOutlookBookingWorker.enqueue(integration.id, %{
             event_id: event_id,
             uid: uid,
             cause: cause
           }) do
        {:ok, _job} -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  # The bookings a deletion would cancel, by the id of their event.
  defp live_bookings(integration, refs) do
    event_ids = for %{provider_event_id: id} when is_binary(id) <- refs, do: id

    integration.id
    |> ExternalCalendar.list_meetings_by_calendar_identifiers(event_ids)
    |> Map.take(event_ids)
    |> Map.filter(fn {_event_id, meeting} -> CancellationCheck.cancellable?(meeting) end)
  end

  # From the report itself, the booking, or what the last sync left.
  defp known_uids(_integration, _bookings, []), do: %{}

  defp known_uids(integration, bookings, removals) do
    event_ids = Enum.map(removals, & &1.provider_event_id)

    recorded =
      for event_id <- event_ids,
          uid = bookings[event_id].provider_event_ical_uid,
          into: %{},
          do: {event_id, uid}

    reported =
      for %{provider_event_id: event_id, uid: uid} <- removals,
          is_binary(uid) and uid != event_id,
          into: %{},
          do: {event_id, uid}

    integration
    |> BookedEvent.ical_uids(event_ids)
    |> Map.merge(recorded)
    |> Map.merge(reported)
  end

  @doc """
  Looks up the event `missing` names and settles the booking linked to it:
  cancelled when the event is gone, pointed at the event's new id and calendar
  when it was moved, and left standing, its host told, when Graph refuses to
  say.

  `{:unanswered, reason}`, with nothing changed, when the lookup failed for the
  moment; with `last?: true` that counts as a refusal. `{:error, reason}` when
  the answer could not be acted on.
  """
  @spec check(CalendarIntegrationSchema.t(), missing(), keyword()) ::
          :ok | {:unanswered, term()} | {:error, term()}
  def check(integration, %{event_id: event_id} = missing, opts \\ []) do
    case live_bookings(integration, [%{provider_event_id: event_id}]) do
      %{^event_id => meeting} ->
        missing = Map.put(missing, :asked_at, DateTime.utc_now(:microsecond))

        integration
        |> look_up(meeting, missing)
        |> settle(integration, meeting, missing, Keyword.get(opts, :last?, false))

      _cancelled_over_or_moved_on ->
        drop_row(integration, missing)
    end
  end

  defp look_up(integration, meeting, missing) do
    BookedEvent.locate(integration, %{
      provider_event_id: missing.event_id,
      ical_uid: missing.uid,
      calendar_id: meeting.calendar_path || integration.default_booking_calendar_id
    })
  end

  # The id answers after all. A notification's 404 was a passing one then, but
  # a feed that dropped the event no longer covers it, as when the host made it
  # a series or moved it past the window the feed reads.
  defp settle({:ok, {_raw, :in_place}}, _integration, _meeting, %{cause: :notification}, _last?),
    do: :ok

  defp settle({:ok, {_raw, :in_place}}, integration, _meeting, missing, _last?),
    do: drop_row(integration, missing)

  defp settle({:ok, {raw, {:moved, calendar_id}}}, integration, meeting, missing, _last?) do
    record_move(integration, meeting, raw, calendar_id, missing.asked_at)
    drop_row(integration, missing)
  end

  # The answer is about the event at the time `meeting` had when it was asked
  # for. A booking moved since stands: the job that writes its new time finds the
  # event missing and writes another.
  defp settle({:error, :not_found}, integration, meeting, %{event_id: event_id} = missing, _last?) do
    asked_about = CalendarEventMapping.missing_notice(meeting)

    with :ok <- drop_row(integration, missing),
         %{^event_id => current} <-
           live_bookings(integration, [%{provider_event_id: event_id}]),
         ^asked_about <- CalendarEventMapping.missing_notice(current) do
      ExternalCalendar.apply_external_calendar_change_to_meeting(current, :deleted)
    else
      {:error, _reason} = error -> error
      _cancelled_over_or_moved_on -> :ok
    end
  end

  # The id is gone, and there is no UID to search the other calendars by.
  defp settle({:error, :unconfirmed}, integration, meeting, %{uid: nil} = missing, _last?) do
    Logger.warning("A booking's Outlook event is gone and its UID unknown; leaving it booked",
      calendar_integration_id: integration.id,
      meeting_id: meeting.id
    )

    leave_booked(integration, meeting, missing)
  end

  # The booking is not a guest's copy of its event, so it is neither pointed
  # at one nor, for want of proof, cancelled.
  defp settle({:error, :guest_copy}, integration, meeting, missing, _last?) do
    Logger.warning(
      "Only a guest's copy of a booking's Outlook event was found; leaving it booked",
      calendar_integration_id: integration.id,
      meeting_id: meeting.id
    )

    leave_booked(integration, meeting, missing)
  end

  defp settle(failure, integration, meeting, missing, last?) do
    reason = failure_reason(failure)

    if passing?(reason) and not last? do
      Logger.log(
        FailureLevel.of(reason),
        "Could not look up a booking's missing Outlook event; asking again later",
        calendar_integration_id: integration.id,
        meeting_id: meeting.id,
        error: LogFormat.reason(reason)
      )

      {:unanswered, reason}
    else
      Logger.warning("Could not look up a booking's missing Outlook event; leaving it booked",
        calendar_integration_id: integration.id,
        meeting_id: meeting.id,
        error: LogFormat.reason(reason)
      )

      leave_booked(integration, meeting, missing)
    end
  end

  defp leave_booked(integration, meeting, missing) do
    with :ok <- drop_row(integration, missing),
         do: ExternalCalendar.notify_event_missing(meeting)
  end

  defp failure_reason({:error, reason, _message}), do: reason
  defp failure_reason({:error, reason}), do: reason

  # The owner may reconnect an account whose credentials are refused, and a
  # calendar deleted or taken back in the middle of the search answers for
  # itself the next time. An exception the breaker caught says nothing at all.
  defp passing?(reason) when reason in [:unauthorized, :unconfirmed], do: true
  defp passing?(reason) when is_exception(reason), do: true
  defp passing?(reason), do: CancellationCheck.passing_failure?(reason)

  # `asked_at` is when the lookup began: what Tymeslot has written to the event
  # since may not be in `raw`.
  defp record_move(integration, meeting, %{"id" => event_id} = raw, calendar_id, asked_at) do
    :ok = ExternalCalendar.record_moved_event(meeting, event_id, calendar_id)

    Logger.info("A booking's Outlook event is in another calendar; keeping the booking",
      calendar_integration_id: integration.id,
      meeting_id: meeting.id
    )

    # The sync that read the event under its new id found no booking linked to
    # it, so a change of time made along with the move is reconciled here.
    {:ok, events} =
      EventNormaliser.normalise_events([raw], %{
        calendar_integration_id: integration.id,
        provider_calendar_id: calendar_id,
        synced_at: asked_at
      })

    Sync.post_commit_reconciliation(integration, events)
  end

  # Another event of the meeting has the row of a replaced one.
  defp drop_row(_integration, %{cause: :replaced}), do: :ok

  defp drop_row(integration, %{event_id: event_id, cause: writer}) do
    case FeedHoldings.forget(integration, writer, [%{provider_event_id: event_id, uid: nil}]) do
      {:ok, []} ->
        :ok

      {:ok, uids} ->
        Sync.invalidate_cache_for_user(integration)
        SyncBroadcast.broadcast_cache_update(integration.user_id, uids)

      {:error, _reason} = error ->
        error
    end
  end
end
