defmodule Tymeslot.Availability.SubscribedAllDayEventOfferTest do
  @moduledoc """
  An all-day event on a subscribed calendar closes the host's own day on the
  booking page, whatever the date is in UTC.

  From 00:00 UTC a host west of UTC is still on the previous date, so the
  calendar read behind the page has to reach back past today in UTC: one that
  starts there misses that day's all-day event and offers the rest of its
  afternoon. A host east of UTC is already on the next date by then, and is
  the control.

  Read through the real availability path down to the subscription's event
  cache, on a clock frozen five minutes either side of midnight UTC.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :availability
  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.Test.ClockHelpers

  alias Ecto.Changeset
  alias Tymeslot.CalendarMock
  alias Tymeslot.Integrations.Calendar.Runtime.EventFetcher
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  setup do
    TestMocks.setup_all_mocks()
    stub(CalendarMock, :get_events_for_range_fresh, &EventFetcher.get_events_for_range_fresh/3)

    :ok
  end

  # Honolulu (UTC-10) is still on the UTC date either side of its midnight;
  # Tokyo (UTC+9) is on the next one. Etc/GMT+12 (UTC-12) and
  # Pacific/Kiritimati (UTC+14) are the zones furthest west and east. Los
  # Angeles is read on the date the clocks go back, when its offset from UTC
  # changes from -7 to -8 during the day. The time is one the host's day
  # offers at both instants when nothing blocks it. A fixed UTC date is
  # given where the case needs one; the others run on tomorrow's.
  for {timezone, host_day_offset, open_time, fixed_date} <- [
        {"Pacific/Honolulu", 0, "3:00 PM", nil},
        {"Asia/Tokyo", 1, "10:00 AM", nil},
        {"Etc/GMT+12", 0, "3:00 PM", nil},
        {"Pacific/Kiritimati", 1, "4:00 PM", nil},
        {"America/Los_Angeles", 0, "4:30 PM", "2030-11-03"}
      ] do
    describe "a host in #{timezone}#{fixed_date && " on #{fixed_date}"}" do
      setup do
        # The UTC date whose end the clock is frozen around.
        utc_day =
          case unquote(fixed_date) do
            nil -> Date.add(Date.utc_today(), 1)
            iso_date -> Date.from_iso8601!(iso_date)
          end

        %{
          utc_day: utc_day,
          host: host_in(unquote(timezone)),
          host_day: Date.add(utc_day, unquote(host_day_offset))
        }
      end

      for {label, minutes} <- [{"23:55", -5}, {"00:05", 5}] do
        test "at #{label} UTC an all-day event closes the host's day", ctx do
          freeze_around_midnight(ctx.utc_day, unquote(minutes))
          subscribed_all_day_event(ctx.host.user, ctx.host_day)

          assert offered(ctx.host.profile, ctx.host_day, 30) == []
          assert unquote(open_time) in offered(ctx.host.profile, Date.add(ctx.host_day, 1), 30)
        end

        test "at #{label} UTC the host's day is open without one", ctx do
          freeze_around_midnight(ctx.utc_day, unquote(minutes))

          assert unquote(open_time) in offered(ctx.host.profile, ctx.host_day, 30)
        end
      end
    end
  end

  # 09:00 to 17:00 every day, with no minimum notice, so the rest of the day
  # the clock stands in is bookable.
  defp host_in(timezone) do
    host =
      create_bookable_profile(
        timezone: timezone,
        days: Enum.to_list(1..7),
        hours: %{is_available: true, start_time: ~T[09:00:00], end_time: ~T[17:00:00]}
      )

    host.schedule |> Changeset.change(min_advance_hours: 0) |> Repo.update!()
    host
  end

  defp freeze_around_midnight(utc_day, minutes) do
    utc_day
    |> Date.add(1)
    |> DateTime.new!(~T[00:00:00], "Etc/UTC")
    |> DateTime.add(minutes, :minute)
    |> freeze_clock()
  end

  # The event as the subscription's sync caches it: dated in the host's
  # calendar, with no clock time.
  defp subscribed_all_day_event(user, date) do
    feed = insert(:calendar_integration, user: user, provider: "ics_url", is_active: true)

    insert(:provider_calendar_event,
      calendar_integration: feed,
      uid: "away-#{System.unique_integer([:positive])}",
      provider_event_id: nil,
      provider: "ics_url",
      provider_calendar_id: "feed",
      summary: "Away",
      all_day: true,
      start_date: date,
      end_date: Date.add(date, 1),
      start_at: nil,
      end_at: nil,
      transparency: "opaque"
    )
  end
end
