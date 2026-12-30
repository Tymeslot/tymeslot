defmodule Tymeslot.MeetingTypes.OptionalNumberTest do
  use ExUnit.Case, async: true

  @moduletag :meeting_types

  alias Tymeslot.MeetingTypes.OptionalNumber

  test "a blank value is no number of its own" do
    for blank <- [nil, "", "  "] do
      assert OptionalNumber.check(:max_bookings_per_day, blank) == {:ok, nil}
      assert OptionalNumber.check(:min_advance_hours, blank) == {:ok, nil}
    end
  end

  test "a whole number in range is taken as typed or stored" do
    assert OptionalNumber.check(:max_bookings_per_week, " 500 ") == {:ok, 500}
    assert OptionalNumber.check(:max_bookings_per_week, 12) == {:ok, 12}
    assert OptionalNumber.check(:buffer_after_minutes, "0") == {:ok, 0}
  end

  test "a value that is not a whole number is refused, not read as blank" do
    for typed <- ["2.5", "1e2", "abc", "5 hours"] do
      assert {:error, {"must be a whole number", _opts}} =
               OptionalNumber.check(:advance_booking_days, typed)
    end
  end

  test "each field is held to its own range" do
    assert {:error, {_message, opts}} = OptionalNumber.check(:max_bookings_per_month, "0")
    assert opts[:number] == 1

    assert {:error, {_message, opts}} = OptionalNumber.check(:max_bookings_per_month, "501")
    assert opts[:number] == 500

    assert {:error, {_message, opts}} = OptionalNumber.check(:buffer_before_minutes, "121")
    assert opts[:number] == 120

    assert {:ok, 121} = OptionalNumber.check(:min_advance_hours, "121")
  end
end
