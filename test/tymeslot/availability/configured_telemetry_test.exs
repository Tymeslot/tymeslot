defmodule Tymeslot.Availability.ConfiguredTelemetryTest do
  @moduledoc """
  How hosts set their availability up, reported as telemetry: schedules,
  time off, extra hours, one-day hours and breaks, each only once written.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :availability

  import Tymeslot.AvailabilityTestHelpers

  alias Tymeslot.Availability.AvailabilityActions
  alias Tymeslot.Availability.ExtraAvailability
  alias Tymeslot.Availability.Opening
  alias Tymeslot.Availability.Schedules
  alias Tymeslot.Availability.TimeOff
  alias Tymeslot.Availability.WeeklySchedule
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks

  @configured [:tymeslot, :availability, :configured]

  setup do
    TestMocks.setup_all_mocks()
    TestMocks.stub_no_calendar_events()
    TelemetryCapture.attach([@configured])

    host = create_bookable_profile()
    day = WeeklySchedule.get_day_availability(host.schedule.id, 1)

    Map.merge(host, %{day: day, date: next_bookable_weekday()})
  end

  describe "schedules" do
    test "a new schedule is created", %{profile: profile} do
      assert {:ok, _schedule} = Schedules.create(profile.id, %{name: "Evenings"})

      assert_received {@configured, _ref, %{count: 1}, %{action: :schedule_created}}
      refute_received {@configured, _ref, _measurements, _metadata}
    end

    test "a copy is duplicated, not created", %{schedule: schedule} do
      assert {:ok, _copy} = Schedules.duplicate(schedule)

      assert_received {@configured, _ref, %{count: 1}, %{action: :schedule_duplicated}}
      refute_received {@configured, _ref, _measurements, _metadata}
    end

    test "a schedule refused at the limit is not reported", %{profile: profile} do
      for n <- 1..(Schedules.max_schedules() - 1) do
        assert {:ok, _schedule} = Schedules.create(profile.id, %{name: "Extra #{n}"})
      end

      assert {:error, :schedule_limit_reached} = Schedules.create(profile.id, %{name: "One more"})

      for _created <- 1..(Schedules.max_schedules() - 1) do
        assert_received {@configured, _ref, _measurements, %{action: :schedule_created}}
      end

      refute_received {@configured, _ref, _measurements, _metadata}
    end
  end

  describe "time off" do
    test "a period of time off is added", %{profile: profile, date: date} do
      assert {:ok, _period} = TimeOff.create(profile.id, %{starts_on: date, ends_on: date})

      assert_received {@configured, _ref, %{count: 1}, %{action: :time_off_added}}
    end

    test "a period that ends before it starts is not", %{profile: profile, date: date} do
      assert {:error, _changeset} =
               TimeOff.create(profile.id, %{starts_on: date, ends_on: Date.add(date, -1)})

      refute_received {@configured, _ref, _measurements, _metadata}
    end
  end

  describe "extra hours" do
    test "an extra time is added", %{schedule: schedule, date: date} do
      attrs = %{date: date, start_time: ~T[18:00:00], end_time: ~T[19:00:00]}

      assert {:ok, _extra} = ExtraAvailability.add(schedule, attrs, Date.utc_today())

      assert_received {@configured, _ref, %{count: 1}, %{action: :extra_hours_added}}
    end

    test "a date already gone is not", %{schedule: schedule} do
      attrs = %{
        date: Date.add(Date.utc_today(), -3),
        start_time: ~T[18:00:00],
        end_time: ~T[19:00:00]
      }

      assert {:error, :in_past} = ExtraAvailability.add(schedule, attrs, Date.utc_today())

      refute_received {@configured, _ref, _measurements, _metadata}
    end
  end

  describe "hours for one day" do
    setup %{user: user} do
      %{meeting_type: insert(:meeting_type, user: user, duration_minutes: 30)}
    end

    test "opening a slot just once sets that date's hours", ctx do
      assert {:ok, %{kind: :once}} =
               Opening.open_once(
                 ctx.user.id,
                 ctx.meeting_type.id,
                 DateTime.new!(ctx.date, ~T[18:00:00], "Etc/UTC"),
                 DateTime.new!(ctx.date, ~T[19:00:00], "Etc/UTC")
               )

      assert_received {@configured, _ref, %{count: 1}, %{action: :date_override_set}}
      refute_received {@configured, _ref, _measurements, _metadata}
    end

    test "opening every week changes the weekday, not a date", ctx do
      assert {:ok, %{kind: :weekly}} =
               Opening.open_weekly(
                 ctx.user.id,
                 ctx.meeting_type.id,
                 DateTime.new!(ctx.date, ~T[18:00:00], "Etc/UTC"),
                 DateTime.new!(ctx.date, ~T[19:00:00], "Etc/UTC")
               )

      refute_received {@configured, _ref, _measurements, _metadata}
    end
  end

  describe "breaks" do
    test "a break is added", %{profile: profile, day: day} do
      assert {:ok, _break} =
               AvailabilityActions.add_break(profile.id, day.id, "12:00", "13:00", "Lunch")

      assert_received {@configured, _ref, %{count: 1}, %{action: :break_added}}
    end

    test "a quick break is one break, not two", %{profile: profile, day: day} do
      assert {:ok, _break} = AvailabilityActions.add_quick_break(profile.id, day.id, "12:00", 30)

      assert_received {@configured, _ref, %{count: 1}, %{action: :break_added}}
      refute_received {@configured, _ref, _measurements, _metadata}
    end

    test "a break outside the day's hours is not", %{profile: profile, day: day} do
      assert {:error, _changeset} =
               AvailabilityActions.add_break(profile.id, day.id, "03:00", "04:00", "Night")

      refute_received {@configured, _ref, _measurements, _metadata}
    end
  end
end
