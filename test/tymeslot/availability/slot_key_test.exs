defmodule Tymeslot.Availability.SlotKeyTest do
  use ExUnit.Case, async: true

  @moduletag :availability
  @moduletag :unit

  alias Tymeslot.Availability.SlotKey

  # Where each zone's clocks go back: the repeated time, the key of its
  # second occurrence and the two instants.
  @repeated [
    {"Australia/Sydney", ~D[2027-04-04], "2:30 AM", "2:30 AM +10:00", ~U[2027-04-03 15:30:00Z],
     ~U[2027-04-03 16:30:00Z]},
    {"Europe/London", ~D[2027-10-31], "1:00 AM", "1:00 AM +00:00", ~U[2027-10-31 00:00:00Z],
     ~U[2027-10-31 01:00:00Z]},
    {"America/New_York", ~D[2027-11-07], "1:45 AM", "1:45 AM -05:00", ~U[2027-11-07 05:45:00Z],
     ~U[2027-11-07 06:45:00Z]},
    # Half an hour repeated, at a half-hour offset.
    {"Australia/Lord_Howe", ~D[2027-04-04], "1:45 AM", "1:45 AM +10:30", ~U[2027-04-03 14:45:00Z],
     ~U[2027-04-03 15:15:00Z]}
  ]

  for {zone, date, first_key, second_key, first, second} <- @repeated do
    test "the two occurrences of a repeated time in #{zone} have keys of their own" do
      first = DateTime.shift_zone!(unquote(Macro.escape(first)), unquote(zone))
      second = DateTime.shift_zone!(unquote(Macro.escape(second)), unquote(zone))

      assert SlotKey.format(first) == unquote(first_key)
      assert SlotKey.format(second) == unquote(second_key)

      date = unquote(Macro.escape(date))
      assert SlotKey.resolve(date, unquote(first_key), unquote(zone)) == {:ok, first}
      assert SlotKey.resolve(date, unquote(second_key), unquote(zone)) == {:ok, second}
    end
  end

  test "any other time is its plain label" do
    start = DateTime.new!(~D[2027-04-04], ~T[14:30:00], "Australia/Sydney")

    assert SlotKey.format(start) == "2:30 PM"
    assert SlotKey.resolve(~D[2027-04-04], "2:30 PM", "Australia/Sydney") == {:ok, start}
    assert SlotKey.resolve(~D[2027-04-04], "14:30", "Australia/Sydney") == {:ok, start}
  end

  test "an offset that names no repeated time there resolves to nothing" do
    assert {:error, :invalid_time} =
             SlotKey.resolve(~D[2027-04-05], "2:30 AM +10:00", "Australia/Sydney")

    assert {:error, :invalid_time} =
             SlotKey.resolve(~D[2027-04-04], "2:30 AM +09:00", "Australia/Sydney")
  end

  test "a time in the hour the clocks skip names nothing" do
    assert SlotKey.resolve(~D[2027-10-03], "2:30 AM", "Australia/Sydney") ==
             {:error, :invalid_time}

    assert SlotKey.resolve(~D[2027-03-28], "1:30 AM", "Europe/London") ==
             {:error, :invalid_time}

    assert {:ok, %DateTime{hour: 3, minute: 0}} =
             SlotKey.resolve(~D[2027-10-03], "3:00 AM", "Australia/Sydney")
  end

  test "text that is no time is refused" do
    for text <- ["", "soon", "soon +10:00", "25:00 AM", "2:30 AM +1000"] do
      assert {:error, _reason} = SlotKey.resolve(~D[2027-04-04], text, "Australia/Sydney")
    end
  end
end
