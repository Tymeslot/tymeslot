defmodule Tymeslot.Meetings.Workers.ExternalDeletionWorker do
  @moduledoc """
  Cancels a booking whose calendar event was deleted outside Tymeslot, when the
  sync that learnt of it did not get that far: its process stopped, or the
  cancellation failed (`Tymeslot.Meetings.ExternalDeletion`).

  Queued with every such deletion, and mostly finds the booking cancelled. A
  cancellation that goes on failing is tried again at growing intervals, about
  two weeks in all, and holds up neither the calendar's sync nor any other
  booking.
  """

  use Oban.Worker,
    queue: :calendar_events,
    max_attempts: 18,
    unique: [
      period: :infinity,
      keys: [:meeting_id, :deletion],
      states: [:available, :scheduled, :retryable]
    ]

  alias Oban.Worker, as: ObanWorker
  alias Tymeslot.Meetings.ExternalDeletion
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Workers.Backoff

  # Long enough for the sync that recorded the deletion to cancel the booking
  # itself.
  @first_look_seconds 300
  @retry_seconds [300, 900, 3600, 21_600, 86_400]

  @doc "Queues the cancellation `meeting` is owed for `deletion`."
  @spec enqueue(MeetingSchema.t(), String.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(%MeetingSchema{id: meeting_id}, deletion) do
    %{"meeting_id" => meeting_id, "deletion" => deletion}
    |> new(schedule_in: @first_look_seconds)
    |> Oban.insert()
  end

  @impl ObanWorker
  def perform(%Oban.Job{args: %{"meeting_id" => meeting_id, "deletion" => deletion}}),
    do: ExternalDeletion.resume(meeting_id, deletion)

  @impl ObanWorker
  def backoff(%Oban.Job{attempt: attempt}), do: Backoff.ladder(attempt, @retry_seconds)
end
