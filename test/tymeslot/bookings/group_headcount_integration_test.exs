defmodule Tymeslot.Bookings.GroupHeadcountIntegrationTest do
  @moduledoc """
  A group type whose bookers say how many people are coming: one booking takes
  that many of the slot's seats, and every seat follows it when it moves or is
  cancelled.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.SeatMoveTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Bookings.CancelSeat
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.Seats
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Repo
  alias Tymeslot.Workers.EmailWorker

  setup :seat_move_context

  setup ctx do
    {:ok, meeting_type} =
      MeetingTypes.update_meeting_type(ctx.meeting_type, %{
        max_participants: 10,
        allow_guests: true,
        guest_mode: :number
      })

    params = Map.merge(ctx.base_params, %{date: Date.add(Date.utc_today(), 5), time: "11:00"})
    %{meeting_type: meeting_type, params: params}
  end

  defp book(ctx, email, guests, extra \\ %{}) do
    ctx.params
    |> Map.merge(%{guest_count: guests})
    |> Map.merge(extra)
    |> Create.execute(%{"name" => "Booker", "email" => email})
  end

  defp participant(meeting, email) do
    meeting.id
    |> ParticipantQueries.list_live_for_meeting()
    |> Enum.find(&(&1.email == email))
  end

  test "bookings of four and six fill a slot of ten, and a third is refused", ctx do
    assert {:ok, meeting} = book(ctx, "four@example.com", 3)
    assert Seats.seats_taken(meeting.id) == 4

    assert {:ok, %{id: meeting_id}} = book(ctx, "six@example.com", 5)
    assert meeting_id == meeting.id
    assert Seats.seats_taken(meeting.id) == 10

    assert {:error, :slot_taken} = book(ctx, "third@example.com", 0)

    assert participant(meeting, "four@example.com").unnamed_guests == 3
    assert participant(meeting, "six@example.com").unnamed_guests == 5
  end

  test "a booking for more people than there are seats left takes none", ctx do
    assert {:ok, meeting} = book(ctx, "six@example.com", 5)

    assert {:error, _refused} = book(ctx, "five@example.com", 4)
    assert Seats.seats_taken(meeting.id) == 6

    assert {:ok, _meeting} = book(ctx, "four@example.com", 3)
    assert Seats.seats_taken(meeting.id) == 10
  end

  test "invites nobody: addresses sent along are ignored", ctx do
    assert {:ok, meeting} =
             book(ctx, "two@example.com", 1, %{guest_emails: ["guest@example.com"]})

    assert Guests.list_for_meeting(meeting.id) == []
    assert Seats.seats_taken(meeting.id) == 2
  end

  test "cancelling the booking gives back every seat", ctx do
    {:ok, meeting} = book(ctx, "four@example.com", 3)
    {:ok, _meeting} = book(ctx, "two@example.com", 1)

    seat = participant(meeting, "four@example.com")
    assert {:ok, :seat_cancelled} = CancelSeat.execute(seat.management_token)

    assert Seats.seats_taken(meeting.id) == 2
    assert {:ok, _meeting} = book(ctx, "eight@example.com", 7)
    assert Seats.seats_taken(meeting.id) == 10
  end

  test "moving the booking takes every seat along", ctx do
    {:ok, meeting} = book(ctx, "four@example.com", 3)
    {:ok, _meeting} = book(ctx, "two@example.com", 1)

    assert {:ok, %{meeting: new_meeting}} =
             meeting |> participant("four@example.com") |> move(new_slot_params())

    assert participant(new_meeting, "four@example.com").unnamed_guests == 3
    assert Seats.seats_taken(new_meeting.id) == 4
    assert Seats.seats_taken(meeting.id) == 2
  end

  test "a move to a slot without room for all of them changes nothing", ctx do
    new_slot = new_slot_params()
    {:ok, meeting} = book(ctx, "four@example.com", 3)

    {:ok, crowded} =
      book(ctx, "seven@example.com", 6, %{
        date: Date.from_iso8601!(new_slot.date),
        time: new_slot.time
      })

    assert {:error, _refused} =
             meeting |> participant("four@example.com") |> move(new_slot)

    assert Seats.seats_taken(meeting.id) == 4
    assert Seats.seats_taken(crowded.id) == 7
  end

  test "guests by email and by number count together after the type is switched", ctx do
    {:ok, by_email} = MeetingTypes.update_meeting_type(ctx.meeting_type, %{guest_mode: :email})

    assert {:ok, meeting} =
             book(ctx, "two@example.com", 5, %{guest_emails: ["guest@example.com"]})

    assert Seats.seats_taken(meeting.id) == 2

    {:ok, _by_number} = MeetingTypes.update_meeting_type(by_email, %{guest_mode: :number})
    assert {:ok, _meeting} = book(ctx, "four@example.com", 3)

    assert Seats.seats_taken(meeting.id) == 6

    from = DateTime.add(meeting.start_time, -1, :hour)
    to = DateTime.add(meeting.start_time, 1, :hour)
    counts = Seats.seat_counts_for_range(ctx.meeting_type.id, from, to)
    assert Map.get(counts, meeting.start_time) == 6
  end

  describe "the emails" do
    setup do
      with_scoped_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)
      :ok
    end

    test "repeat the number to the booker and to the organiser", ctx do
      {:ok, meeting} = book(ctx, "four@example.com", 3)
      seat = participant(meeting, "four@example.com")

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_seat_confirmation_emails",
                 "meeting_id" => meeting.id,
                 "participant_id" => seat.id
               })

      emails = received_emails()
      booker = Enum.find(emails, &match?(%{to: [{_name, "four@example.com"}]}, &1))
      organiser = Enum.find(emails, &(&1 != booker))

      for body <- [booker.text_body, booker.html_body] do
        assert body =~ "4 people, including you"
        assert body =~ "Group session: you have 4 of 10 spots."
      end

      assert organiser.text_body =~ "Booked for: 4 people\n"
      assert organiser.text_body =~ "4 of 10 spots taken"
      assert organiser.html_body =~ "4 people"
    end

    test "say nothing of it for a booker who comes alone", ctx do
      {:ok, meeting} = book(ctx, "one@example.com", 0)
      seat = participant(meeting, "one@example.com")

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_seat_confirmation_emails",
                 "meeting_id" => meeting.id,
                 "participant_id" => seat.id
               })

      assert [_booker, _organiser] = emails = received_emails()
      assert Enum.filter(emails, &(&1.text_body =~ "Booked for:")) == []
    end

    test "remind the organiser of everyone coming, not of the bookings", ctx do
      {:ok, meeting} = book(ctx, "four@example.com", 3)
      {:ok, _meeting} = book(ctx, "two@example.com", 1)

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_reminder_emails",
                 "relevant_until" => nil,
                 "meeting_id" => meeting.id,
                 "reminder_value" => 30,
                 "reminder_unit" => "minutes"
               })

      assert [organiser] = received_emails()
      assert organiser.text_body =~ "6 participants"
    end

    test "tell the organiser how many people a cancelled session had", ctx do
      {:ok, meeting} = book(ctx, "four@example.com", 3)

      MeetingSchema
      |> Repo.get!(meeting.id)
      |> Changeset.change(status: :cancelled, cancelled_at: DateTime.utc_now(:second))
      |> Repo.update!()

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_cancellation_emails",
                 "meeting_id" => meeting.id
               })

      assert [organiser] = received_emails()
      assert organiser.text_body =~ "4 participants"
    end
  end

  defp received_emails(emails \\ []) do
    receive do
      {:email, email} -> received_emails([email | emails])
    after
      0 -> emails
    end
  end

  test "a one-to-one booking keeps the number too", ctx do
    solo =
      insert(:meeting_type,
        user: ctx.user,
        duration_minutes: 30,
        allow_guests: true,
        guest_mode: :number,
        max_guests_per_booking: 2
      )

    assert {:ok, %MeetingSchema{unnamed_guests: 2, attendee_email: "solo@example.com"}} =
             book(ctx, "solo@example.com", 9, %{meeting_type_id: solo.id})
  end
end
