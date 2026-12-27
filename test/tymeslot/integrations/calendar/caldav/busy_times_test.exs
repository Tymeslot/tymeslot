defmodule Tymeslot.Integrations.Calendar.CalDAV.BusyTimesTest do
  @moduledoc """
  What the events of a calendar on a CalDAV server take from the booking page,
  on the page and on submit.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :availability
  @moduletag :bookings
  @moduletag :integration

  import Tymeslot.BusyTimeHelpers

  alias Ecto.Changeset

  setup :setup_caldav_host

  test "an event that lists the dates it repeats on blocks each of them", %{date: date} = ctx do
    serve_calendar([
      document([
        [
          "UID:shift",
          "DTSTART:#{stamp(Date.add(date, -7), ~T[14:00:00])}",
          "DTEND:#{stamp(Date.add(date, -7), ~T[15:00:00])}",
          "RDATE:#{stamp(date, ~T[14:00:00])}",
          "SUMMARY:Shift"
        ]
      ])
    ])

    slots = offered(ctx, date)
    refute "2:00 PM" in slots
    assert "12:00 PM" in slots

    assert {:error, :slot_taken} = book(ctx, date, "14:00")
    assert {:ok, _meeting} = book(ctx, date, "12:00")
  end

  describe "an event that ends on a date alone, the day it starts" do
    for zone <- ["Pacific/Auckland", "America/New_York"],
        {kind, lines} <- [{"single", []}, {"repeating", ["RRULE:FREQ=WEEKLY"]}] do
      test "blocks an hour from its start, #{kind} in #{zone}", %{date: date} = ctx do
        serve_calendar([document([date_ended_event(date, unquote(zone), lines: unquote(lines))])])

        # The host's buffer after the hour takes the three o'clock slot too.
        slots = offered(ctx, date)
        refute "2:00 PM" in slots
        refute "3:00 PM" in slots
        assert "12:00 PM" in slots
        assert "3:30 PM" in slots

        assert {:error, :slot_taken} = book(ctx, date, "14:00")
        assert {:ok, _meeting} = book(ctx, date, "16:00")
      end
    end
  end

  # Midnight in this zone is noon where the host is.
  test "an event that ends on a date alone blocks until midnight in its own zone",
       %{date: date} = ctx do
    event = date_ended_event(Date.add(date, -1), "Etc/GMT+12", end_date: date)
    serve_calendar([document([event])])

    slots = offered(ctx, date)
    refute "11:00 AM" in slots
    assert "12:30 PM" in slots
    assert {:error, :slot_taken} = book(ctx, date, "11:00")
  end

  describe "a meeting on two calendars, lengthened on one of them" do
    @other_path "/calendars/host/work/"

    defp meeting(date, until, lines \\ []) do
      document([
        [
          "UID:review",
          "DTSTART:#{stamp(date, ~T[14:00:00])}",
          "DTEND:#{stamp(date, until)}",
          "SUMMARY:Review"
        ] ++ lines
      ])
    end

    defp assert_busy_until_five(%{date: date} = ctx) do
      slots = offered(ctx, date)
      refute "4:00 PM" in slots
      assert "12:00 PM" in slots
      assert {:error, :slot_taken} = book(ctx, date, "16:00")
    end

    test "of one account blocks for the longer", %{date: date, integration: integration} = ctx do
      paths = [calendar_path(), @other_path]

      integration
      |> Changeset.change(
        calendar_paths: paths,
        calendar_list: for(path <- paths, do: %{id: path, path: path, name: path, selected: true})
      )
      |> Repo.update!()

      for [first, second] <- [[~T[15:00:00], ~T[17:00:00]], [~T[17:00:00], ~T[15:00:00]]] do
        serve_calendars(%{
          calendar_path() => [meeting(date, first)],
          @other_path => [meeting(date, second)]
        })

        assert_busy_until_five(ctx)
      end
    end

    test "of two accounts blocks for the longer", %{date: date, user: user} = ctx do
      insert(:calendar_integration,
        user: user,
        provider: "nextcloud",
        base_url: "https://cloud.example.com",
        calendar_paths: [@other_path],
        calendar_list: [%{id: @other_path, path: @other_path, name: "Work", selected: true}]
      )

      for [first, second] <- [[~T[15:00:00], ~T[17:00:00]], [~T[17:00:00], ~T[15:00:00]]] do
        serve_calendars(%{
          calendar_path() => [meeting(date, first)],
          @other_path => [meeting(date, second)]
        })

        assert_busy_until_five(ctx)
      end
    end
  end
end
