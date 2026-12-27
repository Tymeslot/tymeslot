defmodule Tymeslot.Workers.ChatMessageJob do
  @moduledoc """
  What the Slack and Telegram workers share beyond
  `Tymeslot.Workers.MeetingNotificationJob`: what identifies a message, the
  retry schedule, and the check that its news still holds.

  A message is built from the meeting as it stands when the job runs, and an
  outage at the provider can keep it waiting for most of an hour. Every
  attempt therefore asks `still_owed/3` first, so that a booking called off
  meanwhile is not announced after its cancellation.
  """

  alias Tymeslot.BookingSeries.Automation
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Notifications.Actor
  alias Tymeslot.Notifications.EventTypes
  alias Tymeslot.Notifications.Relevance
  alias Tymeslot.Workers.Backoff
  alias Tymeslot.Workers.MeetingNotificationJob

  require Logger

  # Five attempts over about 42 minutes, so a provider's short outage neither
  # loses a message nor counts towards switching the integration off.
  @backoff_seconds [30, 120, 600, 1_800]

  @created EventTypes.to_event_type(:meeting_created)
  @rescheduled EventTypes.to_event_type(:meeting_rescheduled)

  @unique_keys [:integration_id, :event_type, :meeting_id, :acted_by, :moved_to]

  @typedoc """
  What a message carries beyond its ids:

    * `:series` - the event's `series` object
      (`Tymeslot.BookingSeries.Automation`), which a series event's message
      counts its sessions from.
    * `:acted_by` - who cancelled or moved the meeting, for the message to
      say so. A move by the host is not absorbed by one of the attendee's
      still waiting to be sent.
    * `:start_time` - when the meeting starts as the event fires. A
      reschedule keeps it as the time it moved the meeting to: a move is not
      absorbed by an earlier one still waiting, which is dropped as overtaken
      (`still_owed/3`). A new booking keeps it as the time it was booked
      for.
  """
  @type opts :: [
          series: map() | nil,
          acted_by: Actor.t() | nil,
          start_time: DateTime.t() | nil
        ]

  @doc """
  Schedules `worker`'s message on `queue` for `args`, the integration, event
  type and meeting. `participant_id` names the seat of a group meeting the
  event is about (see `Tymeslot.Meetings.SeatView`), or is `nil` for a solo
  meeting. What identifies a message still waiting to be sent is those, who
  acted and where a move went (see `MeetingNotificationJob.schedule/5`).
  """
  @spec schedule(module(), atom(), map(), binary() | nil, opts()) :: :ok | {:error, term()}
  def schedule(worker, queue, args, participant_id, opts) do
    MeetingNotificationJob.schedule(
      worker,
      args
      |> put_series(opts[:series])
      |> put_start(participant_id, opts[:start_time])
      |> Actor.put_arg(opts[:acted_by]),
      participant_id,
      @unique_keys,
      queue: queue
    )
  end

  defp put_series(args, nil), do: args
  defp put_series(args, series) when is_map(series), do: Map.put(args, "series", series)

  defp put_start(%{"event_type" => @rescheduled} = args, _seat, %DateTime{} = start_time),
    do: Map.put(args, "moved_to", DateTime.to_iso8601(start_time))

  # Not for a seat of a group meeting, whose announcement no move of its
  # session overtakes (`told_by_no_move?/3`). A seat's move above keeps its time
  # only to tell one move from the next.
  defp put_start(%{"event_type" => @created} = args, nil, %DateTime{} = start_time),
    do: Map.put(args, "booked_for", DateTime.to_iso8601(start_time))

  defp put_start(args, _seat, _start_time), do: args

  @doc "The retry schedule: 30 seconds, then 2, 10 and 30 minutes."
  @spec backoff(Oban.Job.t()) :: pos_integer()
  def backoff(%Oban.Job{attempt: attempt}), do: Backoff.ladder(attempt, @backoff_seconds)

  @doc """
  Whether the message a job's `args` describe is still worth sending about
  `meeting`, as it now stands, to an integration that hears
  `subscribed_events` (wire names): by the rules in
  `Tymeslot.Notifications.Relevance`, and

    * a new booking only while it starts when it was booked for, if the
      integration also hears of moves: that message names the same new time,
      and the two would read as two bookings;
    * a new booking even while a move has it waiting for the host's approval:
      approving a booking announced before raises the move alone
      (`Tymeslot.Notifications.Events`), which such an integration would not
      hear of;
    * a reschedule only while the meeting starts when that move put it: a
      later move has a message of its own. A seat of a group meeting that
      changed session is told of whatever its new session's time is now, as
      the host moving that session tells no integration;
    * a series booked only until the series is cancelled.
  """
  @spec still_owed(map(), MeetingSchema.t(), [String.t()]) :: :ok | {:error, :overtaken}
  def still_owed(%{"event_type" => event_type} = args, meeting, subscribed_events) do
    if Relevance.relevant?(Relevance.channel_event(event_type, meeting)) and
         stands?(event_type, meeting) and
         told_by_no_move?(args, meeting, subscribed_events) and
         Automation.stands?(event_type, args["series"]) do
      :ok
    else
      Logger.info("Chat message overtaken while it waited, not sent",
        event_type: event_type,
        meeting_id: meeting.id,
        status: meeting.status
      )

      {:error, :overtaken}
    end
  end

  # A move that sends an announced booking back to the host is told by the
  # approval, as a move: `told_by_no_move?/3` leaves this message to whoever
  # would not hear that.
  defp stands?(@created, meeting),
    do: Relevance.stands?(@created, meeting) or MeetingState.awaiting_approval?(meeting)

  defp stands?(event_type, meeting), do: Relevance.stands?(event_type, meeting)

  # Whether no later move has a message of its own for this integration. Jobs
  # queued without the time are sent whatever the meeting's time is now, and so
  # is a seat's message: moving a planned session tells no integration
  # (`Tymeslot.Meetings.SessionMove`), so nothing would stand in for it.
  defp told_by_no_move?(%{"participant_id" => seat}, _meeting, _events) when seat != nil,
    do: true

  defp told_by_no_move?(%{"moved_to" => moved_to}, meeting, _events),
    do: starts_at?(meeting, moved_to)

  defp told_by_no_move?(%{"booked_for" => booked_for}, meeting, events),
    do: @rescheduled not in events or starts_at?(meeting, booked_for)

  defp told_by_no_move?(_args, _meeting, _events), do: true

  defp starts_at?(meeting, iso8601) do
    {:ok, start_time, _offset} = DateTime.from_iso8601(iso8601)
    DateTime.compare(meeting.start_time, start_time) == :eq
  end
end
