defmodule Tymeslot.Bookings.CreateGuestsTest do
  @moduledoc """
  Booking creation persists attendee-added guests, gated on the meeting type's
  `allow_guests` flag and re-sanitised server-side.
  """

  use Tymeslot.DataCase, async: false
  @moduletag :bookings
  @moduletag :integration
  @moduletag sync: [:app_env, :migrations]

  import ExUnit.CaptureLog
  import Mox
  import Tymeslot.ConfigTestHelpers

  alias ErrorTracker.Error
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.TestMocks

  # The booking reads the host's calendars before committing; these hosts have
  # nothing in them.
  setup do
    TestMocks.stub_no_calendar_events()
    :ok
  end

  import Tymeslot.AvailabilityTestHelpers

  setup do
    # The booking path asks the calendar module for the meeting type's
    # destination; these tests have no calendar integration, so stub it away.
    stub(Tymeslot.CalendarMock, :get_booking_integration_info, fn _context ->
      {:error, :no_integration}
    end)

    :ok
  end

  defp booking_setup(meeting_type_attrs) do
    # Guests are the subject here, so the host offers every hour of every day
    # and the schedule never refuses the booking.
    %{user: user} = create_always_bookable_profile(timezone: "America/New_York")
    meeting_type = insert(:meeting_type, Keyword.put(meeting_type_attrs, :user, user))

    meeting_params = %{
      date: Date.add(Date.utc_today(), 1),
      time: "14:00",
      duration: "60min",
      user_timezone: "America/New_York",
      organizer_user_id: user.id,
      meeting_type_id: meeting_type.id,
      guest_emails: [
        "  Guest.One@Example.com ",
        "guest.one@example.com",
        "guest2@example.com",
        "attendee@test.com",
        "not-an-email"
      ]
    }

    form_data = %{"name" => "Test Attendee", "email" => "attendee@test.com", "message" => ""}

    %{meeting_params: meeting_params, form_data: form_data}
  end

  defp crowded(meeting_params) do
    emails = for n <- 1..Guests.max_guests(), do: "guest#{n}@example.com"
    %{meeting_params | guest_emails: emails}
  end

  test "persists sanitised guests when the meeting type allows guests" do
    %{meeting_params: meeting_params, form_data: form_data} =
      booking_setup(allow_guests: true)

    assert {:ok, meeting} = Create.execute(meeting_params, form_data)

    emails = meeting.id |> Guests.list_for_meeting() |> Enum.map(& &1.email) |> Enum.sort()

    # de-duplicated + downcased, primary attendee excluded, invalid dropped
    assert emails == ["guest.one@example.com", "guest2@example.com"]
  end

  test "stores guests as pending with an unguessable token" do
    %{meeting_params: meeting_params, form_data: form_data} =
      booking_setup(allow_guests: true)

    {:ok, meeting} = Create.execute(meeting_params, form_data)
    [guest | _rest] = Guests.list_for_meeting(meeting.id)

    assert guest.status == :pending
    assert byte_size(guest.rsvp_token) >= 20
  end

  test "keeps only as many guests as the meeting type lets a booking bring" do
    %{meeting_params: meeting_params, form_data: form_data} =
      booking_setup(allow_guests: true, max_guests_per_booking: 1)

    assert {:ok, meeting} = Create.execute(meeting_params, form_data, skip_calendar_check: true)

    assert [%{email: "guest.one@example.com"}] = Guests.list_for_meeting(meeting.id)
  end

  # The client list is never trusted: a booking from the public page that
  # sends the overall maximum still keeps only the page's default, unless the
  # host raised the limit for the meeting type.
  describe "with more guests than the public page's default" do
    test "keeps the default when the meeting type sets no limit" do
      %{meeting_params: meeting_params, form_data: form_data} =
        booking_setup(allow_guests: true)

      assert {:ok, meeting} =
               Create.execute(crowded(meeting_params), form_data, skip_calendar_check: true)

      assert length(Guests.list_for_meeting(meeting.id)) == Guests.default_booking_limit()
    end

    test "keeps all of them when the meeting type allows the maximum" do
      %{meeting_params: meeting_params, form_data: form_data} =
        booking_setup(allow_guests: true, max_guests_per_booking: Guests.max_guests())

      assert {:ok, meeting} =
               Create.execute(crowded(meeting_params), form_data, skip_calendar_check: true)

      assert length(Guests.list_for_meeting(meeting.id)) == Guests.max_guests()
    end
  end

  test "ignores guests when the meeting type disallows them" do
    %{meeting_params: meeting_params, form_data: form_data} =
      booking_setup(allow_guests: false)

    assert {:ok, meeting} = Create.execute(meeting_params, form_data)
    assert Guests.list_for_meeting(meeting.id) == []
  end

  describe "when the database refuses a sanitised guest" do
    # A guest that passed sanitising can only be refused by the database for
    # a reason nobody planned for; here the trigger stands in for an rsvp
    # token collision. The trigger is created inside the test's sandbox
    # transaction, so it is rolled back with it.
    setup do
      Repo.query!("""
      CREATE FUNCTION refuse_meeting_guest() RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'token collision'
          USING ERRCODE = 'unique_violation', CONSTRAINT = 'meeting_guests_rsvp_token_hash_index';
      END;
      $$ LANGUAGE plpgsql
      """)

      Repo.query!("""
      CREATE TRIGGER refuse_meeting_guest BEFORE INSERT ON meeting_guests
      FOR EACH ROW EXECUTE FUNCTION refuse_meeting_guest()
      """)

      with_config(:error_tracker, enabled: true)
      :ok
    end

    test "fails the booking and records the failure with the host and meeting type" do
      %{meeting_params: meeting_params, form_data: form_data} =
        booking_setup(allow_guests: true)

      capture_log(fn ->
        assert {:error, :booking_failed} =
                 Create.execute(meeting_params, form_data)
      end)

      assert [%Error{kind: "Elixir.Tymeslot.Infrastructure.ErrorTracking.HandledError"} = error] =
               Error |> Repo.all() |> Repo.preload(:occurrences)

      assert error.reason == "%Ecto.Changeset{}"
      assert [%{context: context}] = error.occurrences
      assert context["organizer_user_id"] == meeting_params.organizer_user_id
      assert context["meeting_type_id"] == meeting_params.meeting_type_id
    end
  end
end
