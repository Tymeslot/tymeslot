defmodule Tymeslot.Bookings.CancelRefusedJobTest do
  @moduledoc """
  A cancellation and every job it owes (the calendar event's deletion, the
  video room's, the emails, the host's channels) commit together: one that
  cannot be queued leaves the meeting booked and its payment alone, and
  cancelling again does it all once.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :payments
  @moduletag :integration

  import Mox
  import Tymeslot.Factory
  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.MeetingPayments.RefundQueries
  alias Tymeslot.Meetings
  alias Tymeslot.Repo
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeStubResponses
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.ChannelFanoutWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoSyncWorker

  @jobs [
    {"calendar event's deletion", CalendarEventWorker},
    {"video room's deletion", VideoSyncWorker},
    {"emails", EmailWorker},
    {"channel announcement", ChannelFanoutWorker}
  ]

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    %{user: host} = create_user_with_profile()

    meeting =
      insert(:meeting,
        organizer_user_id: host.id,
        organizer_email: host.email,
        video_room_id: "room-1",
        video_provider: "mirotalk"
      )

    %{host: host, meeting: meeting}
  end

  for {job, worker} <- @jobs do
    test "a cancellation whose #{job} cannot be queued cancels nothing", %{meeting: meeting} do
      refusing(unquote(worker), fn ->
        assert {:error, :unavailable} = Cancel.execute(meeting)
      end)

      assert_still_booked(meeting)

      assert {:ok, %{status: :cancelled}} = Cancel.execute(meeting)
      assert_everything_owed_once()
    end

    test "a host's cancellation whose #{job} cannot be queued refunds nothing", ctx do
      payment =
        insert(:paid_booking_payment,
          meeting_id: ctx.meeting.id,
          host_user_id: ctx.host.id,
          host_email: ctx.host.email,
          provider_account_id: "acct_REFUSED_JOB"
        )

      # Stripe is not stubbed yet, so asking it for the refund would fail here.
      refusing(unquote(worker), fn ->
        assert {:error, :unavailable} =
                 Meetings.cancel_meeting_with_refund(ctx.meeting, ctx.host.id, {:refund, 2000})
      end)

      assert_still_booked(ctx.meeting)
      assert RefundQueries.list_for_payment(payment.id) == []

      StripeStub.expect(:create_refund, 1, &StripeStubResponses.refund(&1, "re_refused_job"))

      assert {:ok, %{status: :cancelled}} =
               Meetings.cancel_meeting_with_refund(ctx.meeting, ctx.host.id, {:refund, 2000})

      assert BookingPaymentQueries.get(payment.id).refunded_amount_cents == 2000
      assert_everything_owed_once()
    end
  end

  # Its calendar event is gone already, so no deletion of it is owed.
  for {job, worker} <- @jobs, worker != CalendarEventWorker do
    test "a meeting deleted from the host's calendar stays booked when its #{job} cannot be queued",
         %{meeting: meeting} do
      refusing(unquote(worker), fn ->
        assert {:error, :unavailable} = Cancel.execute_external(meeting)
      end)

      assert_still_booked(meeting)

      assert {:ok, %{status: :cancelled}} = Cancel.execute_external(meeting)
      assert all_enqueued(worker: CalendarEventWorker) == []
      assert_told_once()
    end

    test "a request withdrawn by its booker stays held when its #{job} cannot be queued",
         %{meeting: meeting} do
      request =
        meeting
        |> Changeset.change(
          status: :awaiting_approval,
          approval_requested_at: DateTime.utc_now(:second),
          approval_deadline_at: DateTime.add(DateTime.utc_now(:second), 1, :day)
        )
        |> Repo.update!()

      refusing(unquote(worker), fn ->
        assert {:error, :unavailable} = Cancel.execute(request)
      end)

      assert Repo.reload!(request).status == :awaiting_approval
      assert all_enqueued() == []

      assert {:ok, %{status: :cancelled}} = Cancel.execute(request)
      assert_told_once()
    end
  end

  defp refusing(worker, fun),
    do: JobRefusal.with_refused_inserts(JobRefusal.worker(worker), :unavailable, fun)

  defp assert_still_booked(meeting) do
    assert %{status: :confirmed, cancelled_at: nil} = Repo.reload!(meeting)
    assert all_enqueued() == []
  end

  defp assert_everything_owed_once do
    assert [%{args: %{"action" => "delete"}}] = all_enqueued(worker: CalendarEventWorker)
    assert_told_once()
  end

  defp assert_told_once do
    assert [%{args: %{"action" => "delete"}}] = all_enqueued(worker: VideoSyncWorker)

    assert [_emails] =
             all_enqueued(worker: EmailWorker, args: %{"action" => "send_cancellation_emails"})

    assert [_announcement] = all_enqueued(worker: ChannelFanoutWorker)
  end
end
