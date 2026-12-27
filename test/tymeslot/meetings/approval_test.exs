defmodule Tymeslot.Meetings.ApprovalTest do
  @moduledoc """
  The manual-approval gate's transitions.

  The tests that matter most here are the concurrency ones: every exit from
  the gate races every other, and the guard that resolves them lives in a
  `WHERE` clause rather than in Elixir, so it has to be exercised against a
  real database rather than reasoned about.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Mox
  import Tymeslot.Factory

  @moduletag :bookings
  @moduletag :meetings

  alias Ecto.Changeset
  alias Ecto.UUID
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.RefundQueries
  alias Tymeslot.MeetingPayments.Workers.ExecuteRefund
  alias Tymeslot.Meetings.Approval
  alias Tymeslot.Meetings.ApprovalJobs
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.Workers.ApprovalExpiryWorker
  alias Tymeslot.Notifications.Orchestrator
  alias Tymeslot.Repo
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeStubResponses
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Validation.Constraints
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.ChannelFanoutWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SendBookingPaymentRefunded
  alias Tymeslot.Workers.VideoSyncWorker

  # Each job a release owes besides its refund, as a failure can strike it.
  @release_jobs [
    {"outcome email", :outcome_email},
    {"calendar deletion", :calendar},
    {"video room deletion", :video_sync},
    {"channel announcement", :fanout}
  ]

  setup :verify_on_exit!

  defp held_meeting(attrs \\ %{}) do
    user = insert(:user)

    defaults = %{
      status: :awaiting_approval,
      organizer_user: user,
      organizer_user_id: user.id,
      approval_requested_at: DateTime.utc_now(:second),
      approval_deadline_at: DateTime.add(DateTime.utc_now(:second), 24, :hour)
    }

    insert(:meeting, Map.merge(defaults, attrs))
  end

  defp reload(meeting), do: Repo.get!(MeetingSchema, meeting.id)

  defp paid_held_meeting(attrs \\ %{}) do
    meeting = held_meeting(attrs)

    insert(:booking_payment, %{
      meeting_id: meeting.id,
      provider_charge_id: "ch_TEST_#{System.unique_integer([:positive])}",
      provider_account_id: "acct_TEST",
      amount_cents: 5000,
      refunded_amount_cents: 0,
      application_fee_cents: 0,
      status: :paid,
      paid_at: DateTime.utc_now(:second)
    })

    meeting
  end

  describe "required?/1" do
    test "follows the meeting type's flag" do
      assert Approval.required?(build(:meeting_type, requires_approval: true))
      refute Approval.required?(build(:meeting_type, requires_approval: false))
    end

    test "no meeting type means no gate" do
      refute Approval.required?(nil)
    end
  end

  describe "window_hours/1" do
    test "uses the meeting type's window when it stores one" do
      assert Approval.window_hours(build(:meeting_type, approval_window_hours: 6)) == 6
    end

    test "falls back to the application default when the meeting type stores none" do
      assert Approval.window_hours(build(:meeting_type, approval_window_hours: nil)) ==
               Constraints.default_approval_window_hours()
    end
  end

  describe "deadline_for/3" do
    test "is the request time plus the window" do
      requested_at = ~U[2026-03-01 09:00:00Z]
      start_time = ~U[2026-03-30 09:00:00Z]

      assert Approval.deadline_for(
               build(:meeting_type, approval_window_hours: 6),
               requested_at,
               start_time
             ) == ~U[2026-03-01 15:00:00Z]
    end

    test "never runs past the meeting's own start time" do
      requested_at = ~U[2026-03-01 09:00:00Z]
      start_time = ~U[2026-03-01 13:00:00Z]

      # A 24-hour window against a meeting four hours away would otherwise
      # promise the host a deadline long after the slot had come and gone.
      assert Approval.deadline_for(
               build(:meeting_type, approval_window_hours: 24),
               requested_at,
               start_time
             ) == start_time
    end
  end

  describe "request_attributes/3" do
    test "stamps the window from the given time" do
      requested_at = ~U[2026-03-01 10:00:17.500000Z]
      start_time = ~U[2026-03-04 10:00:00Z]

      assert %{
               status: :awaiting_approval,
               approval_requested_at: ~U[2026-03-01 10:00:17Z],
               approval_deadline_at: ~U[2026-03-02 10:00:17Z]
             } =
               Approval.request_attributes(
                 build(:meeting_type, requires_approval: true, approval_window_hours: 24),
                 requested_at,
                 start_time
               )
    end

    test "for an ungated type confirms" do
      assert Approval.request_attributes(
               build(:meeting_type, requires_approval: false),
               ~U[2026-03-01 10:00:00Z],
               ~U[2026-03-04 10:00:00Z]
             ) == %{status: :confirmed, approval_requested_at: nil, approval_deadline_at: nil}
    end
  end

  describe "restart_deadline/2" do
    test "replays the window the row was stamped with, from the new start point" do
      # The paid path restarts the host's clock when the money clears. The
      # window's length has to survive that: a 72-hour window must not collapse
      # to the 24-hour default.
      requested_at = DateTime.add(DateTime.utc_now(:second), -2, :hour)

      meeting = %{
        approval_requested_at: requested_at,
        approval_deadline_at: DateTime.add(requested_at, 72, :hour),
        start_time: DateTime.add(DateTime.utc_now(:second), 30, :day)
      }

      restarted_at = DateTime.utc_now(:second)
      deadline = Approval.restart_deadline(meeting, restarted_at)

      assert DateTime.diff(deadline, restarted_at, :hour) == 72
    end

    test "never runs past the meeting's own start time" do
      requested_at = DateTime.add(DateTime.utc_now(:second), -2, :hour)
      start_time = DateTime.add(DateTime.utc_now(:second), 3, :hour)

      meeting = %{
        approval_requested_at: requested_at,
        approval_deadline_at: DateTime.add(requested_at, 72, :hour),
        start_time: start_time
      }

      assert Approval.restart_deadline(meeting, DateTime.utc_now(:second)) == start_time
    end

    test "falls back to the default window when the row carries no stamped span" do
      restarted_at = DateTime.utc_now(:second)

      meeting = %{
        approval_requested_at: nil,
        approval_deadline_at: nil,
        start_time: DateTime.add(restarted_at, 30, :day)
      }

      deadline = Approval.restart_deadline(meeting, restarted_at)

      assert DateTime.diff(deadline, restarted_at, :hour) ==
               Constraints.default_approval_window_hours()
    end
  end

  describe "approve/1" do
    test "confirms the booking and records when it was answered" do
      meeting = held_meeting()

      assert {:ok, confirmed} = Approval.approve(meeting)
      assert confirmed.status == :confirmed

      stored = reload(meeting)
      assert stored.status == :confirmed
      assert %DateTime{} = stored.approval_resolved_at
    end

    test "hands the confirmed booking to the ordinary notification pipeline" do
      meeting = held_meeting()

      assert {:ok, confirmed} = Approval.approve(meeting)

      assert_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_confirmation_emails", "meeting_id" => confirmed.id}
      )
    end

    test "a held request with a video integration hands off to the video-room worker" do
      user = insert(:user)
      video_integration = insert(:video_integration, user: user, provider: "mirotalk")

      meeting =
        held_meeting(%{
          organizer_user: user,
          organizer_user_id: user.id,
          video_integration_id: video_integration.id
        })

      assert {:ok, confirmed} = Approval.approve(meeting)

      assert_enqueued(
        worker: Tymeslot.Workers.VideoRoomWorker,
        args: %{"meeting_id" => confirmed.id, "announce" => true}
      )
    end

    test "schedules the reminder email for the newly confirmed meeting" do
      meeting = held_meeting()

      assert {:ok, confirmed} = Approval.approve(meeting)

      assert_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_reminder_emails", "meeting_id" => confirmed.id}
      )
    end

    test "a second approval loses to the first rather than re-confirming" do
      meeting = held_meeting()

      assert {:ok, confirmed} = Approval.approve(meeting)
      # The caller still holds the stale struct, exactly as a double-clicked
      # button or a second browser tab would.
      assert {:error, :not_awaiting_approval} = Approval.approve(meeting)

      # The loser must not have fanned out a second confirmation email: only
      # the winning call's job is on the queue.
      assert [_job] =
               all_enqueued(
                 worker: Tymeslot.Workers.EmailWorker,
                 args: %{"action" => "send_confirmation_emails", "meeting_id" => confirmed.id}
               )
    end

    test "loses to an expiry that already released the slot" do
      meeting = held_meeting()

      assert {:ok, _expired} = Approval.expire(meeting)
      assert {:error, :not_awaiting_approval} = Approval.approve(meeting)

      assert reload(meeting).status == :expired

      # The losing approval must not have sent a confirmation email for a
      # request that already lapsed.
      refute_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_confirmation_emails", "meeting_id" => meeting.id}
      )
    end

    test "loses to a decline that already released the slot" do
      meeting = held_meeting()

      assert {:ok, _declined} = Approval.decline(meeting, "Double-booked")
      assert {:error, :not_awaiting_approval} = Approval.approve(meeting)

      assert reload(meeting).status == :cancelled

      refute_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_confirmation_emails", "meeting_id" => meeting.id}
      )
    end

    test "loses to the invitee withdrawing the request first" do
      meeting = held_meeting()

      assert {:ok, withdrawn} = Cancel.execute(meeting)
      assert withdrawn.status == :cancelled

      # The caller still holds the pre-withdrawal struct — the host approving
      # a request the invitee already pulled must not resurrect it.
      assert {:error, :not_awaiting_approval} = Approval.approve(meeting)
      assert reload(meeting).status == :cancelled

      refute_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_confirmation_emails", "meeting_id" => meeting.id}
      )
    end

    test "refuses a request whose meeting has already started" do
      meeting =
        held_meeting(%{
          start_time: DateTime.add(DateTime.utc_now(:second), -1, :hour),
          end_time: DateTime.utc_now(:second)
        })

      assert {:error, :meeting_started} = Approval.approve(meeting)
      assert reload(meeting).status == :awaiting_approval
    end
  end

  describe "approve/1 — flipping the tentative calendar hold" do
    test "a CalDAV meeting, addressable only by uid, still schedules the confirm" do
      meeting = held_meeting(%{provider_event_id: nil, uid: "caldav-event-42@example.com"})

      assert {:ok, confirmed} = Approval.approve(meeting)

      assert_enqueued(
        worker: Tymeslot.Workers.CalendarEventWorker,
        args: %{"action" => "update", "meeting_id" => confirmed.id}
      )
    end

    # A CalDAV booking has no `provider_event_id` and its `uid` is still the
    # meeting's own UUID until the create job overwrites it. The flip must be
    # scheduled anyway: `CalendarEventSync` addresses the event by uid when
    # there is no provider id, so refusing to schedule here was what left
    # every CalDAV host's calendar showing TENTATIVE for an approved booking.
    test "a meeting with no provider event id and no external uid still schedules the flip" do
      meeting = held_meeting(%{provider_event_id: nil, uid: UUID.generate()})

      assert {:ok, confirmed} = Approval.approve(meeting)

      assert_enqueued(
        worker: Tymeslot.Workers.CalendarEventWorker,
        args: %{"action" => "update", "meeting_id" => confirmed.id}
      )
    end
  end

  describe "decline/2" do
    test "releases the slot and keeps the host's reason" do
      meeting = held_meeting()

      assert {:ok, declined} = Approval.decline(meeting, "  Double-booked that morning  ")
      assert declined.status == :cancelled

      stored = reload(meeting)
      assert stored.decline_reason == "Double-booked that morning"
      assert %DateTime{} = stored.cancelled_at
      assert %DateTime{} = stored.approval_resolved_at
    end

    test "a blank reason is stored as no reason at all" do
      meeting = held_meeting()

      assert {:ok, _declined} = Approval.decline(meeting, "   ")
      assert reload(meeting).decline_reason == nil
    end

    test "a reason near the documented cap is stored, not raised" do
      meeting = held_meeting()
      # Longer than the varchar(255) the column shipped with, so this proves
      # the column was actually widened to hold what
      # `Constraints.decline_reason_max_length/0` promises rather than just
      # that the changeset accepts it — `transition_from_awaiting_approval/2`
      # writes via `Repo.update_all`, which never runs the changeset.
      reason = String.duplicate("a", Constraints.decline_reason_max_length())

      assert {:ok, declined} = Approval.decline(meeting, reason)
      assert reload(meeting).decline_reason == reason
      assert String.length(declined.decline_reason) == Constraints.decline_reason_max_length()
    end

    test "declines with an emoji-heavy reason over the limit, kept to whole emoji" do
      meeting = held_meeting()

      assert {:ok, _declined} =
               Approval.decline(meeting, String.duplicate("👨‍👩‍👧‍👦", 100))

      assert reload(meeting).decline_reason == String.duplicate("👨‍👩‍👧‍👦", 71)
    end

    test "cannot decline a booking that was already approved" do
      meeting = held_meeting()

      assert {:ok, _confirmed} = Approval.approve(meeting)
      assert {:error, :not_awaiting_approval} = Approval.decline(meeting, "changed my mind")

      assert reload(meeting).status == :confirmed
    end
  end

  describe "declined?/1" do
    test "a declined request is the only cancelled meeting that answers true" do
      meeting = held_meeting()

      assert {:ok, declined} = Approval.decline(meeting, "Away that week")
      assert Approval.declined?(declined)
      assert %DateTime{} = reload(meeting).approval_declined_at
    end

    test "a meeting the host approved and then cancelled is not a decline" do
      # The regression this guards: `approve/1` stamps `approval_resolved_at`
      # too, so a field that means "the host answered" cannot mean "the host
      # refused". Reading it that way reported an ordinary cancellation as a
      # decline on the `meeting.cancelled` webhook and on both invitee-facing
      # pages.
      meeting = held_meeting()
      assert {:ok, approved} = Approval.approve(meeting)
      assert %DateTime{} = reload(meeting).approval_resolved_at

      cancelled =
        approved
        |> Changeset.change(status: :cancelled, cancelled_at: DateTime.utc_now(:second))
        |> Repo.update!()

      refute Approval.declined?(cancelled)
      assert is_nil(cancelled.approval_declined_at)
    end

    test "an expired request is not a decline: nobody refused it" do
      meeting = held_meeting()

      assert {:ok, expired} = Approval.expire(meeting)
      refute Approval.declined?(expired)
    end

    test "a withdrawn request is not a decline" do
      meeting = held_meeting()

      assert {:ok, withdrawn} = Approval.withdraw(meeting)
      refute Approval.declined?(withdrawn)
    end
  end

  describe "refunds_on_release?/1" do
    test "a request that never became a meeting is refunded when released" do
      assert Approval.refunds_on_release?(held_meeting())
    end

    test "a confirmed meeting re-requested by a reschedule is not refunded automatically" do
      refute Approval.refunds_on_release?(
               held_meeting(%{first_announced_at: DateTime.utc_now(:second)})
             )
    end
  end

  describe "expire/1" do
    test "releases the slot without recording a decline reason" do
      meeting = held_meeting()

      assert {:ok, expired} = Approval.expire(meeting)
      assert expired.status == :expired

      stored = reload(meeting)
      assert stored.decline_reason == nil
      assert %DateTime{} = stored.approval_resolved_at
    end
  end

  describe "release/3 — refunding a paid request" do
    # Whatever ran the release (a LiveView task, a job that is not
    # retried), the refund is made, retried and reported by its own job.
    test "an approval release records a refund and its job" do
      meeting = paid_held_meeting()
      payment = BookingPaymentQueries.by_meeting_id(meeting.id)

      assert {:ok, _declined} = Approval.decline(meeting, "Double-booked")

      assert StripeStub.requests() == []
      assert [refund] = RefundQueries.list_for_payment(payment.id)
      assert %{source: :approval_release, amount_cents: 5000, status: :pending} = refund
      assert_enqueued(worker: ExecuteRefund, args: %{refund_id: refund.id})

      StripeStub.expect(:create_refund, StripeStubResponses.refund("re_released"))
      assert %{success: 1} = drain_refunds()
      assert BookingPaymentQueries.by_meeting_id(meeting.id).status == :refunded
    end

    # The refund is recorded with the release, so a release that stands
    # always has one, whatever stops the server after it.
    for {exit, status} <- [decline: :cancelled, expire: :expired, withdraw: :cancelled] do
      test "#{exit} releases a paid request with one refund and one job" do
        meeting = paid_held_meeting()
        payment = BookingPaymentQueries.by_meeting_id(meeting.id)

        assert {:ok, %{status: unquote(status)}} = apply(Approval, unquote(exit), [meeting])

        assert [%{status: :pending, amount_cents: 5000} = refund] =
                 RefundQueries.list_for_payment(payment.id)

        assert [%{args: %{"refund_id" => refund_id}}] = all_enqueued(worker: ExecuteRefund)
        assert refund_id == refund.id
      end

      test "#{exit} keeps the request held when its refund cannot be recorded" do
        meeting = paid_held_meeting()
        payment = BookingPaymentQueries.by_meeting_id(meeting.id)
        JobRefusal.refuse_inserts(JobRefusal.worker(ExecuteRefund))

        assert catch_error(apply(Approval, unquote(exit), [meeting]))

        assert reload(meeting).status == :awaiting_approval
        assert RefundQueries.list_for_payment(payment.id) == []
      end
    end

    test "declining a paid request refunds the full remaining balance" do
      meeting = paid_held_meeting()
      payment = BookingPaymentQueries.by_meeting_id(meeting.id)

      StripeStub.expect(:create_refund, 1, fn request ->
        assert request.form["charge"] == payment.provider_charge_id
        assert request.form["amount"] == "5000"
        StripeStubResponses.refund(request, "re_declined")
      end)

      assert {:ok, _declined} = Approval.decline(meeting, "Double-booked")
      assert %{success: 1} = drain_refunds()

      reloaded = BookingPaymentQueries.by_meeting_id(meeting.id)
      assert reloaded.status == :refunded
      assert reloaded.refunded_amount_cents == 5000

      assert_enqueued(
        worker: SendBookingPaymentRefunded,
        args: %{booking_payment_id: payment.id}
      )
    end

    test "a second decline on a paid request loses without refunding twice" do
      meeting = paid_held_meeting()
      payment = BookingPaymentQueries.by_meeting_id(meeting.id)

      # Exactly one call expected: if the guard let a second decline reach
      # `release/3`, this would fail on a second Stripe request instead of
      # quietly double-refunding the invitee.
      StripeStub.expect(:create_refund, 1, fn request ->
        assert request.form["charge"] == payment.provider_charge_id
        StripeStubResponses.refund(request, "re_declined_once")
      end)

      assert {:ok, _declined} = Approval.decline(meeting, "Double-booked")
      assert {:error, :not_awaiting_approval} = Approval.decline(meeting, "changed my mind too")
      assert %{success: 1} = drain_refunds()

      assert [_job] =
               all_enqueued(
                 worker: SendBookingPaymentRefunded,
                 args: %{booking_payment_id: payment.id}
               )
    end

    test "an expiry refunds the full remaining balance too" do
      meeting = paid_held_meeting()

      StripeStub.expect(:create_refund, 1, fn request ->
        assert request.form["amount"] == "5000"
        StripeStubResponses.refund(request, "re_expired")
      end)

      assert {:ok, _expired} = Approval.expire(meeting)
      assert %{success: 1} = drain_refunds()

      reloaded = BookingPaymentQueries.by_meeting_id(meeting.id)
      assert reloaded.status == :refunded
      assert reloaded.refunded_amount_cents == 5000
    end

    test "a request with no payment releases the slot without touching Stripe" do
      meeting = held_meeting()
      test_pid = self()

      StripeStub.stub(:create_refund, fn request ->
        send(test_pid, :refund_attempted)
        StripeStubResponses.refund(request, "re_unexpected")
      end)

      assert {:ok, _declined} = Approval.decline(meeting, "No payment on this one")

      refute_received :refund_attempted
      refute_enqueued(worker: SendBookingPaymentRefunded)
    end

    test "a payment that was never actually paid is left alone" do
      meeting = held_meeting()

      insert(:booking_payment, %{
        meeting_id: meeting.id,
        provider_charge_id: nil,
        amount_cents: 5000,
        refunded_amount_cents: 0,
        status: :pending,
        paid_at: nil
      })

      assert {:ok, _declined} = Approval.decline(meeting, "No charge went through")

      refute_enqueued(worker: SendBookingPaymentRefunded)
    end

    test "an already fully refunded payment is left alone" do
      meeting = held_meeting()

      insert(:booking_payment, %{
        meeting_id: meeting.id,
        provider_charge_id: "ch_TEST_already_refunded",
        amount_cents: 5000,
        refunded_amount_cents: 5000,
        status: :refunded,
        paid_at: DateTime.utc_now(:second)
      })

      assert {:ok, _declined} = Approval.decline(meeting, nil)

      refute_enqueued(worker: SendBookingPaymentRefunded)
    end

    test "a refund failure leaves the meeting released rather than raising" do
      meeting = paid_held_meeting()

      StripeStub.expect(:create_refund, 1, {:error_fixture, "invalid_request_error"})

      assert {:ok, expired} = Approval.expire(meeting)
      assert %{cancelled: 1} = drain_refunds()
      assert expired.status == :expired
      assert reload(meeting).status == :expired

      reloaded_payment = BookingPaymentQueries.by_meeting_id(meeting.id)
      assert reloaded_payment.status == :paid
      assert reloaded_payment.refunded_amount_cents == 0
    end
  end

  describe "releasing a request when a job it owes cannot be queued" do
    for {job, kind} <- @release_jobs,
        {exit, status, variant} <- [
          {:decline, :cancelled, "declined"},
          {:expire, :expired, "expired"}
        ] do
      test "#{exit} keeps the request held when its #{job} cannot be queued" do
        meeting = paid_held_meeting(%{video_room_id: "room-1"})
        payment = BookingPaymentQueries.by_meeting_id(meeting.id)
        :ok = ApprovalJobs.schedule_expiry(meeting)
        {:ok, _scheduled} = Orchestrator.schedule_request_notifications(meeting)

        assert_enqueued(worker: ApprovalExpiryWorker)
        assert_enqueued(worker: EmailWorker, args: %{"action" => "send_booking_approval_nudge"})
        queued = queued_job_ids()

        JobRefusal.with_refused_inserts(refusal(unquote(kind)), :queue_not_available, fn ->
          assert {:error, :not_scheduled} = apply(Approval, unquote(exit), [meeting])
        end)

        assert %{status: :awaiting_approval, approval_resolved_at: nil, cancelled_at: nil} =
                 reload(meeting)

        assert RefundQueries.list_for_payment(payment.id) == []
        assert queued_job_ids() == queued

        assert {:ok, %{status: unquote(status)}} = apply(Approval, unquote(exit), [meeting])

        assert [_email] =
                 all_enqueued(worker: EmailWorker, args: %{"variant" => unquote(variant)})

        assert [_delete] =
                 all_enqueued(worker: CalendarEventWorker, args: %{"action" => "delete"})

        assert [_room] = all_enqueued(worker: VideoSyncWorker, args: %{"action" => "delete"})
        assert [_announcement] = all_enqueued(worker: ChannelFanoutWorker)
        assert [_refund] = all_enqueued(worker: ExecuteRefund)
        refute_enqueued(worker: ApprovalExpiryWorker)
      end
    end
  end

  defp refusal(:outcome_email), do: JobRefusal.action("send_booking_request_outcome")
  defp refusal(:calendar), do: JobRefusal.worker(CalendarEventWorker)
  defp refusal(:video_sync), do: JobRefusal.worker(VideoSyncWorker)
  defp refusal(:fanout), do: JobRefusal.worker(ChannelFanoutWorker)

  defp queued_job_ids, do: all_enqueued() |> Enum.map(& &1.id) |> Enum.sort()

  describe "MeetingQueries.list_expired_approval_requests/2" do
    test "selects held requests past their deadline, oldest first" do
      now = DateTime.utc_now(:second)

      long_overdue = held_meeting(%{approval_deadline_at: DateTime.add(now, -3, :hour)})
      just_overdue = held_meeting(%{approval_deadline_at: DateTime.add(now, -1, :hour)})
      still_running = held_meeting(%{approval_deadline_at: DateTime.add(now, 1, :hour)})
      # Answered by declining rather than approving: `approve/1` now refuses a
      # request whose own deadline has passed, and this one is deliberately
      # five hours overdue. Either answer takes it out of "awaiting_approval",
      # which is what this query filters on.
      already_answered = held_meeting(%{approval_deadline_at: DateTime.add(now, -5, :hour)})
      {:ok, _declined} = Approval.decline(already_answered)

      ids = now |> MeetingQueries.list_expired_approval_requests(10) |> Enum.map(& &1.id)

      assert ids == [long_overdue.id, just_overdue.id]
      refute still_running.id in ids
      refute already_answered.id in ids
    end
  end

  # A released request's refund job is due at once.
  defp drain_refunds, do: Oban.drain_queue(queue: :payments, with_scheduled: true)
end
