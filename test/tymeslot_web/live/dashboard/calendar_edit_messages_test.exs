defmodule TymeslotWeb.Dashboard.CalendarEditMessagesTest do
  @moduledoc "The copy the calendar shows when a change is refused or fails."

  use ExUnit.Case, async: true

  @moduletag :calendar

  alias TymeslotWeb.Dashboard.CalendarEditMessages

  test "each refusal has its level and words" do
    assert {:error, "This calendar is read-only." <> _rest} =
             CalendarEditMessages.refusal({:error, :read_only})

    assert {:warning, "Too many edits. Please wait a moment."} =
             CalendarEditMessages.refusal({:error, :rate_limited, "slow down"})

    assert {:warning, "This is a booking. Reschedule or cancel it from Bookings."} =
             CalendarEditMessages.refusal({:error, :booking})
  end

  test "a failed delete says whether it will be retried" do
    assert CalendarEditMessages.delete_failed_message(%{retry: :queued}, false) ==
             "Delete failed - queued to retry on next sync"

    assert CalendarEditMessages.delete_failed_message(%{reason: :boom, retry: :not_queued}, false) ==
             "Failed to delete event"

    assert CalendarEditMessages.delete_failed_message(
             %{reason: :not_found, retry: :not_queued},
             false
           ) =~ "moved to another calendar in your account. Please delete it there"

    for reason <- [:unknown_timezone, :another_copy] do
      assert CalendarEditMessages.delete_failed_message(
               %{reason: reason, retry: :not_queued},
               false
             ) == "This event could not be deleted here. Please delete it in your calendar app."
    end

    assert CalendarEditMessages.delete_failed_message(
             %{reason: :unconfirmed, retry: :not_queued},
             false
           ) =~ "couldn't confirm whether this event still exists"

    assert CalendarEditMessages.delete_failed_message(
             %{reason: :package_booked, retry: :not_queued},
             false
           ) ==
             "This date belongs to a package people have booked. Move it, or cancel each booking."

    assert CalendarEditMessages.delete_failed_message(
             %{reason: :package_held, retry: :not_queued},
             false
           ) ==
             "Someone is booking the package this date belongs to right now. Move it, or try again later."
  end

  test "a move the write gates refuse says why, as the refusal does" do
    {_level, seat_lock} = CalendarEditMessages.refusal({:error, :group_booking})
    assert CalendarEditMessages.move_failed_message(:group_booking) == seat_lock
    assert CalendarEditMessages.series_move_failed_message(:group_booking) == seat_lock

    assert CalendarEditMessages.move_failed_message(:read_only) =~ "This calendar is read-only."

    assert CalendarEditMessages.move_failed_message(:boom) ==
             "Could not move the event. It is still on its original calendar."
  end

  test "a series move the new calendar did not confirm says a copy may turn up there" do
    message = CalendarEditMessages.series_move_failed_message({:unconfirmed, :timeout})

    assert message =~ "The new calendar didn't confirm the move"
    assert message =~ "still on its original calendar"
  end

  describe "create_failure_reason/1" do
    test "names Outlook's repeat refusals" do
      assert CalendarEditMessages.create_failure_reason(:rule_not_supported_by_outlook) ==
               "This repeat pattern can't be saved to Outlook."

      assert CalendarEditMessages.create_failure_reason(:day_missing_in_some_months) =~
               "start the series on the 28th or earlier"
    end

    test "asks for another try otherwise" do
      assert CalendarEditMessages.create_failure_reason(:forbidden) == "Please try again."
    end
  end

  describe "video_changed_message/1" do
    test "says the room was created when the event has a link" do
      assert CalendarEditMessages.video_changed_message("https://v.example.com/r") ==
               "Video room created."
    end

    test "says the link was removed when it has none" do
      assert CalendarEditMessages.video_changed_message(nil) == "Video link removed."
    end
  end
end
