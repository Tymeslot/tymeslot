defmodule Tymeslot.Integrations.Calendar.Google.MissingBookings do
  @moduledoc """
  Decides what becomes of a booking whose Google event is reported missing: by
  the booking calendar's delta (`Google.CancelledBookings`) or by a request for
  the event in the calendar the booking is in (`Google.BookingsElsewhere`).

  The booking's own calendar is asked first, then the others the account can
  write to (`Google.BookedEvent`):

    * An event that stands in the booking's own calendar was not the one
      reported, and the booking is left alone.
    * One found in another calendar was moved there, and the booking follows it.
    * One that no calendar has was deleted, and the booking is cancelled, if
      the event is known to have stood: the delta has just reported it gone
      from there, Tymeslot wrote it, or a sync has seen it
      (`CalendarEventMapping.seen?/1`). Any other may have been deleted long
      ago, with its host and guest agreed on it. The booking stands, and its
      host is told once.

  A calendar the account no longer reaches, one a colleague has stopped sharing
  say, answers as if it had no event. So an event is only taken for deleted
  while the booking's own calendar is among those the account can write to.

  The answer is about the event at the time the booking had when it was asked
  for. A booking moved during the lookup stands: the job that writes its new
  time finds the event missing and writes another.

  ## When Google does not say

  A lookup that fails for the moment changes nothing and is made again by
  `Tymeslot.Workers.CheckGoogleBookingWorker`, for up to three days. One Google
  refuses outright, or still has not answered by then, leaves the booking
  standing for good: a missed cancellation leaves the host a booking to cancel by
  hand, a wrong one has already told the guest. The host is told when the event
  is gone from the calendar it was in and only the search for it failed, and asked
  to cancel the booking if the meeting is off. From then on that is theirs to
  decide: a later check still follows an event that turns up in another calendar,
  but no longer cancels (`CalendarEventMapping.missing_told?/1`).
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.Google.BookedEvent
  alias Tymeslot.Integrations.Calendar.Google.CalendarCopies
  alias Tymeslot.Integrations.Calendar.Google.EventNormaliser
  alias Tymeslot.Integrations.Calendar.Google.WritableCalendars
  alias Tymeslot.Integrations.Calendar.Shared.CancellationCheck
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Integrations.Shared.FailureLevel
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Meetings.ExternalCalendar
  alias Tymeslot.Meetings.MeetingSchema

  @typedoc "The account's calendars, as `WritableCalendars.list/1` answers."
  @type calendars :: {:ok, [map()]} | BookedEvent.failure()

  @doc """
  Looks the event of `meeting` up and settles the booking, as the moduledoc has
  it. A booking that no longer is one a deletion would cancel needs none.

  `{:unanswered, reason}`, with nothing changed, when the lookup failed for the
  moment; with `last?: true` that counts as a refusal.

  Calls Google, so never to be called inside a transaction.
  """
  @spec check(CalendarIntegrationSchema.t(), MeetingSchema.t(), keyword()) ::
          :ok | {:unanswered, term()}
  def check(integration, meeting, opts \\ []) do
    if CancellationCheck.cancellable?(meeting),
      do: settle(integration, meeting, opts),
      else: :ok
  end

  defp settle(integration, meeting, opts) do
    case look_up(integration, meeting, WritableCalendars.list(integration), opts) do
      :gone ->
        ref = %{provider_event_id: CalendarEventMapping.event_identifier(meeting), uid: nil}
        asked_about = %{meeting.id => CalendarEventMapping.missing_notice(meeting)}
        Sync.reconcile_deletions(integration, [ref], asked_about: asked_about)

      :stands ->
        :ok

      {:unanswered, _reason} = unanswered ->
        unanswered
    end
  end

  @doc """
  Whether the event of `meeting` is `:gone`, which leaves the cancellation to
  the caller. `:stands` when the booking is to stand, and has been pointed at
  its event where that was moved.

  Options:

    * `reported_by`: the calendar that has just said it has no such event, and is
      not asked again;
    * `last?`: as `check/3` takes it.
  """
  @spec look_up(CalendarIntegrationSchema.t(), MeetingSchema.t(), calendars(), keyword()) ::
          :gone | :stands | {:unanswered, term()}
  def look_up(integration, meeting, calendars, opts \\ []) do
    own_calendar = calendar_of(meeting)

    case in_own_calendar(integration, meeting, own_calendar, opts[:reported_by]) do
      {:ok, _event} ->
        :stands

      {:error, :not_found} ->
        search(integration, meeting, calendars, opts)

      # Its event may well stand there, so there is nothing to tell the host.
      failure ->
        unsettled(integration, meeting, failure, calendars, opts, fn -> :stands end)
    end
  end

  @doc """
  Records of `meeting` that its event stood until `calendar_id`, whose report
  is to be looked into later, said that it is gone, if that is the calendar the
  booking is in.
  """
  @spec record_reported(CalendarIntegrationSchema.t(), MeetingSchema.t(), String.t()) :: :ok
  def record_reported(integration, meeting, calendar_id) do
    if reported_by?(integration, calendar_of(meeting), calendar_id),
      do: CalendarEventMapping.record_found(integration, meeting),
      else: :ok
  end

  @doc """
  The calendar `meeting` is booked into. One that names none was written to the
  account's default one.
  """
  @spec calendar_of(MeetingSchema.t()) :: String.t()
  def calendar_of(%{calendar_path: path}) when is_binary(path) and path != "", do: path

  def calendar_of(_meeting), do: default_calendar()

  @doc "The calendar of a booking that names none: the account's default one."
  @spec default_calendar() :: String.t()
  def default_calendar, do: Defaults.booking_calendar_id(%{default_booking_calendar_id: nil})

  defp in_own_calendar(integration, meeting, own_calendar, reported_by) do
    if reported_by?(integration, own_calendar, reported_by),
      do: {:error, :not_found},
      else: BookedEvent.in_calendar(integration, own_calendar, event_id(meeting))
  end

  defp reported_by?(_integration, _own_calendar, nil), do: false

  defp reported_by?(integration, own_calendar, reported_by),
    do: CalendarCopies.same_calendar?(integration, own_calendar, reported_by)

  defp event_id(meeting), do: CalendarEventMapping.event_identifier(meeting)

  defp search(integration, meeting, calendars, opts) do
    own_calendar = calendar_of(meeting)
    asked = Enum.reject([own_calendar, opts[:reported_by]], &is_nil/1)
    reported? = reported_by?(integration, own_calendar, opts[:reported_by])
    known? = reported? or CalendarEventMapping.seen?(meeting)
    read_at = DateTime.utc_now(:microsecond)

    with {:ok, listed} <- calendars,
         {:error, :not_found} <-
           BookedEvent.elsewhere(integration, listed, event_id(meeting), asked),
         true <- reported? or WritableCalendars.any_named?(listed, own_calendar) do
      cond do
        CalendarEventMapping.missing_told?(meeting) -> :stands
        known? -> :gone
        true -> never_seen(integration, meeting)
      end
    else
      {:ok, {event, calendar_id}} ->
        follow(integration, meeting, {event, calendar_id, read_at}, known?)
        :stands

      unproven ->
        failure = if unproven, do: unproven, else: {:error, :calendar_out_of_reach}

        unsettled(integration, meeting, failure, calendars, opts, fn -> tell_host(meeting) end)
    end
  end

  defp never_seen(integration, meeting) do
    Logger.info("A booking's Google event was gone when first looked for; leaving it booked",
      calendar_integration_id: integration.id,
      meeting_id: meeting.id
    )

    tell_host(meeting)
  end

  # A notice that cannot be queued leaves the check to be made again.
  defp tell_host(meeting) do
    case ExternalCalendar.notify_event_missing(meeting) do
      :ok -> :stands
      {:error, reason} -> {:unanswered, reason}
    end
  end

  # The calendar moved into may not be synced, so a change of time made along
  # with the move is reconciled here, and one made at an unknown time before
  # accepted.
  defp follow(integration, meeting, {event, calendar_id, _read_at} = read, known?) do
    :ok = ExternalCalendar.record_moved_event(meeting, event["id"], calendar_id)

    Logger.info("A booking's Google event is in another calendar; keeping the booking",
      calendar_integration_id: integration.id,
      meeting_id: meeting.id
    )

    if known?, do: reconcile_times(integration, [read]), else: accept_times(integration, [read])
  end

  @typedoc """
  An event with the calendar it was read from and when that read began: a time
  Tymeslot has written to the event since is not in it.
  """
  @type read :: {map(), String.t(), DateTime.t()}

  @doc "Reconciles the bookings with the times of their events."
  @spec reconcile_times(CalendarIntegrationSchema.t(), [read()]) ::
          :ok | {:error, :end_change_not_followed}
  def reconcile_times(integration, reads),
    do: Sync.post_commit_reconciliation(integration, normalise(integration, reads))

  @doc """
  Takes the times of events met for the first time as the ones later changes
  are measured against (`Sync.accept_calendar_timing/2`).
  """
  @spec accept_times(CalendarIntegrationSchema.t(), [read()]) :: :ok
  def accept_times(integration, reads),
    do: Sync.accept_calendar_timing(integration, normalise(integration, reads))

  defp normalise(integration, reads) do
    Enum.flat_map(reads, fn {event, calendar_id, read_at} ->
      {:ok, normalised} =
        EventNormaliser.normalise_events([event], %{
          calendar_integration_id: integration.id,
          provider_calendar_id: calendar_id,
          synced_at: read_at
        })

      normalised
    end)
  end

  defp unsettled(integration, meeting, failure, calendars, opts, tell_host) do
    reason = elem(failure, 1)

    if passing?(failure, calendars) and not Keyword.get(opts, :last?, false) do
      Logger.log(
        FailureLevel.of(reason),
        "Could not look up a booking's missing Google event; asking again later",
        calendar_integration_id: integration.id,
        meeting_id: meeting.id,
        error: LogFormat.reason(failure)
      )

      {:unanswered, reason}
    else
      Logger.warning("Could not look up a booking's missing Google event; leaving it booked",
        calendar_integration_id: integration.id,
        meeting_id: meeting.id,
        error: LogFormat.reason(failure)
      )

      tell_host.()
    end
  end

  # Google refuses one calendar in the words it refuses the whole account in,
  # which its owner may reconnect.
  defp passing?(_failure, {:error, :unauthorized, _message}), do: true
  defp passing?(failure, _calendars), do: BookedEvent.passing?(failure)
end
