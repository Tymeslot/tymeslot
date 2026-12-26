defmodule Tymeslot.Bookings.SeatReleaseTest do
  @moduledoc """
  What becomes of a group meeting whose seat was given up
  (`SeatRelease.cancel_if_emptied/2`): cancelled once nobody is left on it,
  kept while a participant or a booker mid-checkout holds a seat.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings

  import Mox
  import Tymeslot.AvailabilityTestHelpers, only: [open_schedule_for: 1]
  import Tymeslot.Factory

  alias Tymeslot.Bookings.CancelSeat
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Bookings.SeatRelease
  alias Tymeslot.MeetingPayments.RefundQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  setup do
    TestMocks.setup_calendar_mocks()

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      {:ok, []}
    end)

    user = insert(:user, email: "organizer@example.com", name: "Test Organizer")
    profile = insert(:profile, user: user, timezone: "Etc/UTC")
    open_schedule_for(profile)

    meeting_type =
      insert(:meeting_type,
        user: user,
        duration_minutes: 30,
        is_active: true,
        max_participants: 2
      )

    meeting_params = %{
      date: Date.add(Date.utc_today(), 2),
      time: "14:00",
      duration: "30min",
      user_timezone: "Etc/UTC",
      organizer_user_id: user.id,
      meeting_type_id: meeting_type.id
    }

    {:ok, meeting} =
      Create.execute(meeting_params, %{"name" => "Solo", "email" => "solo@example.com"})

    # Empty the meeting directly (rather than through `CancelSeat`) so
    # `cancel_if_emptied/2` is exercised in isolation from its callers.
    [participant] = ParticipantQueries.list_live_for_meeting(meeting.id)
    {:ok, _cancelled} = ParticipantQueries.cancel(participant)

    %{meeting: meeting, meeting_type: meeting_type, user: user}
  end

  test "cancels an emptied meeting", %{meeting: meeting} do
    assert {:ok, {:cancelled, %{status: :cancelled}}} = SeatRelease.cancel_if_emptied(meeting)
    assert Repo.get!(MeetingSchema, meeting.id).status == :cancelled
  end

  test "reports seats remaining without touching the meeting", %{meeting: meeting} do
    other = insert(:participant, meeting: meeting, cancelled_at: nil)

    assert {:ok, :seats_remain} = SeatRelease.cancel_if_emptied(meeting)
    assert Repo.get!(MeetingSchema, meeting.id).status == :confirmed
    assert ParticipantQueries.count_live_for_meeting(meeting.id) == 1
    assert other.cancelled_at == nil
  end

  # A booker mid-checkout holds a seat on the meeting: it stays for them.
  test "keeps a meeting a booker still holds a seat on", %{meeting: meeting} do
    insert(:seat_hold, meeting: meeting, email: "payer@example.com")

    assert {:ok, :seats_remain} = SeatRelease.cancel_if_emptied(meeting)
    assert Repo.get!(MeetingSchema, meeting.id).status == :confirmed
  end

  test "cancels it once the hold is no longer held", %{meeting: meeting} do
    insert(:seat_hold,
      meeting: meeting,
      email: "payer@example.com",
      status: :released,
      released_reason: :expired
    )

    assert {:ok, {:cancelled, %{status: :cancelled}}} = SeatRelease.cancel_if_emptied(meeting)
    assert Repo.get!(MeetingSchema, meeting.id).status == :cancelled
  end

  test "the participant's own cancellation refunds nothing", ctx do
    params = %{
      date: Date.add(Date.utc_today(), 3),
      time: "14:00",
      duration: "30min",
      user_timezone: "Etc/UTC",
      organizer_user_id: ctx.user.id,
      meeting_type_id: ctx.meeting_type.id
    }

    {:ok, meeting} = Create.execute(params, %{"name" => "Payer", "email" => "payer@example.com"})
    {:ok, _joined} = Create.execute(params, %{"name" => "Stayer", "email" => "stay@example.com"})

    payer =
      meeting.id
      |> ParticipantQueries.list_live_for_meeting()
      |> Enum.find(&(&1.email == "payer@example.com"))

    payment =
      insert(:paid_booking_payment,
        meeting_id: meeting.id,
        participant_id: payer.id,
        seat_payment: true,
        amount_cents: 2000,
        host_user_id: ctx.user.id
      )

    # No Stripe call is expected: none is stubbed.
    assert {:ok, _result} = CancelSeat.execute(payer.management_token)

    unchanged = Repo.reload!(payment)
    assert unchanged.status == :paid
    assert unchanged.refunded_amount_cents == 0
    assert unchanged.participant_id == payer.id
    assert RefundQueries.list_for_payment(payment.id) == []
  end
end
