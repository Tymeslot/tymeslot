defmodule Tymeslot.Bookings.BookerGuestsTest do
  use ExUnit.Case, async: true

  @moduletag :bookings
  @moduletag :unit

  alias Tymeslot.Bookings.BookerGuests
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.MeetingTypes.MeetingTypeSchema

  @by_email %MeetingTypeSchema{allow_guests: true, guest_mode: :email}
  @by_number %MeetingTypeSchema{allow_guests: true, guest_mode: :number}

  defp resolve(submitted, meeting_type),
    do: BookerGuests.resolve(submitted, "one@example.com", meeting_type)

  test "a booking without guests is for the booker alone" do
    for meeting_type <- [@by_email, @by_number], submitted <- [%{}, %{guest_emails: nil}] do
      assert submitted |> resolve(meeting_type) |> BookerGuests.people() == 1
    end
  end

  test "the booking is for the booker and every guest, however they were given" do
    assert BookerGuests.people(%{emails: ["a@example.com", "b@example.com"], unnamed: 0}) == 3
    assert BookerGuests.people(%{emails: [], unnamed: 3}) == 4
  end

  test "only what the type asks for counts" do
    submitted = %{guest_emails: ["a@example.com", "b@example.com"], guest_count: 5}

    assert resolve(submitted, @by_email) == %{
             emails: ["a@example.com", "b@example.com"],
             unnamed: 0
           }

    assert resolve(submitted, @by_number) == %{emails: [], unnamed: 5}

    for meeting_type <- [@by_email, @by_number] do
      assert resolve(submitted, %{meeting_type | allow_guests: false}) == %{
               emails: [],
               unnamed: 0
             }
    end
  end

  test "drops addresses that are invalid, repeated or the booker's own" do
    emails = ["One@Example.com ", "a@example.com", "not-an-email", "a@example.com"]

    assert %{emails: ["a@example.com"]} = resolve(%{guest_emails: emails}, @by_email)
  end

  test "cuts either kind to the type's limit, or the page's default without one" do
    emails = ["a@example.com", "b@example.com", "c@example.com"]
    limit = &%{&1 | max_guests_per_booking: 2}

    assert resolve(%{guest_emails: emails}, limit.(@by_email)).emails == Enum.take(emails, 2)
    assert resolve(%{guest_count: 3}, limit.(@by_number)).unnamed == 2

    assert resolve(%{guest_count: 1_000_000}, @by_number).unnamed ==
             Guests.default_booking_limit()
  end

  test "a number that is no positive whole number brings nobody" do
    for count <- [0, -3, 2.5, "4", nil, %{}] do
      assert resolve(%{guest_count: count}, @by_number).unnamed == 0
    end
  end
end
