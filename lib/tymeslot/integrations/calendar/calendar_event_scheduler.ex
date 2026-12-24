defmodule Tymeslot.Integrations.Calendar.CalendarEventScheduler do
  @moduledoc """
  Schedules calendar event jobs via Oban.

  Enqueues calendar event update, deletion and replacement jobs. Creation jobs are
  enqueued by `Tymeslot.Bookings.CalendarJobs.schedule_job/2` instead. Each
  function constructs the appropriate Oban job via
  `Tymeslot.Workers.CalendarEventWorker.new/2` and inserts it into the
  database. Uniqueness constraints on each job
  type prevent duplicate operations within the configured windows.

  Callers should reference this module directly — no delegation functions
  exist on `Tymeslot.Workers.CalendarEventWorker`.
  """

  alias Tymeslot.Workers.CalendarEventWorker

  # A job that is still waiting will read the meeting when it runs, so a second
  # one for the same work would only repeat it. A job that is already
  # *executing* has read it, and nothing it learns afterwards can reach the
  # event it is writing.
  #
  # For a create that costs nothing: whatever changes once it has begun asks
  # for an update or a deletion of its own. An update carries the meeting's
  # current state, so collapsing one into a running job silently drops whatever
  # prompted it. That is how a video link goes missing from the host's calendar entry: approving a
  # booking enqueues an update, the video room is created moments later while
  # that update is still in flight, and the update `Meetings.VideoRooms` then
  # enqueues to carry the link is dropped as a duplicate of the one that has
  # already read the meeting without it.
  #
  # A replacement is the same case. It decides between replacing the event and
  # only updating it on the meeting it reads, so one collapsed into a running
  # replacement that has already chosen to update is lost: a booking moved
  # back to Teams and then away again while that update is on the wire keeps
  # the Teams meeting on its event. A second replacement of the same event
  # costs nothing when it follows one that did replace it: it finds the
  # meeting on the new event and only deletes the old one, which is gone.
  #
  # So is a deletion: it deletes the event the meeting named when it read it.
  # For a booking cancelled while its event was being created that is none, or
  # an earlier one, and the create then asks for another deletion, of the event
  # it wrote. Collapsed into the one still running, that event stays in the
  # calendar. A second deletion of the same event finds it gone.
  #
  # Enqueuing it is half the fix. `Workers.CalendarEventWorker` holds the new
  # job behind the one in flight, so the two do not write at once — the server
  # would refuse the second conditional PUT, and the write that carries the
  # link would be the one refused.
  @waiting_states [:available, :scheduled, :retryable]
  @waiting_or_running_states [:executing | @waiting_states]

  @unique_period_seconds 300

  @doc """
  For how long after it was enqueued a waiting calendar job takes in another
  one for the same work, in seconds.
  """
  @spec unique_period() :: pos_integer()
  def unique_period, do: @unique_period_seconds

  @doc """
  The Oban `unique` states a calendar job of `action` may be collapsed into.

  Exposed so `Tymeslot.Bookings.CalendarJobs.schedule_job/2`, which enqueues
  the same worker, cannot drift from the rule here.
  """
  @spec unique_states(String.t()) :: [atom()]
  def unique_states("create"), do: @waiting_or_running_states
  def unique_states(_action), do: @waiting_states

  @doc """
  Schedules calendar event update with medium priority.
  """
  @spec schedule_calendar_update(String.t() | integer()) ::
          {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()}
  def schedule_calendar_update(meeting_id) do
    %{"action" => "update", "meeting_id" => meeting_id}
    |> CalendarEventWorker.new(
      queue: :calendar_events,
      # Medium priority for updates
      priority: 2,
      unique: [
        period: @unique_period_seconds,
        fields: [:args, :queue],
        keys: [:action, :meeting_id],
        states: unique_states("update")
      ]
    )
    |> Oban.insert()
  end

  @doc """
  Schedules calendar event deletion with high priority.
  """
  @spec schedule_calendar_deletion(String.t() | integer()) ::
          {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()}
  def schedule_calendar_deletion(meeting_id) do
    %{"action" => "delete", "meeting_id" => meeting_id}
    |> CalendarEventWorker.new(
      queue: :calendar_events,
      # High priority for deletions
      priority: 1,
      unique: [
        period: @unique_period_seconds,
        fields: [:args, :queue],
        keys: [:action, :meeting_id],
        states: unique_states("delete")
      ]
    )
    |> Oban.insert()
  end

  @doc """
  Schedules the replacement of a meeting's calendar event `event_id` with a
  fresh one written from the meeting as it now stands.

  For an event that carries something an update cannot take off it: a
  Microsoft Teams meeting attached to the booking's own Outlook event, which
  Graph keeps for good once set (see
  `Tymeslot.Meetings.CalendarEventReplacement.replace/3`). The event's id travels in
  the args, so a retry after the new event was written still knows which one
  to delete, and a later replacement of that new event is its own job rather
  than a duplicate of this one. So does its iCalendar UID `ical_uid`, where
  known, by which it is found if the host has moved it.
  """
  @spec schedule_calendar_replacement(String.t(), String.t(), String.t() | nil) ::
          {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()}
  def schedule_calendar_replacement(meeting_id, event_id, ical_uid \\ nil)
      when is_binary(meeting_id) and is_binary(event_id) do
    %{
      "action" => "replace",
      "meeting_id" => meeting_id,
      "event_id" => event_id,
      "event_ical_uid" => ical_uid
    }
    |> CalendarEventWorker.new(
      queue: :calendar_events,
      priority: 2,
      unique: [
        period: @unique_period_seconds,
        fields: [:args, :queue],
        keys: [:action, :meeting_id, :event_id],
        states: unique_states("replace")
      ]
    )
    |> Oban.insert()
  end
end
