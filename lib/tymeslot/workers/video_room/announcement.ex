defmodule Tymeslot.Workers.VideoRoom.Announcement do
  @moduledoc """
  The event a video room job raises once its room exists, or once it is clear
  the room never will.

  A caller that wants every notification to carry the join link hands the
  whole announcement to `Tymeslot.Workers.VideoRoomWorker` instead of sending
  it before the room is there. Two announcements can be owed that way:

    * `:created`, a new booking. For a solo meeting `Events.meeting_created/1`
      claims the event once per meeting, so a late room after the fallback
      announcement, or a second job for the same meeting, can never announce it
      twice. A booking moved meanwhile has had its claim taken by the move,
      whose notice tells everyone (`Events.take_over_announcement/2`). A group
      meeting instead releases each live seat's own confirmation email, whose
      jobs are uniqued per seat, so re-releasing them is likewise a no-op in the
      common case (see `Events.announce_video_room_outcome/1`).

    * `{:rescheduled, previous, rescheduled_to, opts}`, a reschedule that
      moved the meeting onto a video location it has no room for yet. `opts`
      are the reschedule emails' options, passed on to
      `Events.meeting_rescheduled/3` (`moved_by: :host` for a move the host
      made in their own calendar, `acted_by:` for who moved it). Nothing on the
      meeting records that a reschedule was announced, and `announced_at` is
      the booking's claim, not this one's, so the job itself records when it no
      longer owes the event (see `deliver/3`).

  `:none` is a job for a meeting that was already announced without a room.

  ## Carried in job args

  `Events.meeting_rescheduled/2` takes the meeting as it was before the
  reschedule, which a job cannot hold. The reschedule email reads only that
  meeting's times, so those are what the args carry, as ISO 8601 strings, next
  to the start time the reschedule moved the meeting to. `moved_by: :host` is
  carried as `"moved_by" => "host"`; args without it, as every job enqueued
  before it existed, announce the reschedule as the attendee's.
  """

  alias Oban.Job
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Notifications.Actor
  alias Tymeslot.Notifications.Events
  alias Tymeslot.Notifications.EventTypes
  alias Tymeslot.Notifications.Relevance
  alias Tymeslot.Repo
  alias Tymeslot.Workers.SnoozePolicy
  alias Tymeslot.Workers.VideoRoom.Recovery

  require Logger

  @created EventTypes.to_event_type(:meeting_created)
  @rescheduled EventTypes.to_event_type(:meeting_rescheduled)

  # The job meta saying whether a reschedule's announcement is settled: made, or
  # left to a later reschedule.
  @settled_key "announcement_settled"

  @typedoc "Where the meeting was before a reschedule, as its email reads it."
  @type previous_times :: %{start_time: DateTime.t(), end_time: DateTime.t()}

  @typedoc "The announcement's options (`Events.meeting_rescheduled/3`)."
  @type reschedule_opts :: [{:moved_by, :host} | {:acted_by, Actor.t()}]

  @typedoc "A reschedule's announcement: where the meeting was, and where it went."
  @type rescheduled :: {:rescheduled, previous_times(), DateTime.t(), reschedule_opts()}

  @type t :: :none | :created | rescheduled()

  @doc """
  The reschedule announcement for a meeting moved from `original` to `updated`.
  `opts` are passed on to the reschedule emails (`moved_by:` and
  `acted_by:`) and the chat messages (`acted_by:`).
  """
  @spec rescheduled(MeetingSchema.t(), MeetingSchema.t(), reschedule_opts()) :: rescheduled()
  def rescheduled(
        %MeetingSchema{start_time: start_time},
        %MeetingSchema{} = original,
        opts \\ []
      ) do
    {:rescheduled, %{start_time: original.start_time, end_time: original.end_time}, start_time,
     Keyword.take(opts, [:moved_by, :acted_by])}
  end

  @doc "The job args that encode `announcement`."
  @spec to_args(t()) :: map()
  def to_args(:none), do: %{"announce" => false}
  def to_args(:created), do: %{"announce" => true}

  def to_args({:rescheduled, previous, rescheduled_to, opts}) do
    %{
      "announce" => "rescheduled",
      "previous_start_time" => DateTime.to_iso8601(previous.start_time),
      "previous_end_time" => DateTime.to_iso8601(previous.end_time),
      "start_time" => DateTime.to_iso8601(rescheduled_to)
    }
    |> Map.merge(moved_by_args(opts[:moved_by]))
    |> Actor.put_arg(opts[:acted_by])
  end

  defp moved_by_args(:host), do: %{"moved_by" => "host"}
  defp moved_by_args(nil), do: %{}

  @doc """
  The announcement a job's args encode. Args predating the `announce` key, or
  carrying a value this cannot read, owe nothing.
  """
  @spec from_args(map()) :: t()
  def from_args(%{"announce" => true}), do: :created

  def from_args(
        %{
          "announce" => "rescheduled",
          "previous_start_time" => previous_start,
          "previous_end_time" => previous_end,
          "start_time" => rescheduled_to
        } = args
      ) do
    {:rescheduled, %{start_time: parse!(previous_start), end_time: parse!(previous_end)},
     parse!(rescheduled_to),
     moved_by_opts(args["moved_by"]) ++ acted_by_opts(Actor.from_args(args))}
  end

  def from_args(_args), do: :none

  defp moved_by_opts("host"), do: [moved_by: :host]
  defp moved_by_opts(_absent), do: []

  defp acted_by_opts(nil), do: []
  defp acted_by_opts(actor), do: [acted_by: actor]

  @doc "Whether the job still owes the attendees an announcement."
  @spec owed?(t()) :: boolean()
  def owed?(:none), do: false
  def owed?(_announcement), do: true

  @doc """
  The job meta `announcement` starts with: a reschedule's says that it is not
  settled yet, which `deliver/3` changes once it is.
  """
  @spec to_meta(t()) :: map()
  def to_meta({:rescheduled, _previous, _rescheduled_to, _opts}), do: %{@settled_key => false}
  def to_meta(_announcement), do: %{}

  @doc "The part of `to_meta/1` a job that takes over from `job` starts with."
  @spec carried_meta(Job.t()) :: map()
  def carried_meta(%Job{meta: meta}), do: Map.take(meta, [@settled_key])

  @doc """
  Raises the announcement for `meeting`, as it now stands, on behalf of `job`.

  Recovery announces a meeting without a room and goes on trying for one, so
  the job comes here more than once and must announce only once. A booking
  consults its claim. A reschedule has none, so that it is settled is recorded
  on `job`, in the transaction that queues its notices: a notice that could not
  be queued leaves it owed, and one that was is never raised again.

  Nothing is announced of a meeting that has stopped standing while its room
  was on the way, by the rule its confirmation email is dropped by as it is
  sent (`Tymeslot.Notifications.Email.MeetingEmails`,
  `Tymeslot.Notifications.Email.RescheduleEmails`), so that webhooks, Slack and
  Telegram do not hear of it either
  (`Tymeslot.Notifications.Relevance.stands?/2`).

  A reschedule is not announced either when the meeting no longer starts when
  this reschedule put it: a later reschedule has moved it since, and has told
  the attendees about the meeting it is now.

  An announcement that could not be queued is not made at all, and
  `{:error, {:announcement_failed, reason}}` tells the job to retry.
  """
  @spec deliver(t(), MeetingSchema.t(), Job.t()) :: :ok | {:error, term()}
  def deliver(:none, _meeting, _job), do: :ok

  def deliver(announcement, meeting, job) do
    if stands?(announcement, meeting) do
      announce(announcement, meeting, job)
    else
      Logger.info("Meeting changed before its room existed, not announcing it",
        meeting_id: meeting.id,
        status: meeting.status
      )
    end
  end

  defp stands?(:created, meeting), do: Relevance.stands?(@created, meeting)

  defp stands?({:rescheduled, _previous, _rescheduled_to, _opts}, meeting),
    do: Relevance.stands?(@rescheduled, meeting)

  defp announce(:created, meeting, _job) do
    Logger.info("Announcing the meeting now its room exists", meeting_id: meeting.id)

    with {:error, reason} <- Events.announce_video_room_outcome(meeting),
         do: {:error, {:announcement_failed, reason}}
  end

  defp announce({:rescheduled, _previous, _rescheduled_to, _opts} = reschedule, meeting, job) do
    if settled?(job) do
      Logger.info("Reschedule already settled without a room, not announcing it again",
        meeting_id: meeting.id
      )
    else
      settle_reschedule(reschedule, meeting, job)
    end
  end

  defp settle_reschedule(reschedule, meeting, job) do
    settled =
      Repo.transaction(fn ->
        with :ok <- announce_reschedule(reschedule, meeting),
             :ok <- record_settled(job) do
          :ok
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case settled do
      {:ok, :ok} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to send reschedule notifications from the video room job",
          meeting_id: meeting.id,
          reason: LogFormat.reason(reason)
        )

        {:error, {:announcement_failed, reason}}
    end
  end

  defp announce_reschedule({:rescheduled, previous, rescheduled_to, opts}, meeting) do
    if DateTime.compare(meeting.start_time, rescheduled_to) == :eq do
      Logger.info("Announcing the reschedule now the meeting's room exists",
        meeting_id: meeting.id
      )

      with {:ok, _result} <- Events.meeting_rescheduled(meeting, previous, opts), do: :ok
    else
      Logger.info("Meeting rescheduled again before its room existed, leaving it to that one",
        meeting_id: meeting.id
      )
    end
  end

  defp settled?(%Job{meta: %{@settled_key => settled}}), do: settled

  # A job queued before the key existed: recovery raised its announcement, once,
  # at the fallback attempt.
  defp settled?(job), do: job |> SnoozePolicy.executions() |> Recovery.fallback_attempted?()

  # A job whose row is gone never runs again, so nothing has to remember it.
  defp record_settled(job) do
    case Oban.update_job(job, &%{meta: Map.put(&1.meta, @settled_key, true)}) do
      {:ok, _job} -> :ok
      {:error, :not_found} -> :ok
      {:error, _reason} = error -> error
    end
  end

  defp parse!(iso8601) do
    {:ok, datetime, _offset} = DateTime.from_iso8601(iso8601)
    datetime
  end
end
