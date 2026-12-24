defmodule Tymeslot.Integrations.Calendar.Outlook.EventNormaliserTest do
  use Tymeslot.DataCase, async: true
  @moduletag :integrations

  alias Tymeslot.Infrastructure.Logging.Redactor
  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.Outlook.EventNormaliser
  alias Tymeslot.Test.LogCapture

  @synced_at ~U[2024-03-15 12:00:00Z]

  @context %{
    calendar_integration_id: 42,
    provider_calendar_id: "cal-123",
    synced_at: @synced_at
  }

  defp build_raw_event(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "graph-id-1",
        "iCalUId" => "ical-uid-1",
        "subject" => "Team Standup",
        "body" => %{"content" => "Daily sync"},
        "location" => %{"displayName" => "Room 42"},
        "showAs" => "busy",
        "sensitivity" => "normal",
        "isAllDay" => false,
        "isCancelled" => false,
        "responseStatus" => %{"response" => "accepted"},
        "start" => %{"dateTime" => "2024-03-15T14:00:00Z", "timeZone" => "UTC"},
        "end" => %{"dateTime" => "2024-03-15T15:00:00Z", "timeZone" => "UTC"},
        "organizer" => %{
          "emailAddress" => %{"address" => "boss@example.com", "name" => "The Boss"}
        },
        "attendees" => [],
        "reminderMinutesBeforeStart" => 15,
        "recurrence" => nil,
        "seriesMasterId" => nil
      },
      overrides
    )
  end

  describe "normalise_events/2" do
    # PostgreSQL refuses a NUL byte in text and jsonb; one left in fails the
    # whole batch's cache write.
    test "strips NUL bytes from every text the event carries" do
      raw =
        build_raw_event(%{
          "subject" => "Stand\u0000up",
          "body" => %{"content" => "Daily\u0000 sync"},
          "location" => %{"displayName" => "Room\u000042"},
          "attendees" => [
            %{
              "emailAddress" => %{"address" => "a@example.com", "name" => "An\u0000n"},
              "status" => %{"response" => "accepted"}
            }
          ]
        })

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)

      assert {event.summary, event.description, event.location} ==
               {"Standup", "Daily sync", "Room42"}

      assert [%{display_name: "Ann"}] = event.attendees
      # Stored as jsonb, which refuses a NUL byte as well.
      assert event.provider_metadata["subject"] == "Standup"
    end

    test "converts a standard timed event with correct fields" do
      raw = build_raw_event()

      assert {:ok, [%CalendarEvent{} = event]} = EventNormaliser.normalise_events([raw], @context)

      assert event.uid == "ical-uid-1"
      assert event.provider == :outlook
      assert event.calendar_integration_id == 42
      assert event.provider_calendar_id == "cal-123"
      assert event.synced_at == @synced_at
      assert event.summary == "Team Standup"
      assert event.description == "Daily sync"
      assert event.location == "Room 42"
      assert event.visibility == :public
      assert event.transparency == :opaque
      assert event.status == :confirmed
      assert event.all_day == false
      assert %DateTime{} = event.start_at
      assert %DateTime{} = event.end_at
      # Graph's `"UTC"` (a Windows zone name) is normalised to canonical IANA.
      assert event.timezone == "Etc/UTC"
      assert event.organiser == %{email: "boss@example.com", display_name: "The Boss"}
      assert [%{method: :popup, minutes_before: 15}] = event.reminders
      assert event.provider_metadata["id"] == "graph-id-1"
    end

    test "falls back to id when iCalUId is absent" do
      raw = build_raw_event(%{"iCalUId" => nil})

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)
      assert event.uid == "graph-id-1"
    end

    test "converts an all-day event to Date start_date/end_date" do
      raw =
        build_raw_event(%{
          "isAllDay" => true,
          "start" => %{"dateTime" => "2024-03-15T00:00:00.0000000", "timeZone" => "UTC"},
          "end" => %{"dateTime" => "2024-03-16T00:00:00.0000000", "timeZone" => "UTC"}
        })

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)

      assert event.all_day == true
      assert event.start_date == ~D[2024-03-15]
      assert event.end_date == ~D[2024-03-16]
      assert is_nil(event.start_at)
      assert is_nil(event.end_at)
    end

    test "free event maps to transparency: :transparent" do
      raw = build_raw_event(%{"showAs" => "free"})

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)
      assert event.transparency == :transparent
    end

    test "an out-of-office event is busy, with Graph's own state kept in its metadata" do
      raw = build_raw_event(%{"showAs" => "oof"})

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)
      assert event.transparency == :opaque
      assert event.provider_metadata["showAs"] == "oof"
    end

    test "cancelled event has status: :cancelled and is NOT filtered out" do
      raw = build_raw_event(%{"isCancelled" => true})

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)
      assert event.status == :cancelled
    end

    test "declined event has status: :declined and is NOT filtered out" do
      raw = build_raw_event(%{"responseStatus" => %{"response" => "declined"}})

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)
      assert event.status == :declined
    end

    test "tentative showAs maps to status: :tentative" do
      raw = build_raw_event(%{"showAs" => "tentative"})

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)
      assert event.status == :tentative
    end

    test "maps attendees with correct fields" do
      raw =
        build_raw_event(%{
          "attendees" => [
            %{
              "emailAddress" => %{"address" => "alice@example.com", "name" => "Alice"},
              "status" => %{"response" => "accepted"},
              "type" => "required"
            },
            %{
              "emailAddress" => %{"address" => "bob@example.com", "name" => "Bob"},
              "status" => %{"response" => "tentativelyAccepted"},
              "type" => "optional"
            }
          ]
        })

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)

      assert [alice, bob] = event.attendees
      assert alice.email == "alice@example.com"
      assert alice.display_name == "Alice"
      assert alice.response_status == :accepted
      assert alice.optional == false

      assert bob.email == "bob@example.com"
      assert bob.response_status == :tentative
      assert bob.optional == true
    end

    test "maps sensitivity to visibility" do
      for {sensitivity, expected} <- [
            {"normal", :public},
            {"private", :private},
            {"confidential", :confidential}
          ] do
        raw = build_raw_event(%{"sensitivity" => sensitivity})
        assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)
        assert event.visibility == expected
      end
    end

    test "maps recurrence pattern to a real RRULE string" do
      raw =
        build_raw_event(%{
          "recurrence" => %{
            "pattern" => %{"type" => "daily", "interval" => 2},
            "range" => %{"type" => "endDate", "endDate" => "2026-12-31"}
          }
        })

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)
      assert event.recurrence_rule == "FREQ=DAILY;INTERVAL=2;UNTIL=20261231T235959Z"
    end

    test "maps a weekly recurrence pattern with daysOfWeek" do
      raw =
        build_raw_event(%{
          "recurrence" => %{
            "pattern" => %{
              "type" => "weekly",
              "interval" => 1,
              "daysOfWeek" => ["monday", "wednesday"]
            },
            "range" => %{"type" => "noEnd"}
          }
        })

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)
      assert event.recurrence_rule == "FREQ=WEEKLY;BYDAY=MO,WE;WKST=SU"
    end

    test "invalid event is skipped" do
      # An event with no uid will fail CalendarEvent.new/1 validation
      invalid_raw = %{
        "id" => nil,
        "iCalUId" => nil,
        "subject" => "Bad Event",
        "isAllDay" => false,
        "start" => %{"dateTime" => "2024-03-15T14:00:00Z", "timeZone" => "UTC"},
        "end" => %{"dateTime" => "2024-03-15T15:00:00Z", "timeZone" => "UTC"},
        "showAs" => "busy",
        "isCancelled" => false,
        "responseStatus" => %{"response" => "accepted"}
      }

      valid_raw = build_raw_event()

      assert {:ok, events} = EventNormaliser.normalise_events([invalid_raw, valid_raw], @context)

      # Only the valid event should be in the result
      assert length(events) == 1
      assert hd(events).uid == "ical-uid-1"
    end

    test "an invalid event is logged by a fingerprint of its Graph id" do
      LogCapture.attach(scope: :test)
      raw = build_raw_event(%{"id" => "graph-id-bad", "start" => nil, "end" => nil})

      assert {:ok, []} = EventNormaliser.normalise_events([raw], @context)

      log = LogCapture.await_log("Skipping invalid Outlook calendar event")
      assert log.meta.event_id == Redactor.fingerprint("graph-id-bad")
    end

    test "handles empty event list" do
      assert {:ok, []} = EventNormaliser.normalise_events([], @context)
    end

    test "detects Tymeslot-created event via singleValueExtendedProperties" do
      raw =
        build_raw_event(%{
          "singleValueExtendedProperties" => [
            %{
              "id" => "String {00020329-0000-0000-C000-000000000046} Name createdBy",
              "value" => "tymeslot"
            }
          ]
        })

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)
      assert event.created_by_tymeslot == true
    end

    test "marks non-Tymeslot event as not created by Tymeslot" do
      raw = build_raw_event()

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)
      assert event.created_by_tymeslot == false
    end

    test "does not treat a property with the right value but wrong id as Tymeslot-created" do
      raw =
        build_raw_event(%{
          "singleValueExtendedProperties" => [
            %{"id" => "some-other-id", "value" => "tymeslot"}
          ]
        })

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)
      assert event.created_by_tymeslot == false
    end

    test "datetime without offset gets Z appended" do
      raw =
        build_raw_event(%{
          "start" => %{"dateTime" => "2024-03-15T14:00:00", "timeZone" => "Europe/Berlin"},
          "end" => %{"dateTime" => "2024-03-15T15:00:00", "timeZone" => "Europe/Berlin"}
        })

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)
      assert %DateTime{} = event.start_at
      assert event.timezone == "Europe/Berlin"
    end

    test "Windows zone name in originalStartTimeZone is normalised to IANA" do
      # Microsoft Graph returns Windows zone names like `"Romance Standard Time"`
      # for events created by native Outlook clients. Stored unsanitised, these
      # strings are not valid inputs for DateTime.from_naive and corrupt any
      # downstream calculation that tries to use them. We map them to IANA at
      # the normaliser boundary.
      raw =
        build_raw_event(%{
          "start" => %{"dateTime" => "2024-03-15T14:00:00Z", "timeZone" => "UTC"},
          "end" => %{"dateTime" => "2024-03-15T15:00:00Z", "timeZone" => "UTC"},
          "originalStartTimeZone" => "Romance Standard Time"
        })

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)
      assert event.timezone == "Europe/Paris"
    end

    test "Windows zone name in start.timeZone is normalised when originalStartTimeZone is absent" do
      raw =
        build_raw_event(%{
          "start" => %{
            "dateTime" => "2024-03-15T14:00:00Z",
            "timeZone" => "W. Europe Standard Time"
          },
          "end" => %{
            "dateTime" => "2024-03-15T15:00:00Z",
            "timeZone" => "W. Europe Standard Time"
          }
        })

      assert {:ok, [event]} = EventNormaliser.normalise_events([raw], @context)
      assert event.timezone == "Europe/Berlin"
    end
  end
end
