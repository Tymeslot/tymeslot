defmodule Tymeslot.Bookings.CancelRefusedJobTest do
  @moduledoc """
  The database refusing a job a cancellation owes once it has committed: the
  meeting cannot be cancelled a second time, so the refund and the emails
  still have to happen.

  Synchronous: the refusal is a trigger (`Tymeslot.Test.JobRefusal`).
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :payments
  @moduletag :integration
  @moduletag sync: :migrations

  import Mox
  import Tymeslot.Factory
  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.MeetingPayments.BookingPaymentQueries
  alias Tymeslot.Meetings
  alias Tymeslot.Repo
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeStubResponses
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoSyncWorker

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

  describe "the video room's deletion refused" do
    setup do
      JobRefusal.refuse_jobs(VideoSyncWorker)
    end

    test "a host's cancellation still refunds and tells everyone", ctx do
      assert_refunded(ctx)
      assert_enqueued(worker: CalendarEventWorker, args: %{action: "delete"})
      assert_told(ctx.meeting)
    end

    test "a meeting deleted from the host's calendar still tells everyone", ctx do
      assert {:ok, %{status: :cancelled}} = Cancel.execute_external(ctx.meeting)
      assert_told(ctx.meeting)
    end

    test "a cancellation committed by its caller still tells everyone", ctx do
      cancelled = ctx.meeting |> Changeset.change(status: :cancelled) |> Repo.update!()

      assert :ok = Cancel.finalise_cancellation(cancelled)
      assert_told(ctx.meeting)
    end
  end

  describe "another job refused" do
    test "the calendar event's deletion: still refunds and tells everyone", ctx do
      JobRefusal.refuse_jobs(CalendarEventWorker)
      assert_refunded(ctx)
      assert_told(ctx.meeting)
    end

    test "the emails: still refunds and clears the calendar and the room", ctx do
      JobRefusal.refuse_jobs(EmailWorker)
      assert_refunded(ctx)
      assert_enqueued(worker: CalendarEventWorker, args: %{action: "delete"})
      assert_enqueued(worker: VideoSyncWorker)
    end
  end

  defp assert_refunded(ctx) do
    payment = paid(ctx)
    StripeStub.expect(:create_refund, 1, &StripeStubResponses.refund(&1, "re_refused_job"))

    assert {:ok, %{status: :cancelled}} =
             Meetings.cancel_meeting_with_refund(ctx.meeting, ctx.host.id, {:refund, 2000})

    assert BookingPaymentQueries.get(payment.id).refunded_amount_cents == 2000
  end

  defp paid(%{host: host, meeting: meeting}) do
    insert(:paid_booking_payment,
      meeting_id: meeting.id,
      host_user_id: host.id,
      host_email: host.email,
      provider_account_id: "acct_REFUSED_JOB"
    )
  end

  defp assert_told(meeting) do
    assert_enqueued(
      worker: EmailWorker,
      args: %{action: "send_cancellation_emails", meeting_id: meeting.id}
    )
  end
end
