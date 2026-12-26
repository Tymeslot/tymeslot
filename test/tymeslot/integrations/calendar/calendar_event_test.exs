defmodule Tymeslot.Integrations.Calendar.CalendarEventTest do
  use ExUnit.Case, async: true

  @moduletag :unit
  @moduletag :calendar
  @moduletag :integrations

  alias Tymeslot.Integrations.Calendar.CalendarEvent

  describe "new/1" do
    test "creates a valid timed event" do
      attrs = %{
        uid: "test-123",
        calendar_integration_id: 1,
        provider: :google,
        provider_calendar_id: "primary",
        provider_event_id: "google-evt-123",
        summary: "Team Standup",
        all_day: false,
        start_at: ~U[2026-04-08 10:00:00Z],
        end_at: ~U[2026-04-08 10:30:00Z],
        timezone: "Europe/London",
        transparency: :opaque,
        status: :confirmed,
        synced_at: ~U[2026-04-08 09:00:00Z]
      }

      assert {:ok, %CalendarEvent{} = event} = CalendarEvent.new(attrs)
      assert event.uid == "test-123"
      assert event.summary == "Team Standup"
      assert event.all_day == false
      assert event.start_at == ~U[2026-04-08 10:00:00Z]
      assert event.transparency == :opaque
      assert event.status == :confirmed
      assert event.attendees == []
      assert event.reminders == []
      assert event.provider_metadata == %{}
      assert event.created_by_tymeslot == false
    end

    test "creates a valid all-day event" do
      attrs = %{
        uid: "allday-456",
        calendar_integration_id: 1,
        provider: :caldav,
        provider_calendar_id: "/cal/personal",
        all_day: true,
        start_date: ~D[2026-04-08],
        end_date: ~D[2026-04-09],
        synced_at: ~U[2026-04-08 09:00:00Z]
      }

      assert {:ok, %CalendarEvent{} = event} = CalendarEvent.new(attrs)
      assert event.all_day == true
      assert event.start_date == ~D[2026-04-08]
      assert event.end_date == ~D[2026-04-09]
      assert event.start_at == nil
      assert event.end_at == nil
      assert event.transparency == :opaque
      assert event.status == :confirmed
    end

    test "rejects all-day event with start_at set" do
      attrs = %{
        uid: "bad-allday",
        calendar_integration_id: 1,
        provider: :google,
        provider_calendar_id: "primary",
        all_day: true,
        start_date: ~D[2026-04-08],
        end_date: ~D[2026-04-09],
        start_at: ~U[2026-04-08 10:00:00Z],
        synced_at: ~U[2026-04-08 09:00:00Z]
      }

      assert {:error, _reason} = CalendarEvent.new(attrs)
    end

    test "rejects timed event with start_date set" do
      attrs = %{
        uid: "bad-timed",
        calendar_integration_id: 1,
        provider: :google,
        provider_calendar_id: "primary",
        all_day: false,
        start_at: ~U[2026-04-08 10:00:00Z],
        end_at: ~U[2026-04-08 10:30:00Z],
        start_date: ~D[2026-04-08],
        synced_at: ~U[2026-04-08 09:00:00Z]
      }

      assert {:error, _reason} = CalendarEvent.new(attrs)
    end

    test "rejects missing uid" do
      attrs = %{
        calendar_integration_id: 1,
        provider: :google,
        provider_calendar_id: "primary",
        all_day: false,
        start_at: ~U[2026-04-08 10:00:00Z],
        end_at: ~U[2026-04-08 10:30:00Z],
        synced_at: ~U[2026-04-08 09:00:00Z]
      }

      assert {:error, _reason} = CalendarEvent.new(attrs)
    end

    test "rejects empty uid" do
      attrs = %{
        uid: "",
        calendar_integration_id: 1,
        provider: :google,
        provider_calendar_id: "primary",
        all_day: false,
        start_at: ~U[2026-04-08 10:00:00Z],
        end_at: ~U[2026-04-08 10:30:00Z],
        synced_at: ~U[2026-04-08 09:00:00Z]
      }

      assert {:error, _reason} = CalendarEvent.new(attrs)
    end

    test "rejects timed event missing start_at" do
      attrs = %{
        uid: "no-start",
        calendar_integration_id: 1,
        provider: :google,
        provider_calendar_id: "primary",
        all_day: false,
        end_at: ~U[2026-04-08 10:30:00Z],
        synced_at: ~U[2026-04-08 09:00:00Z]
      }

      assert {:error, _reason} = CalendarEvent.new(attrs)
    end

    test "rejects all-day event missing start_date" do
      attrs = %{
        uid: "no-date",
        calendar_integration_id: 1,
        provider: :google,
        provider_calendar_id: "primary",
        all_day: true,
        end_date: ~D[2026-04-09],
        synced_at: ~U[2026-04-08 09:00:00Z]
      }

      assert {:error, _reason} = CalendarEvent.new(attrs)
    end

    # The all-day pair is stored in `:date` columns and the timed pair in
    # `:utc_datetime_usec` columns, so a value of the wrong struct type is
    # rejected here rather than raising inside the batch insert, which would
    # take the whole calendar's sync down with it.
    test "rejects an all-day event whose end_date is a DateTime" do
      attrs = %{
        uid: "mixed-end",
        calendar_integration_id: 1,
        provider: :caldav,
        provider_calendar_id: "/cal/",
        all_day: true,
        start_date: ~D[2026-04-08],
        end_date: ~U[2026-04-09 12:00:00Z],
        synced_at: ~U[2026-04-08 09:00:00Z]
      }

      assert {:error, reason} = CalendarEvent.new(attrs)
      assert reason =~ "Date"
    end

    test "rejects a timed event whose end_at is a Date" do
      attrs = %{
        uid: "mixed-start",
        calendar_integration_id: 1,
        provider: :caldav,
        provider_calendar_id: "/cal/",
        all_day: false,
        start_at: ~U[2026-04-08 09:00:00Z],
        end_at: ~D[2026-04-09],
        synced_at: ~U[2026-04-08 09:00:00Z]
      }

      assert {:error, reason} = CalendarEvent.new(attrs)
      assert reason =~ "DateTime"
    end

    test "rejects google event without provider_event_id" do
      attrs = %{
        uid: "google-no-event-id",
        calendar_integration_id: 1,
        provider: :google,
        provider_calendar_id: "primary",
        all_day: false,
        start_at: ~U[2026-04-08 10:00:00Z],
        end_at: ~U[2026-04-08 10:30:00Z],
        synced_at: ~U[2026-04-08 09:00:00Z]
      }

      assert {:error, reason} = CalendarEvent.new(attrs)
      assert reason =~ "provider_event_id"
    end

    test "rejects google event with empty provider_event_id" do
      attrs = %{
        uid: "google-empty-event-id",
        calendar_integration_id: 1,
        provider: :google,
        provider_calendar_id: "primary",
        provider_event_id: "",
        all_day: false,
        start_at: ~U[2026-04-08 10:00:00Z],
        end_at: ~U[2026-04-08 10:30:00Z],
        synced_at: ~U[2026-04-08 09:00:00Z]
      }

      assert {:error, reason} = CalendarEvent.new(attrs)
      assert reason =~ "provider_event_id"
    end

    test "rejects outlook event without provider_event_id" do
      attrs = %{
        uid: "outlook-no-event-id",
        calendar_integration_id: 1,
        provider: :outlook,
        provider_calendar_id: "AAMkAG...",
        all_day: false,
        start_at: ~U[2026-04-08 10:00:00Z],
        end_at: ~U[2026-04-08 10:30:00Z],
        synced_at: ~U[2026-04-08 09:00:00Z]
      }

      assert {:error, reason} = CalendarEvent.new(attrs)
      assert reason =~ "provider_event_id"
    end

    test "accepts caldav event without provider_event_id" do
      attrs = %{
        uid: "caldav-no-event-id",
        calendar_integration_id: 1,
        provider: :caldav,
        provider_calendar_id: "/cal/personal",
        all_day: false,
        start_at: ~U[2026-04-08 10:00:00Z],
        end_at: ~U[2026-04-08 10:30:00Z],
        synced_at: ~U[2026-04-08 09:00:00Z]
      }

      assert {:ok, %CalendarEvent{}} = CalendarEvent.new(attrs)
    end
  end

  describe "new!/1" do
    test "returns struct on valid input" do
      attrs = %{
        uid: "bang-test",
        calendar_integration_id: 1,
        provider: :google,
        provider_calendar_id: "primary",
        provider_event_id: "google-evt-bang",
        all_day: false,
        start_at: ~U[2026-04-08 10:00:00Z],
        end_at: ~U[2026-04-08 10:30:00Z],
        synced_at: ~U[2026-04-08 09:00:00Z]
      }

      assert %CalendarEvent{uid: "bang-test"} = CalendarEvent.new!(attrs)
    end

    test "raises on invalid input" do
      assert_raise ArgumentError, fn ->
        CalendarEvent.new!(%{uid: ""})
      end
    end
  end

  describe "unique_copies/1" do
    defp copy(attrs) do
      Map.merge(
        %{
          uid: "shared",
          start_time: ~U[2026-06-15 10:00:00Z],
          end_time: ~U[2026-06-15 11:00:00Z],
          status: "confirmed",
          transparency: "opaque"
        },
        attrs
      )
    end

    test "keeps the copy that blocks, wherever it comes" do
      busy = copy(%{summary: "Busy"})

      for attrs <- [%{status: "declined"}, %{status: "CANCELLED"}, %{transparency: "transparent"}] do
        other = copy(attrs)

        assert CalendarEvent.unique_copies([other, busy]) == [busy]
        assert CalendarEvent.unique_copies([busy, other]) == [busy]
      end
    end

    test "keeps each occurrence of a series" do
      later = copy(%{start_time: ~U[2026-06-22 10:00:00Z], end_time: ~U[2026-06-22 11:00:00Z]})

      copies = CalendarEvent.unique_copies([copy(%{}), later, later])
      assert Enum.sort_by(copies, & &1.start_time, DateTime) == [copy(%{}), later]
    end

    test "keeps the one that ends last of those that block" do
      day = ~D[2026-06-15]

      for {shorter, longer} <- [
            {copy(%{}), copy(%{end_time: ~U[2026-06-15 12:00:00Z]})},
            # An end that comes later in time and earlier field by field.
            {copy(%{end_time: ~U[2026-06-30 11:00:00Z]}),
             copy(%{end_time: ~U[2026-07-01 10:00:00Z]})},
            {copy(%{start_time: day, end_time: ~D[2026-06-30]}),
             copy(%{start_time: day, end_time: ~D[2026-07-01]})},
            {copy(%{end_time: nil}), copy(%{})}
          ] do
        assert CalendarEvent.unique_copies([shorter, longer]) == [longer]
        assert CalendarEvent.unique_copies([longer, shorter]) == [longer]
      end
    end

    test "keeps a shorter copy that blocks over a longer one that does not" do
      busy = copy(%{})
      declined = copy(%{end_time: ~U[2026-06-15 12:00:00Z], status: "declined"})

      assert CalendarEvent.unique_copies([declined, busy]) == [busy]
      assert CalendarEvent.unique_copies([busy, declined]) == [busy]
    end
  end

  describe "blocking?/1" do
    test "confirmed opaque event blocks" do
      {:ok, event} = build_timed_event(%{status: :confirmed, transparency: :opaque})
      assert CalendarEvent.blocking?(event)
    end

    test "tentative opaque event blocks" do
      {:ok, event} = build_timed_event(%{status: :tentative, transparency: :opaque})
      assert CalendarEvent.blocking?(event)
    end

    test "cancelled event does not block" do
      {:ok, event} = build_timed_event(%{status: :cancelled})
      refute CalendarEvent.blocking?(event)
    end

    test "declined event does not block" do
      {:ok, event} = build_timed_event(%{status: :declined})
      refute CalendarEvent.blocking?(event)
    end

    test "transparent event does not block" do
      {:ok, event} = build_timed_event(%{transparency: :transparent})
      refute CalendarEvent.blocking?(event)
    end

    test "transparent cancelled event does not block" do
      {:ok, event} = build_timed_event(%{status: :cancelled, transparency: :transparent})
      refute CalendarEvent.blocking?(event)
    end

    # Plain maps produced by the OAuth fresh-fetch path (convert_events).
    # These carry string-valued status/transparency fields and must not raise function_clause.
    test "plain map with confirmed status blocks" do
      event = %{
        uid: "x",
        status: "confirmed",
        transparency: nil,
        start_time: ~U[2026-04-13 09:00:00Z],
        end_time: ~U[2026-04-13 10:00:00Z]
      }

      assert CalendarEvent.blocking?(event)
    end

    test "plain map with cancelled status does not block" do
      event = %{
        uid: "x",
        status: "cancelled",
        transparency: nil,
        start_time: ~U[2026-04-13 09:00:00Z],
        end_time: ~U[2026-04-13 10:00:00Z]
      }

      refute CalendarEvent.blocking?(event)
    end

    # The CalDAV family's fresh read passes the parsed event through, carrying
    # the property's own value.
    test "plain map with the iCalendar STATUS:CANCELLED value does not block" do
      event = %{
        uid: "x",
        status: "CANCELLED",
        transparency: nil,
        start_time: ~U[2026-04-13 09:00:00Z],
        end_time: ~U[2026-04-13 10:00:00Z]
      }

      refute CalendarEvent.blocking?(event)
    end

    test "plain map with declined status does not block" do
      event = %{
        uid: "x",
        status: "declined",
        transparency: nil,
        start_time: ~U[2026-04-13 09:00:00Z],
        end_time: ~U[2026-04-13 10:00:00Z]
      }

      refute CalendarEvent.blocking?(event)
    end

    test "plain map with transparent transparency does not block" do
      event = %{
        uid: "x",
        status: "confirmed",
        transparency: "transparent",
        start_time: ~U[2026-04-13 09:00:00Z],
        end_time: ~U[2026-04-13 10:00:00Z]
      }

      refute CalendarEvent.blocking?(event)
    end

    test "plain map with opaque transparency blocks" do
      event = %{
        uid: "x",
        status: "confirmed",
        transparency: "opaque",
        start_time: ~U[2026-04-13 09:00:00Z],
        end_time: ~U[2026-04-13 10:00:00Z]
      }

      assert CalendarEvent.blocking?(event)
    end

    # RFC 5545 §3.6.1: a DATE-TIME DTSTART with no end marks a moment.
    test "a timed event that ends as it starts does not block" do
      {:ok, event} = build_timed_event(%{end_at: ~U[2026-04-08 10:00:00Z]})
      refute CalendarEvent.blocking?(event)
    end

    test "plain map that ends as it starts does not block" do
      event = %{
        uid: "x",
        status: "confirmed",
        transparency: "opaque",
        start_time: ~U[2026-04-13 09:00:00Z],
        end_time: ~U[2026-04-13 09:00:00Z]
      }

      refute CalendarEvent.blocking?(event)
    end

    test "an all-day event blocks" do
      {:ok, event} =
        build_timed_event(%{
          all_day: true,
          start_at: nil,
          end_at: nil,
          start_date: ~D[2026-04-08],
          end_date: ~D[2026-04-09]
        })

      assert CalendarEvent.blocking?(event)
    end

    defp build_timed_event(overrides) do
      base = %{
        uid: "blocking-test-#{System.unique_integer([:positive])}",
        calendar_integration_id: 1,
        provider: :google,
        provider_calendar_id: "primary",
        provider_event_id: "google-evt-blocking",
        all_day: false,
        start_at: ~U[2026-04-08 10:00:00Z],
        end_at: ~U[2026-04-08 10:30:00Z],
        synced_at: ~U[2026-04-08 09:00:00Z]
      }

      CalendarEvent.new(Map.merge(base, overrides))
    end
  end
end
