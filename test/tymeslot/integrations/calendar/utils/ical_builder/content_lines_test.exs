defmodule Tymeslot.Integrations.Calendar.ICalBuilder.ContentLinesTest do
  use ExUnit.Case, async: true
  @moduletag :integrations
  @moduletag :calendar

  alias Tymeslot.Integrations.Calendar.ICalBuilder.ContentLines
  alias Tymeslot.Integrations.Calendar.ICalBuilder.Timing

  describe "split_value/1" do
    test "separates at the first colon outside quotes" do
      assert ContentLines.split_value(~s(CONTACT;ALTREP="http://a.example/x":Room: 1)) ==
               {~s(CONTACT;ALTREP="http://a.example/x"), "Room: 1"}
    end

    test "separates a date property at its last colon, quoted or not" do
      for name <- [
            ~s|"(UTC+01:00) Berlin"|,
            ~s|"(UTC+01:00) Berlin|,
            "(UTC+01:00) Berlin"
          ] do
        assert ContentLines.split_value("EXDATE;TZID=#{name}:20260504T100000") ==
                 {"EXDATE;TZID=#{name}", "20260504T100000"}
      end
    end

    test "gives a line without a colon as its name" do
      assert ContentLines.split_value("SUMMARY") == {"SUMMARY", ""}
      assert ContentLines.split_value("DTSTART") == {"DTSTART", ""}
    end
  end

  describe "parameters/1" do
    test "keeps a semicolon inside quotes, and splits at every one when a quote is left open" do
      assert ContentLines.parameters(~s(ATTENDEE;CN="Lovelace; Ada";RSVP=TRUE)) ==
               [~s(CN="Lovelace; Ada"), "RSVP=TRUE"]

      assert ContentLines.parameters(~s(DTSTART;TZID="Europe/Berlin;VALUE=DATE-TIME)) ==
               [~s(TZID="Europe/Berlin), "VALUE=DATE-TIME"]

      assert ContentLines.parameters("SUMMARY") == []
    end
  end

  test "a slot is written in the form of a start whose zone name holds a colon and no quotes" do
    reference = "DTSTART;TZID=(UTC+01:00) Amsterdam, Berlin:20260504T100000"

    assert Timing.line("RECURRENCE-ID", ~U[2026-05-11 08:00:00Z], reference, "Europe/Berlin") ==
             {:ok, "RECURRENCE-ID;TZID=(UTC+01:00) Amsterdam, Berlin:20260511T100000"}
  end
end
