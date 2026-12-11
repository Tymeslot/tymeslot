defmodule Tymeslot.Meetings.CalendarText.GoogleCalendarLinkCapTest do
  @moduledoc """
  The byte cap on the Google Calendar event's details: long free text gives
  way so the video link, the custom answers and the free-tier footer arrive
  whole.
  """

  use ExUnit.Case, async: true
  @moduletag :integrations
  @moduletag :meetings
  @moduletag :calendar

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Meetings.CalendarText.EventText
  alias Tymeslot.Meetings.CalendarText.GoogleCalendarLink

  @branding_url "https://tymeslot.example.com/?utm_source=ics"
  @footer "Scheduled with Tymeslot: #{@branding_url}"
  @note String.duplicate("n", 2000)
  @message String.duplicate("m", 2000)

  # An in-person meeting with a video room: Google's location is the venue,
  # so the details are the only place the video link appears.
  @details %{
    title: "Site visit",
    start_time: ~U[2026-03-10 14:00:00Z],
    end_time: ~U[2026-03-10 15:00:00Z],
    description: "Agenda",
    location_type: :in_person,
    location: "Room 4, Main Building",
    meeting_url: "https://video.example.com/room",
    organizer_name: "Host",
    organizer_user_id: 42,
    attendee_name: "Guest",
    custom_fields_snapshot: [%{"id" => "f1", "type" => "short_text", "label" => "Company"}],
    custom_field_answers: %{"f1" => "Acme"}
  }

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      ics_branding_url: @branding_url,
      show_branding: true,
      subscription_manager: Tymeslot.Payments.SubscriptionManagerMock
    )

    stub(Tymeslot.Payments.SubscriptionManagerMock, :should_show_branding?, &(&1 == 42))
    :ok
  end

  defp details_param(details) do
    "https://calendar.google.com/calendar/render?" <> query =
      GoogleCalendarLink.url(details, "en")

    URI.decode_query(query)["details"]
  end

  test "a long note and message give way, keeping the video link, answers and footer whole" do
    details = Map.merge(@details, %{organizer_note: @note, attendee_message: @message})

    text = details_param(details)

    assert byte_size(text) <= 1500
    assert String.starts_with?(text, "Agenda\n\n")
    # The note is cut first; nothing of it fits, so it is left out whole.
    refute text =~ "Message from Host:"
    assert text =~ ~r/Message from Guest:\nm+…\n\nVideo meeting: /
    assert text =~ "Video meeting: https://video.example.com/room\n\nCompany: Acme\n\n#{@footer}"
    assert String.ends_with?(text, @footer)
  end

  test "a long note alone is cut, keeping the attendee's message whole" do
    details = Map.merge(@details, %{organizer_note: @note, attendee_message: "See you there"})

    text = details_param(details)

    assert byte_size(text) <= 1500
    assert text =~ ~r/Message from Host:\nn+…\n\nMessage from Guest:\nSee you there\n\n/
    assert String.ends_with?(text, "Company: Acme\n\n#{@footer}")
  end

  test "the .ics description, which has no cap, keeps the free text whole" do
    details = Map.merge(@details, %{organizer_note: @note, attendee_message: @message})

    text = EventText.description(details)

    assert text =~ "Message from Host:\n#{@note}\n\nMessage from Guest:\n#{@message}\n\n"
    assert String.ends_with?(text, "Company: Acme\n\n#{@footer}")
  end
end
