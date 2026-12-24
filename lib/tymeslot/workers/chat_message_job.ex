defmodule Tymeslot.Workers.ChatMessageJob do
  @moduledoc """
  What the Slack and Telegram workers share beyond
  `Tymeslot.Workers.MeetingNotificationJob`: what identifies a message, the
  retry schedule, and the check that its news still holds.

  A message is built from the meeting as it stands when the job runs, and an
  outage at the provider can keep it waiting for most of an hour. Every
  attempt therefore asks `still_owed/2` first, so that a booking called off
  meanwhile is not announced after its cancellation.
  """

  alias Tymeslot.BookingSeries.Automation
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Notifications.Actor
  alias Tymeslot.Notifications.EventTypes
  alias Tymeslot.Notifications.Relevance
  alias Tymeslot.Workers.Backoff
  alias Tymeslot.Workers.MeetingNotificationJob

  require Logger

  # Five attempts over about 42 minutes, so a provider's short outage neither
  # loses a message nor counts towards switching the integration off.
  @backoff_seconds [30, 120, 600, 1_800]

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
      (`still_owed/2`).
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
      |> put_moved_to(opts[:start_time])
      |> Actor.put_arg(opts[:acted_by]),
      participant_id,
      @unique_keys,
      queue: queue
    )
  end

  defp put_series(args, nil), do: args
  defp put_series(args, series) when is_map(series), do: Map.put(args, "series", series)

  defp put_moved_to(%{"event_type" => @rescheduled} = args, %DateTime{} = start_time),
    do: Map.put(args, "moved_to", DateTime.to_iso8601(start_time))

  defp put_moved_to(args, _start_time), do: args

  @doc "The retry schedule: 30 seconds, then 2, 10 and 30 minutes."
  @spec backoff(Oban.Job.t()) :: pos_integer()
  def backoff(%Oban.Job{attempt: attempt}), do: Backoff.ladder(attempt, @backoff_seconds)

  @doc """
  Whether the message a job's `args` describe is still worth sending about
  `meeting`, as it now stands: by the rules in
  `Tymeslot.Notifications.Relevance`, and

    * a reschedule only while the meeting starts when that move put it: a
      later move has a message of its own;
    * a series booked only until the series is cancelled.
  """
  @spec still_owed(map(), MeetingSchema.t()) :: :ok | {:error, :overtaken}
  def still_owed(%{"event_type" => event_type} = args, meeting) do
    if Relevance.relevant?(Relevance.channel_event(event_type, meeting)) and
         Relevance.stands?(event_type, meeting) and
         starts_where_moved?(args, meeting) and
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

  # Jobs queued without the time are sent whatever the meeting's time is now.
  defp starts_where_moved?(%{"moved_to" => moved_to}, meeting) do
    {:ok, moved_to, _offset} = DateTime.from_iso8601(moved_to)
    DateTime.compare(meeting.start_time, moved_to) == :eq
  end

  defp starts_where_moved?(_args, _meeting), do: true
end
