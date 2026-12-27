defmodule Tymeslot.Workers.ChannelFanoutWorker do
  @moduledoc """
  Tells the host's webhooks, Telegram chats and Slack channels about one
  booking event.

  The job is inserted in the transaction that makes the change it announces
  (`enqueue/3`), so the change and its announcement commit together or not at
  all. Running it schedules one delivery per subscribed integration
  (`Tymeslot.Notifications.ChannelFanout`), each a job with its own retries.

  The event is announced as it happened, whatever has become of the meeting by
  the time the job runs: the args carry the fields that define it
  (`Tymeslot.Webhooks.MeetingSnapshot`) and the meeting's start time.

  It retries when the host's plan could not be checked and when a delivery
  could not be scheduled. Each channel's deliveries commit with a claim on the
  channel, so a later run, or one rescued after a node stopped, reaches only
  the channels still owed.
  """

  use Oban.Worker,
    queue: :webhooks,
    max_attempts: 5,
    priority: 1

  require Logger

  alias Tymeslot.Infrastructure.ExpectedJobOutcome
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.SeatView
  alias Tymeslot.Notifications.Actor
  alias Tymeslot.Notifications.ChannelFanout
  alias Tymeslot.Notifications.EventTypes
  alias Tymeslot.Webhooks.MeetingSnapshot

  @behaviour ExpectedJobOutcome

  @booking_gone "Meeting or seat not found"

  @impl ExpectedJobOutcome
  def expected_outcome?(reason), do: reason == @booking_gone

  @doc """
  Queues `event` about `meeting`, a meeting row or one seat of a group
  meeting (`Tymeslot.Meetings.SeatView`), as it stands now. `acted_by` is who
  cancelled or moved it.

  For the transaction that makes the change: on `{:error, reason}` the caller
  rolls it back.
  """
  @spec enqueue(atom(), MeetingSchema.t(), Actor.t() | nil) :: :ok | {:error, term()}
  def enqueue(event, %MeetingSchema{} = meeting, acted_by \\ nil) do
    job =
      %{
        "event_type" => EventTypes.to_event_type(event),
        "meeting_id" => meeting.id,
        "participant_id" => SeatView.participant_id(meeting),
        "snapshot" => MeetingSnapshot.snapshot(meeting),
        "start_time" => DateTime.to_iso8601(meeting.start_time)
      }
      |> Actor.put_arg(acted_by)
      |> new()

    with {:ok, _job} <- Oban.insert(job), do: :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"event_type" => event_type} = args} = job) do
    case load(args) do
      {:ok, meeting} ->
        event_type
        |> ChannelFanout.dispatch(meeting, acted_by: Actor.from_args(args), job_id: job.id)
        |> ChannelFanout.retryable_only()

      {:error, :not_found} ->
        Logger.info("Meeting or seat not found, discarding its channel notifications",
          event_type: event_type,
          meeting_id: args["meeting_id"],
          participant_id: args["participant_id"]
        )

        {:discard, @booking_gone}
    end
  end

  defp load(%{"meeting_id" => meeting_id, "snapshot" => snapshot} = args) do
    with {:ok, meeting} <- MeetingQueries.get_meeting(meeting_id),
         {:ok, meeting} <- as_seat(meeting, args["participant_id"], snapshot) do
      {:ok, start_time, _offset} = DateTime.from_iso8601(args["start_time"])
      {:ok, %{MeetingSnapshot.replay(meeting, snapshot) | start_time: start_time}}
    end
  end

  defp as_seat(meeting, nil, _snapshot), do: {:ok, meeting}

  defp as_seat(meeting, participant_id, snapshot) do
    SeatView.load(
      meeting,
      participant_id,
      MeetingSnapshot.seats_taken(snapshot),
      MeetingSnapshot.previous_seat(snapshot)
    )
  end
end
