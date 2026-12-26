defmodule TymeslotWeb.Helpers.MeetingTimeFormatTest do
  use ExUnit.Case, async: true

  @moduletag :meetings
  @moduletag :unit

  alias TymeslotWeb.Helpers.MeetingTimeFormat

  @evening %{start_time: ~U[2027-01-12 17:00:00Z], end_time: ~U[2027-01-12 19:00:00Z]}

  setup do
    Gettext.put_locale(TymeslotWeb.Gettext, "en")
    :ok
  end

  test "states the start and the end in the reader's timezone" do
    assert MeetingTimeFormat.format_when(@evening, "Europe/Berlin") ==
             "Tuesday, 12 January 2027 · 06:00 PM – 08:00 PM (Europe/Berlin)"
  end

  test "dates an end that falls on the next day there" do
    assert MeetingTimeFormat.format_when(@evening, "Asia/Dhaka") ==
             "Tuesday, 12 January 2027 · 11:00 PM – Wednesday, 13 January 2027 · 01:00 AM (Asia/Dhaka)"
  end

  test "falls back to UTC for a timezone it cannot resolve" do
    assert MeetingTimeFormat.format_when(@evening, "Nowhere/Land") ==
             "Tuesday, 12 January 2027 · 05:00 PM – 07:00 PM (UTC)"
  end
end
