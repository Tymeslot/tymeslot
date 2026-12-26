defmodule TymeslotWeb.Themes.Shared.ChosenLengthTest do
  use ExUnit.Case, async: true

  @moduletag :scheduling
  @moduletag :themes

  alias TymeslotWeb.Themes.Shared.ChosenLength

  @several %{duration_minutes: 30, extra_lengths_minutes: [60, 15]}

  @dated %{duration_minutes: 90, fixed_dates: true, max_participants: 5}

  # A date as the page lists it, `minutes` long.
  defp date(day, time, minutes) do
    starts_at = DateTime.new!(day, time, "Etc/UTC")

    %{
      date: Date.to_iso8601(day),
      time: Calendar.strftime(starts_at, "%I:%M %p"),
      starts_at: starts_at,
      ends_at: DateTime.add(starts_at, minutes, :minute)
    }
  end

  # A half-hour date and a four-hour one on the same day, and one of the
  # type's own length the day after.
  defp page(extra \\ %{}) do
    Map.merge(
      %{
        meeting_type: @dated,
        planned_sessions: %{
          entries: [
            date(~D[2027-01-05], ~T[09:00:00], 30),
            date(~D[2027-01-05], ~T[14:00:00], 240),
            date(~D[2027-01-06], ~T[09:00:00], 90)
          ]
        }
      },
      extra
    )
  end

  describe "lengths/1" do
    test "is the length chosen of a type without dates" do
      assert ChosenLength.lengths(%{meeting_type: @several, chosen_length_minutes: 60}) == [60]
      assert ChosenLength.lengths(%{meeting_type: @several}) == [30]
      assert ChosenLength.lengths(%{duration: "30-minutes"}) == []
    end

    test "narrows from every date to the one picked" do
      assert ChosenLength.lengths(page()) == [30, 90, 240]
      assert ChosenLength.lengths(page(%{selected_date: "2027-01-05"})) == [30, 240]

      assert ChosenLength.lengths(page(%{selected_date: "2027-01-05", selected_time: "02:00 PM"})) ==
               [240]
    end

    test "covers every date of a series being chosen, then booked" do
      starts = [~U[2027-01-05 09:00:00Z], ~U[2027-01-06 09:00:00Z]]
      picked = %{selected_date: "2027-01-05", selected_time: "09:00 AM"}
      choosing = page(Map.put(picked, :series_choice, %{mode: :flexible, starts: starts}))

      assert ChosenLength.lengths(choosing) == [30, 90]

      booked = [%{start_time: hd(starts), end_time: ~U[2027-01-05 09:30:00Z]}]
      assert ChosenLength.lengths(Map.put(choosing, :series_meetings, booked)) == [30]
    end

    test "leaves a package's dates out, each shown with its own times" do
      assigns = put_in(page(), [:planned_sessions, :package], %{})
      assert ChosenLength.lengths(assigns) == [90]
    end
  end

  describe "slot_minutes/1" do
    test "is the picked date's own length, whatever the type's" do
      picked = page(%{selected_date: "2027-01-05", selected_time: "02:00 PM"})
      assert ChosenLength.slot_minutes(picked) == 240
    end

    test "is the length being booked where no date is picked, and nil without a type" do
      assert ChosenLength.slot_minutes(page()) == 90
      assert ChosenLength.slot_minutes(%{meeting_type: @several, chosen_length_minutes: 60}) == 60
      assert ChosenLength.slot_minutes(%{meeting_type: nil}) == nil
    end
  end

  describe "what a submission says its booker was shown" do
    test "shown_end/1 is the end of the date picked, nil where the page lists none" do
      picked = %{selected_date: "2027-01-05", selected_time: "02:00 PM"}

      assert ChosenLength.shown_end(page(picked)) == ~U[2027-01-05 18:00:00Z]
      assert ChosenLength.shown_end(page()) == nil
      assert ChosenLength.shown_end(Map.put(picked, :meeting_type, @several)) == nil
    end

    test "shown_ends/2 follows the order asked for, nil for a date not listed" do
      starts = [~U[2027-01-06 09:00:00Z], ~U[2027-01-07 09:00:00Z], ~U[2027-01-05 09:00:00Z]]

      assert ChosenLength.shown_ends(page(), starts) ==
               [~U[2027-01-06 10:30:00Z], nil, ~U[2027-01-05 09:30:00Z]]
    end
  end

  describe "meeting_type/1" do
    test "takes the type at the length chosen, which the calendar grids read" do
      assigns = %{meeting_type: @several, chosen_length_minutes: 60}

      assert ChosenLength.meeting_type(assigns).duration_minutes == 60
    end

    test "a reschedule's booked length wins over a choice" do
      assigns = %{
        meeting_type: @several,
        chosen_length_minutes: 15,
        reschedule_context: %{meeting: %{duration: 60}}
      }

      assert ChosenLength.meeting_type(assigns).duration_minutes == 60
    end

    test "a length the type does not offer leaves its primary one" do
      assigns = %{meeting_type: @several, chosen_length_minutes: 45}

      assert ChosenLength.meeting_type(assigns).duration_minutes == 30
    end

    test "without a type there is none" do
      assert ChosenLength.meeting_type(%{chosen_length_minutes: 60}) == nil
    end
  end
end
