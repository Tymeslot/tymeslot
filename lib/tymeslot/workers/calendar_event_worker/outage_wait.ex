defmodule Tymeslot.Workers.CalendarEventWorker.OutageWait do
  @moduledoc """
  How long a write waits for a calendar that cannot take it at the moment.

  An outage lasts minutes or hours, and nobody is watching a change to an event
  already in the calendar: a moved booking stays at its old time there, and a
  cancelled one goes on blocking it. So an update, a replacement and a deletion
  wait the outage out, each wait twice as long as the one before, from a minute
  up to an hour. The worker allows eleven waits, about six hours, before the job
  starts spending its attempts.

  A create keeps the shorter waits its failures ask for: until it lands, the
  booking is in no calendar at all, which its owner should know soon.

  The owner has to hear of a write that will not land while there is still time
  to make it by hand. A wait that would last past the start of the meeting is
  therefore not begun, whatever the write, and the job goes on to its attempts
  at once. A meeting that is over has nobody left to tell, and waits like any
  other. A wait for the operator is held to the same (`time_for?/2`).
  """

  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.BreakerOutcome
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Workers.CalendarEventWorker.Verdict
  alias Tymeslot.Workers.SnoozePolicy

  @first_wait_seconds 60
  @longest_wait_seconds 3_600

  @doc """
  `verdict` with an outage turned into a wait, or a wait it already is made at
  least as long as this one's turn; a create's is left as it is. A wait not
  begun because the meeting is near is the outage's own error, or `exhausted`
  for a wait that names none.
  """
  @spec pace(Verdict.t(), Oban.Job.t(), String.t()) :: Verdict.t()
  def pace({:snooze, seconds}, %Oban.Job{args: %{"action" => "create"}} = job, exhausted),
    do: wait(job, seconds, {:error, exhausted})

  def pace(verdict, %Oban.Job{args: %{"action" => "create"}}, _exhausted), do: verdict

  def pace({:snooze, seconds}, job, exhausted),
    do: wait(job, max(seconds, next_wait(job)), {:error, exhausted})

  def pace({:error, reason} = error, job, _exhausted) do
    if outage?(reason), do: wait(job, next_wait(job), error), else: error
  end

  def pace(verdict, _job, _exhausted), do: verdict

  # A refused token renewal that gave no reason passes as an outage does.
  defp outage?(:token_refresh_refused), do: true
  defp outage?(reason), do: BreakerOutcome.transient?(reason)

  defp next_wait(job) do
    turn = SnoozePolicy.executions(job)
    min(@first_wait_seconds * 2 ** (turn - 1), @longest_wait_seconds)
  end

  defp wait(job, seconds, otherwise) do
    if time_for?(job, seconds), do: {:snooze, seconds}, else: otherwise
  end

  @doc """
  Whether a wait of `seconds` ends before the meeting of `job` starts, or no
  longer has to: the meeting is over, or gone.
  """
  @spec time_for?(Oban.Job.t(), pos_integer()) :: boolean()
  def time_for?(%Oban.Job{args: %{"meeting_id" => meeting_id}}, seconds) do
    now = Clock.utc_now()

    case MeetingQueries.get_meeting(meeting_id) do
      {:ok, meeting} ->
        DateTime.after?(now, meeting.end_time) or
          DateTime.before?(DateTime.add(now, seconds, :second), meeting.start_time)

      {:error, :not_found} ->
        true
    end
  end
end
