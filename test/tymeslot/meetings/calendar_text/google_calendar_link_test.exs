defmodule Tymeslot.Meetings.CalendarText.GoogleCalendarLinkTest do
  use ExUnit.Case, async: true
  @moduletag :integrations
  @moduletag :meetings
  @moduletag :calendar

  alias Tymeslot.Meetings.CalendarText.GoogleCalendarLink

  @details %{
    title: "Strategy Session",
    start_time: ~U[2026-03-10 14:00:00Z],
    end_time: ~U[2026-03-10 15:30:00Z]
  }

  defp params(details, locale \\ "en") do
    url = GoogleCalendarLink.url(details, locale)
    assert "https://calendar.google.com/calendar/render?" <> query = url
    URI.decode_query(query)
  end

  test "prefills Google's new-event form with the title and UTC times" do
    assert %{"action" => "TEMPLATE", "text" => "Strategy Session"} = params(@details)
    assert params(@details)["dates"] == "20260310T140000Z/20260310T153000Z"
  end

  test "sends a time held in another zone as the same instant in UTC" do
    start_time = DateTime.new!(~D[2026-03-10], ~T[09:00:00], "America/New_York")
    end_time = DateTime.add(start_time, 3600)

    assert params(%{@details | start_time: start_time, end_time: end_time})["dates"] ==
             "20260310T130000Z/20260310T140000Z"
  end

  test "sends an all-day event as dates, with the exclusive end date" do
    details =
      Map.merge(@details, %{all_day: true, start_date: ~D[2026-03-10], end_date: ~D[2026-03-11]})

    assert params(details)["dates"] == "20260310/20260311"
  end

  test "encodes spaces as %20, which Google's form decodes, never as +" do
    url = GoogleCalendarLink.url(@details, "en")

    assert url =~ "text=Strategy%20Session"
    refute url =~ "+"
  end

  describe "location" do
    test "is the named place of an in-person meeting, even with a video room" do
      details =
        Map.merge(@details, %{
          location_type: :in_person,
          location: "Room 4, Main Building",
          meeting_url: "https://video.example.com/room"
        })

      assert params(details)["location"] == "Room 4, Main Building"
      assert params(details)["details"] =~ "https://video.example.com/room"
    end

    test "is the video link of a video meeting, where the .ics says \"Video Call\"" do
      details = Map.put(@details, :meeting_url, "https://video.example.com/room")

      assert params(details)["location"] == "https://video.example.com/room"
    end

    test "is left out when the meeting records none" do
      refute Map.has_key?(params(@details), "location")
    end
  end

  describe "details" do
    test "carry the description and custom answers the .ics file carries" do
      details =
        Map.merge(@details, %{
          description: "Bring the signed contract.",
          custom_fields_snapshot: [%{"id" => "f1", "type" => "short_text", "label" => "Company"}],
          custom_field_answers: %{"f1" => "Acme"}
        })

      assert params(details)["details"] == "Bring the signed contract.\n\nCompany: Acme"
    end

    test "leave out questions without an answer, and the answers altogether when all are blank" do
      details =
        Map.merge(@details, %{
          description: "Bring the signed contract.",
          custom_fields_snapshot: [
            %{"id" => "f1", "type" => "short_text", "label" => "Phone"},
            %{"id" => "f2", "type" => "short_text", "label" => "Company"}
          ]
        })

      answered = Map.put(details, :custom_field_answers, %{"f1" => "", "f2" => "Acme"})
      assert params(answered)["details"] == "Bring the signed contract.\n\nCompany: Acme"

      blank = Map.put(details, :custom_field_answers, %{"f1" => ""})
      assert params(blank)["details"] == "Bring the signed contract."
    end

    test "are cut at 1500 bytes on a character boundary, ending in an ellipsis" do
      # Two-byte characters, so an odd byte budget falls inside one.
      details = Map.put(@details, :description, String.duplicate("é", 2000))

      text = params(details)["details"]

      assert String.valid?(text)
      assert String.ends_with?(text, "…")
      assert byte_size(text) <= 1500
      assert byte_size(text) > 1490
    end

    test "are left whole when within the cap" do
      details = Map.put(@details, :description, String.duplicate("a", 1500))

      assert params(details)["details"] == String.duplicate("a", 1500)
    end
  end

  test "renders its own text in the given locale" do
    details = Map.put(@details, :meeting_url, "https://video.example.com/room")

    assert params(details, "de")["details"] =~ "Video-Meeting:"
  end
end
