defmodule Tymeslot.Availability.AuditTest do
  use Tymeslot.DataCase, async: true

  @moduletag :availability

  import ExUnit.CaptureIO
  import Mox

  alias Tymeslot.Availability
  alias Tymeslot.Availability.Audit
  alias Tymeslot.CalendarMock

  setup :verify_on_exit!

  setup do
    stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)
    :ok
  end

  defp setup_bookable_profile(username) do
    user = insert(:user)
    profile = insert(:profile, user: user, username: username, timezone: "Etc/UTC")
    schedule = insert(:availability_schedule, profile: profile, is_default: true)

    Enum.each(1..7, fn day_of_week ->
      insert(:weekly_availability,
        schedule: schedule,
        day_of_week: day_of_week,
        is_available: day_of_week in 1..5,
        start_time: ~T[09:00:00],
        end_time: ~T[17:00:00]
      )
    end)

    profile
  end

  # Pick a Monday far enough in the future that min_advance_hours doesn't
  # eat into it, and within the default 90-day advance booking window.
  defp future_monday do
    today = Date.utc_today()
    offset = rem(8 - Date.day_of_week(today), 7)
    offset = if offset == 0, do: 7, else: offset
    Date.add(today, offset)
  end

  # The host's calendar takes a whole-day event on `date` just after the month
  # view has read it, which throws the cached read away, so the day's times are
  # worked out from the calendar with that event in it.
  defp stub_calendar_filling_up_after_first_read(user_id, date) do
    all_day = %{
      uid: "added-meanwhile",
      start_time: DateTime.new!(date, ~T[00:00:00], "Etc/UTC"),
      end_time: DateTime.new!(Date.add(date, 1), ~T[00:00:00], "Etc/UTC")
    }

    expect(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      Availability.changed(user_id)
      {:ok, []}
    end)

    stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      {:ok, [all_day]}
    end)
  end

  describe "run/2" do
    test "returns {:error, :not_found} for an unknown username" do
      assert {:error, :not_found} = Audit.run("nonexistent-#{System.unique_integer()}")
    end

    test "returns {:ok, result} and prints a report for an existing profile" do
      username = "audit-run-#{System.unique_integer([:positive])}"
      profile = setup_bookable_profile(username)
      monday = future_monday()

      output =
        capture_io(fn ->
          assert {:ok, result} =
                   Audit.run(username, start_date: monday, horizon_days: 7)

          assert result.profile_id == profile.id
          assert result.username == username
          assert result.horizon == {monday, Date.add(monday, 7)}
          assert result.checked_days == 8
          assert result.duration_minutes == 30
          assert result.disagreements == []
        end)

      assert output =~ "Availability audit for @#{username}"
      assert output =~ "no disagreements"
    end

    test "suppresses output when print: false" do
      username = "audit-quiet-#{System.unique_integer([:positive])}"
      setup_bookable_profile(username)

      output =
        capture_io(fn ->
          assert {:ok, _result} =
                   Audit.run(username,
                     start_date: future_monday(),
                     horizon_days: 1,
                     print: false
                   )
        end)

      assert output == ""
    end
  end

  describe "audit/2" do
    test "reports zero disagreements for a profile with empty calendar" do
      # The two availability paths now share the same slot enumeration, so
      # the equivalence holds by construction; this is the sanity test that
      # protects the guarantee against future drift.
      profile = setup_bookable_profile("audit-empty-#{System.unique_integer([:positive])}")

      {:ok, result} = Audit.audit(profile, start_date: future_monday(), horizon_days: 14)

      assert result.disagreements == []
      assert result.checked_days == 15
    end

    test "reports and prints the days the month view and the day's times disagree on" do
      username = "audit-changed-#{System.unique_integer([:positive])}"
      profile = setup_bookable_profile(username)
      monday = future_monday()

      stub_calendar_filling_up_after_first_read(profile.user_id, monday)

      report =
        capture_io(fn ->
          assert {:ok, result} = Audit.run(username, start_date: monday, horizon_days: 2)

          assert result.disagreements == [
                   %{
                     date: monday,
                     day_of_week: 1,
                     month_view_says_bookable: true,
                     per_day_has_slots: false,
                     per_day_slot_count: 0
                   }
                 ]
        end)

      assert report =~ "MISMATCH - 1 disagreement(s)"
      assert report =~ "#{monday} (Mon): month says BOOKABLE but per-day has 0 slots"
    end

    test "respects :duration_minutes option" do
      profile = setup_bookable_profile("audit-dur-#{System.unique_integer([:positive])}")

      {:ok, result} =
        Audit.audit(profile, start_date: future_monday(), horizon_days: 1, duration_minutes: 60)

      assert result.duration_minutes == 60
      assert result.disagreements == []
    end

    test "respects :start_date and :horizon_days options" do
      profile = setup_bookable_profile("audit-range-#{System.unique_integer([:positive])}")
      start_date = future_monday()

      {:ok, result} = Audit.audit(profile, start_date: start_date, horizon_days: 5)

      assert result.horizon == {start_date, Date.add(start_date, 5)}
      assert result.checked_days == 6
    end

    test "reports on a profile with no default schedule instead of crashing" do
      # Every profile gains a default schedule on creation and cannot delete it,
      # so this is a database that has lost one. The audit is the tool reached
      # for when availability is behaving oddly, which is exactly the situation
      # such a database produces: it has to survive the state it is diagnosing.
      profile = insert(:profile, username: "audit-nodefault", timezone: "Etc/UTC")

      {:ok, result} = Audit.audit(profile, start_date: future_monday(), horizon_days: 3)

      assert result.schedule_id == nil
      assert result.checked_days == 4
      # The engine's hard-coded fallback hours apply, and both halves of it read
      # the same nil schedule, so they still have to agree with each other.
      assert result.disagreements == []
    end

    test "judges a slot running into the next day against that day's events too" do
      # Monday 22:00 to 02:00 (+1) offers 90-minute starts at 22:00 and 23:30.
      # One event blocks 22:00 on Monday, another blocks 23:30 after midnight,
      # so Monday has nothing left. The per-day read has to fetch Tuesday's
      # events as the month view does, or it calls Monday bookable and the
      # audit reports a disagreement that is not there.
      user = insert(:user)
      profile = insert(:profile, user: user, username: "audit-overnight", timezone: "Etc/UTC")
      schedule = insert(:availability_schedule, profile: profile, is_default: true)

      Enum.each(1..7, fn day_of_week ->
        insert(:weekly_availability,
          schedule: schedule,
          day_of_week: day_of_week,
          is_available: day_of_week == 1,
          start_time: ~T[22:00:00],
          end_time: ~T[02:00:00],
          ends_next_day: true
        )
      end)

      monday = future_monday()

      events =
        for {date, from, to} <- [
              {monday, ~T[22:00:00], ~T[22:30:00]},
              {Date.add(monday, 1), ~T[00:15:00], ~T[00:45:00]}
            ] do
          %{
            uid: "busy-#{date}-#{from}",
            start_time: DateTime.new!(date, from, "Etc/UTC"),
            end_time: DateTime.new!(date, to, "Etc/UTC")
          }
        end

      stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
        {:ok, events}
      end)

      {:ok, result} =
        Audit.audit(profile, start_date: monday, horizon_days: 3, duration_minutes: 90)

      assert result.disagreements == []

      # The same with Monday as the horizon's last day: the month view's own
      # read has to reach past the horizon for Tuesday's event.
      {:ok, ending_monday} =
        Audit.audit(profile,
          start_date: Date.add(monday, -2),
          horizon_days: 2,
          duration_minutes: 90
        )

      assert ending_monday.disagreements == []
    end

    test "reads the host's calendars once for the whole horizon, as the booking page does" do
      profile = setup_bookable_profile("audit-once-#{System.unique_integer([:positive])}")

      expect(CalendarMock, :get_events_for_range_fresh, 1, fn _user_id, _start, _end ->
        {:ok, []}
      end)

      assert {:ok, %{checked_days: 15, disagreements: []}} =
               Audit.audit(profile, start_date: future_monday(), horizon_days: 14)
    end

    test "reports a calendar it cannot read instead of auditing without it" do
      profile = setup_bookable_profile("audit-unread-#{System.unique_integer([:positive])}")

      stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
        {:error, :all_calendars_unavailable}
      end)

      assert Audit.audit(profile, start_date: future_monday(), horizon_days: 3) ==
               {:error, :all_calendars_unavailable}
    end
  end
end
