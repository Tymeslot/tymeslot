defmodule Tymeslot.Integrations.Calendar.TimingChangeTest do
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :unit

  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.TimingChange
  alias Tymeslot.Meetings.MeetingSchema

  @start ~U[2030-03-04 10:00:00Z]
  @booked_end ~U[2030-03-04 10:30:00Z]
  @later ~U[2030-03-04 11:30:00Z]

  defp meeting(seen),
    do: %MeetingSchema{start_time: @start, end_time: @booked_end, seen_calendar_end_time: seen}

  defp timed(start_at, end_at) do
    %CalendarEvent{
      uid: "evt",
      calendar_integration_id: 1,
      provider: "google",
      provider_calendar_id: "primary",
      all_day: false,
      start_at: start_at,
      end_at: end_at,
      synced_at: @start
    }
  end

  describe "classify/3 for a timed event" do
    test "a moved start is a move, whatever the end did" do
      assert TimingChange.classify(
               meeting(@booked_end),
               timed(~U[2030-03-04 09:00:00Z], @booked_end),
               nil
             ) ==
               :moved
    end

    test "an end matching the meeting's is no change" do
      assert TimingChange.classify(meeting(@later), timed(@start, @booked_end), nil) == :none
    end

    test "an end the calendar changed since it was last in step is followed" do
      assert TimingChange.classify(meeting(@booked_end), timed(@start, @later), nil) ==
               {:end_moved, @later}
    end

    test "an end the calendar has shown all along is no change" do
      assert TimingChange.classify(meeting(@later), timed(@start, @later), nil) == :none
    end

    test "a different end on a meeting with no seen end is taken as the starting point" do
      assert TimingChange.classify(meeting(nil), timed(@start, @later), nil) == :none
    end

    test "a calendar end changed again after one was accepted is followed" do
      changed_again = ~U[2030-03-04 12:00:00Z]

      assert TimingChange.classify(meeting(@later), timed(@start, changed_again), nil) ==
               {:end_moved, changed_again}
    end

    test "sub-second noise is no change, and the end followed is whole seconds" do
      noisy = DateTime.add(@later, 400_000, :microsecond)

      assert TimingChange.classify(meeting(@later), timed(@start, noisy), nil) == :none

      assert TimingChange.classify(meeting(@booked_end), timed(@start, noisy), nil) ==
               {:end_moved, @later}
    end

    test "an event with no end is no change" do
      assert TimingChange.classify(meeting(@booked_end), timed(@start, nil), nil) == :none
    end
  end

  describe "classify/3 for a meeting whose calendar start was accepted at its first read" do
    @accepted ~U[2030-03-04 15:00:00Z]
    @accepted_end ~U[2030-03-04 16:00:00Z]

    defp accepted_meeting,
      do: %{meeting(@accepted_end) | accepted_calendar_start_time: @accepted}

    test "the event as it was accepted is no move" do
      assert TimingChange.classify(accepted_meeting(), timed(@accepted, @accepted_end), nil) ==
               :accepted
    end

    test "a start moved again is a move" do
      assert TimingChange.classify(
               accepted_meeting(),
               timed(~U[2030-03-04 17:00:00Z], ~U[2030-03-04 18:00:00Z]),
               nil
             ) == :moved
    end

    test "an end changed at the accepted start is a move, not an end to follow" do
      assert TimingChange.classify(
               accepted_meeting(),
               timed(@accepted, ~U[2030-03-04 16:30:00Z]),
               nil
             ) == :moved
    end

    test "an event back at the meeting's own start is in step" do
      assert TimingChange.classify(accepted_meeting(), timed(@start, @booked_end), nil) == :none
    end

    test "an all-day event on the accepted day is no move, on another a move" do
      meeting = %{
        meeting(nil)
        | accepted_calendar_start_time: TimingChange.accepted_start(all_day(~D[2030-03-06]))
      }

      assert TimingChange.classify(meeting, all_day(~D[2030-03-06]), "Etc/UTC") == :accepted
      assert TimingChange.classify(meeting, all_day(~D[2030-03-07]), "Etc/UTC") == :moved
    end
  end

  describe "accepted_start/1" do
    test "is a timed event's start to the second" do
      assert TimingChange.accepted_start(timed(DateTime.add(@start, 5, :microsecond), @later)) ==
               @start
    end
  end

  defp all_day(day),
    do: %{timed(nil, nil) | all_day: true, start_date: day, end_date: Date.add(day, 1)}

  describe "seen_end/1" do
    test "is a timed event's end to the second" do
      assert TimingChange.seen_end(timed(@start, DateTime.add(@later, 5, :microsecond))) == @later
    end

    test "is nil for an all-day event" do
      event = %{
        timed(nil, nil)
        | all_day: true,
          start_date: ~D[2030-03-04],
          end_date: ~D[2030-03-05]
      }

      assert TimingChange.seen_end(event) == nil
    end
  end
end
