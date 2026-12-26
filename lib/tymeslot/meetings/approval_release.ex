defmodule Tymeslot.Meetings.ApprovalRelease do
  @moduledoc """
  The release half of the manual-approval gate: every exit that ends a held
  request without a meeting (`decline/2`, `expire/1`, `withdraw/2`).

  `Tymeslot.Meetings.Approval` is the entry point and delegates these
  functions here; its moduledoc explains what each exit means and why they
  all race one another. Every release goes through the same single guarded
  write as an approval, `MeetingTransitionQueries.transition_from_awaiting_approval/2`,
  so exactly one exit wins. What the attendee paid is refunded in the same
  transaction as that write (`Tymeslot.Meetings.ApprovalRefunds`), which also
  queues every job the release owes: taking the hold off the host's calendar
  and the room off the video provider, and telling the invitee. A release none
  of these could be queued for is undone, and answers `:not_scheduled`.
  """

  require Logger

  alias Tymeslot.Availability
  alias Tymeslot.Bookings.Telemetry
  alias Tymeslot.BookingSeries.Approval, as: SeriesApproval
  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.MeetingPayments.RefundSchema
  alias Tymeslot.Meetings.Approval
  alias Tymeslot.Meetings.ApprovalJobs
  alias Tymeslot.Meetings.ApprovalRefunds
  alias Tymeslot.Meetings.CommittedStep
  alias Tymeslot.Meetings.MeetingDeliveryQueries
  alias Tymeslot.Meetings.MeetingSchema, as: Meeting
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.MeetingTransitionQueries
  alias Tymeslot.Meetings.ProviderRelease
  alias Tymeslot.Notifications.Events
  alias Tymeslot.Notifications.Orchestrator
  alias Tymeslot.Repo
  alias Tymeslot.Utils.TextLength
  alias Tymeslot.Validation.Constraints

  @typedoc "What `withdraw_settling/3` runs in the release's transaction."
  @type settle :: (Meeting.t(), RefundSchema.t() | :none -> term())

  @doc """
  Declines a held booking, releasing the slot.

  `reason` is the host's optional note to the invitee; `nil` and an empty
  string both mean "no reason given" and are stored as `nil` so the templates
  have one absence to test rather than two.
  """
  @spec decline(Meeting.t(), String.t() | nil) :: {:ok, Meeting.t()} | {:error, Approval.error()}
  def decline(%Meeting{} = meeting, reason \\ nil) do
    case SeriesApproval.for_session(meeting, {:decline, reason}) do
      :not_in_series ->
        now = Clock.utc_now()
        release(meeting, :cancelled, decline_changes(reason, now), now)

      answered ->
        answered
    end
  end

  @doc "What a decline writes besides its status: the reason, capped, and when."
  @spec decline_changes(String.t() | nil, DateTime.t()) :: keyword()
  def decline_changes(reason, %DateTime{} = now) do
    [
      decline_reason: normalise_reason(reason),
      approval_declined_at: DateTime.truncate(now, :second)
    ]
  end

  @doc """
  Releases a held booking whose deadline has passed.

  Distinct from `decline/2` only in the status recorded and, downstream, in
  what the invitee is told. Both free the slot identically. The request is
  dated as resolved at its deadline (`MeetingState.lapsed_at/2`), however
  late this runs.
  """
  @spec expire(Meeting.t()) :: {:ok, Meeting.t()} | {:error, Approval.error()}
  def expire(%Meeting{} = meeting) do
    case SeriesApproval.for_session(meeting, :expire) do
      :not_in_series ->
        ended_at = MeetingState.lapsed_at(meeting.approval_deadline_at, Clock.utc_now())
        release(meeting, :expired, [], ended_at)

      answered ->
        answered
    end
  end

  @doc """
  Withdraws a held request outside of the host's own decision: the invitee
  changed their mind, or an external actor (the host deleting the tentative
  hold from their own calendar) is treated as having withdrawn it on their
  behalf. `Bookings.Cancel` is the only caller.

  Guarded exactly like `decline/2` and `expire/1` — the same
  `transition_from_awaiting_approval/2` — so a withdrawal cannot race a
  host's answer or the expiry sweep into overwriting `:confirmed` back to
  `:cancelled`, and cannot double-refund a request the sweep already
  released. Neither `approval_resolved_at` nor `approval_declined_at` is set:
  the first means "the host decided" and the second "the host refused", and a
  withdrawal is neither. `declined?/1` is what the request page and the
  webhook payload ask, so leaving both unset is what keeps a withdrawal from
  being reported as a decline.

  `extra_changes` lets `Bookings.Cancel` record why (e.g. an external
  calendar deletion) without this module knowing about that reason itself,
  and say who withdrew it: `withdrawn_by: :calendar` for an external
  deletion and `:organizer` for the host, both of which a series is told as
  the host's cancellation, and the default `:attendee` otherwise.
  Notification is deliberately not sent from here: `Bookings.Cancel` queues
  its own ordinary cancellation email in `settle` (`withdraw_settling/3`) for
  every exit it owns, and decline/expire's host-facing wording would be wrong
  for a withdrawal.
  """
  @spec withdraw(Meeting.t(), keyword()) :: {:ok, Meeting.t()} | {:error, Approval.error()}
  def withdraw(%Meeting{} = meeting, extra_changes \\ []) do
    with {:ok, released, _settled} <- withdraw_settling(meeting, nil, extra_changes),
         do: {:ok, released}
  end

  @doc """
  Withdraws a held request as `withdraw/2` does, running `settle` in the
  release's transaction: for a host's cancellation, whose refund must commit
  with it even when the release leaves the payment to the host
  (`ApprovalRefunds.refund_unapproved_request/1`).

  `settle` is given the withdrawn meeting and the refund the release recorded
  itself, or `:none`. What it returns comes back as the third element, `nil`
  without a `settle` and for a series request, which is withdrawn and
  refunded whole. Raising or `Repo.rollback/1` undoes the withdrawal, the
  latter's reason being returned.

  Inside a caller's transaction (`Tymeslot.BookingSeries.Cancel`) nothing has
  committed yet: offering the slot again (`Availability.changed/1`) and
  counting the withdrawal (`Telemetry.request_withdrawn/1`) are then the
  caller's, once it has.
  """
  @spec withdraw_settling(Meeting.t(), settle() | nil, keyword()) ::
          {:ok, Meeting.t(), term()} | {:error, Approval.error() | term()}
  def withdraw_settling(%Meeting{} = meeting, settle, extra_changes \\ []) do
    {withdrawn_by, extra_changes} = Keyword.pop(extra_changes, :withdrawn_by, :attendee)

    case SeriesApproval.for_session(meeting, {:withdraw, withdrawn_by, extra_changes}) do
      :not_in_series -> withdraw_one(meeting, withdrawn_by, extra_changes, settle)
      {:ok, released} -> {:ok, released, nil}
      {:error, _reason} = error -> error
    end
  end

  defp withdraw_one(meeting, withdrawn_by, extra_changes, settle) do
    now = DateTime.truncate(Clock.utc_now(), :second)
    changes = [status: :cancelled, cancelled_at: now] ++ extra_changes

    settle = settle || fn _released, _refund -> nil end

    with {:ok, _released, _settled} = result <- release_settling(meeting, changes, settle) do
      if not MeetingDeliveryQueries.in_transaction?(),
        do: Telemetry.request_withdrawn(withdrawn_by)

      result
    end
  end

  defp release(meeting, status, extra_changes, %DateTime{} = ended_at) do
    ended_at = DateTime.truncate(ended_at, :second)

    changes =
      [status: status, approval_resolved_at: ended_at, cancelled_at: ended_at] ++ extra_changes

    announce = fn released, _refund ->
      with {:error, reason} <- announce_release(released), do: Repo.rollback(reason)
    end

    case release_settling(meeting, changes, announce) do
      {:ok, released, _announced} ->
        Telemetry.request_answered(answer(status))
        {:ok, released}

      {:error, :not_awaiting_approval} = error ->
        error

      {:error, reason} ->
        Logger.error("Release rolled back: what it owes could not be scheduled",
          meeting_id: meeting.id,
          reason: LogFormat.reason(reason)
        )

        {:error, :not_scheduled}
    end
  end

  defp release_settling(meeting, changes, settle) do
    case release_with_refund(meeting, changes, settle) do
      {:ok, released, refund, settled} ->
        Logger.info("Booking request released",
          meeting_id: released.id,
          status: released.status
        )

        if not MeetingDeliveryQueries.in_transaction?(),
          do: Availability.changed(released.organizer_user_id)

        CommittedStep.run(released, "report release refund", fn ->
          ApprovalRefunds.report(refund)
        end)

        {:ok, released, settled}

      {:error, :not_awaiting_approval} = error ->
        Logger.info("Release skipped: request no longer held",
          meeting_id: meeting.id,
          status: meeting.status
        )

        error

      {:error, _undone} = error ->
        error
    end
  end

  # The release, the refund it owes and its jobs commit together. A request
  # released by somebody else first has written nothing, so it is returned
  # rather than rolled back: a caller may hold a transaction of its own.
  defp release_with_refund(meeting, changes, settle) do
    released =
      Repo.transaction(fn ->
        with {:ok, released} <-
               MeetingTransitionQueries.transition_from_awaiting_approval(meeting.id, changes) do
          refund = ApprovalRefunds.refund_unapproved_request(released)

          with {:error, reason} <- clear_released_request(released), do: Repo.rollback(reason)

          {:ok, released, refund, settle(settle, released, refund)}
        end
      end)

    with {:ok, result} <- released, do: result
  end

  defp settle(settle, released, {:ok, recorded}), do: settle.(released, recorded)
  defp settle(settle, released, {:refused, _reason, _context}), do: settle.(released, :none)

  @doc """
  What every release owes, in its transaction: the jobs that would contradict
  the outcome stopped, the hold taken off the host's calendar and the video
  room off the provider. An error is the caller's to roll back.
  """
  @spec clear_released_request(Meeting.t()) :: :ok | {:error, term()}
  def clear_released_request(%Meeting{} = meeting) do
    :ok = ApprovalJobs.cancel(meeting)
    :ok = Orchestrator.cancel_request_notifications(meeting)
    ProviderRelease.release_event_and_room(meeting)
  end

  defp answer(:expired), do: :expired
  defp answer(_declined), do: :declined

  # Tells the invitee, and any guests a reschedule had invited, from email
  # jobs (`Orchestrator.send_request_outcome_notifications/2`), and the
  # integrations.
  defp announce_release(%Meeting{status: :expired} = meeting),
    do: Events.meeting_request_expired(meeting)

  defp announce_release(meeting), do: Events.meeting_declined(meeting)

  @doc """
  Whether releasing this request refunds its payment automatically.

  False only for a request that was a confirmed meeting before a reschedule
  sent it back through the gate (see `ApprovalRefunds.refund_unapproved_request/1`). The
  attendee return page asks this too, so what it promises cannot drift from
  what the release does.
  """
  @spec refunds_on_release?(Meeting.t() | map()) :: boolean()
  def refunds_on_release?(%{first_announced_at: %DateTime{}}), do: false
  def refunds_on_release?(_meeting), do: true

  @doc """
  Whether a meeting ended as a held request the host never approved:
  declined (`decline/2`), expired unanswered (`expire/1`), or withdrawn
  before an answer (`withdraw/2`), which includes one cancelled while its
  payment was still awaited. Whether its payment goes back on its own is
  `refunds_on_release?/1`.

  The status cannot say: a decline and a withdrawal are `:cancelled` like
  any cancelled meeting, and an expiry is `:expired` like a lapsed checkout.
  So it is read from what each exit writes. A decline alone stamps
  `approval_declined_at`. An expiry stamps `approval_resolved_at`, which an
  approval stamps too, so an approved meeting whose reschedule request
  lapsed (`reschedule_requested_at`) is not one. A withdrawal stamps
  neither, and is the one cancelled meeting still carrying the
  `approval_requested_at` of a request nobody answered: every way out of
  the gate into a confirmed meeting stamps `approval_resolved_at`, a
  reschedule onto a type without the gate included
  (`Bookings.RescheduleGate`).
  """
  @spec released_request?(Meeting.t() | map()) :: boolean()
  def released_request?(%{status: :cancelled, approval_declined_at: %DateTime{}}), do: true

  def released_request?(%{
        status: :cancelled,
        approval_requested_at: %DateTime{},
        approval_resolved_at: nil
      }),
      do: true

  def released_request?(%{status: :expired, reschedule_requested_at: %DateTime{}}), do: false
  def released_request?(%{status: :expired, approval_resolved_at: %DateTime{}}), do: true
  def released_request?(_meeting), do: false

  # Capped here rather than only in the form, because the reason is quoted
  # verbatim into an email to a third party and the two places a host can type
  # one are both client-side limits a request can simply not honour.
  defp normalise_reason(nil), do: nil

  defp normalise_reason(reason) when is_binary(reason) do
    case String.trim(reason) do
      "" -> nil
      trimmed -> TextLength.cut(trimmed, Constraints.decline_reason_max_length())
    end
  end
end
