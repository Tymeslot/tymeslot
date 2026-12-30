defmodule Tymeslot.Integrations.Calendar.ICalBuilder.AlarmsTest do
  @moduledoc """
  The VALARMs `build_simple_event/3` writes. RFC 5545 §3.6.6 requires an
  `EMAIL` alarm to carry a `SUMMARY` and an `ATTENDEE`; one written without
  them may be rejected by a strict server or ignored by other clients.
  """
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :unit

  alias Tymeslot.Integrations.Calendar.ICalBuilder

  @event %{
    summary: "Board meeting, Q3",
    organizer_email: "host@example.com",
    start_time: ~U[2026-09-10 09:00:00Z],
    end_time: ~U[2026-09-10 10:00:00Z]
  }

  # Unfolded as RFC 5545 §3.1 has it, a CRLF alone ending a line: a reader
  # that takes a bare LF for a line break as well would not notice one here.
  defp alarm_lines(event_data) do
    "uid-1"
    |> ICalBuilder.build_simple_event(event_data)
    |> String.replace("\r\n ", "")
    |> String.split("\r\n")
    |> Enum.drop_while(&(&1 != "BEGIN:VALARM"))
    |> Enum.take_while(&(&1 != "END:VALARM"))
  end

  describe "an email reminder" do
    test "is addressed to the organiser and titled after the event" do
      lines = alarm_lines(Map.put(@event, :reminders, [%{method: :email, minutes_before: 30}]))

      assert "ACTION:EMAIL" in lines
      assert "ATTENDEE:mailto:host@example.com" in lines
      assert "SUMMARY:Board meeting\\, Q3" in lines
      assert "DESCRIPTION:Reminder" in lines
    end

    test "round-tripped through the cache with string keys is addressed the same way" do
      lines =
        alarm_lines(Map.put(@event, :reminders, [%{"method" => "email", "minutes_before" => 30}]))

      assert "ACTION:EMAIL" in lines
      assert "ATTENDEE:mailto:host@example.com" in lines
      assert "SUMMARY:Board meeting\\, Q3" in lines
    end

    test "on an untitled event still carries a SUMMARY" do
      lines =
        alarm_lines(
          @event
          |> Map.put(:summary, "")
          |> Map.put(:reminders, [%{method: :email, minutes_before: 30}])
        )

      assert "SUMMARY:Reminder" in lines
    end

    test "with no organiser address becomes a display alarm" do
      lines =
        alarm_lines(
          @event
          |> Map.delete(:organizer_email)
          |> Map.put(:reminders, [%{method: :email, minutes_before: 30}])
        )

      assert "ACTION:DISPLAY" in lines
      refute "ACTION:EMAIL" in lines
    end
  end

  test "a popup reminder stays a bare display alarm" do
    lines = alarm_lines(Map.put(@event, :reminders, [%{method: :popup, minutes_before: 10}]))

    assert lines == ["BEGIN:VALARM", "TRIGGER:-PT10M", "ACTION:DISPLAY", "DESCRIPTION:Reminder"]
  end

  test "every line of an event that carries all it can ends in CRLF" do
    for mode <- [:contact, :attendee, {:organiser_attendee, ["host@example.com"]}] do
      document =
        ICalBuilder.build_simple_event(
          "uid-1",
          Map.merge(@event, %{
            description: "Bring the numbers.\r\nAnd the slides.\nBoth.",
            location: "Room 4\nThird floor",
            conference_url: "https://meet.example.com/board",
            attachments: [
              %{url: "https://example.com/a.pdf", content_type: "application/pdf"},
              %{url: "https://example.com/b.pdf"}
            ],
            transparency: :opaque,
            status: :confirmed,
            visibility: :private,
            colour: "tomato",
            series_timezone: "Europe/Berlin",
            recurrence_rule: "FREQ=WEEKLY",
            recurrence_exceptions: [~D[2026-09-17], ~D[2026-09-24]],
            attendees: ["ada@example.com", "grace@example.com"],
            reminders: [
              %{method: :popup, minutes_before: 10},
              %{method: :email, minutes_before: 1440}
            ]
          }),
          mode
        )

      refute document =~ ~r/(?<!\r)\n/
      refute document =~ ~r/\r(?!\n)/
      assert String.ends_with?(document, "END:VEVENT\r\nEND:VCALENDAR\r\n")

      # So each is folded, or left whole, as a line of its own.
      for line <- [
            "END:VALARM",
            "END:VTIMEZONE",
            "ACTION:EMAIL",
            "ATTACH:https://example.com/b.pdf"
          ],
          do: assert(line in String.split(document, "\r\n"))
    end
  end
end
