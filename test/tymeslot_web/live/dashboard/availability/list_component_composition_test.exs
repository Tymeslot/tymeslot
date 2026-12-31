defmodule TymeslotWeb.Live.Dashboard.Availability.ListComponentCompositionTest do
  @moduledoc """
  Composition tests for the availability editor's `add_break` pipeline
  — the LiveComponent → `AvailabilityInputValidation.validate_break_input/2`
  → `AvailabilityActions.add_break/4` seam.

  The validation rules themselves are covered in
  `tymeslot/availability/input_validation_test.exs`, and the happy paths in
  `tymeslot_web/live/dashboard/availability_live_test.exs`.

  A client bypass that submits `add_break` with start ≥ end must surface a
  form error and not persist a nonsensical break window: the UI uses
  dropdowns, but nothing enforces start < end client-side.

  The time dropdowns offer the whole day regardless of the day's working
  hours, so the rejections raised by `Tymeslot.Availability.Breaks` (outside
  work hours, overlapping an existing break) are reachable from the real UI.
  They arrive as an `%Ecto.Changeset{}`, and the organiser must be told what
  was wrong.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :availability
  @moduletag :live

  import Phoenix.LiveViewTest
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Availability.AvailabilityBreakSchema
  alias Tymeslot.Availability.WeeklySchedule
  alias Tymeslot.Repo

  setup :setup_dashboard_user

  setup %{user: user, profile: profile} = ctx do
    # Ensure the profile's default schedule has a full weekly pattern;
    # list_component reads it via `weekly_schedule` assigns.
    schedule = insert(:availability_schedule, profile: profile, is_default: true)

    Enum.each(1..7, fn day_of_week ->
      insert(:weekly_availability,
        schedule: schedule,
        day_of_week: day_of_week,
        is_available: day_of_week <= 5,
        start_time: ~T[09:00:00],
        end_time: ~T[17:00:00]
      )
    end)

    Map.merge(ctx, %{user: user, profile: profile, schedule: schedule})
  end

  defp breaks_for_day(day_id),
    do: Repo.all_by(AvailabilityBreakSchema, weekly_availability_id: day_id)

  describe "add_break — end-before-start bypass" do
    @tag :capture_log
    test "start time after end time is rejected and no break row is created",
         %{conn: conn, schedule: schedule} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")

      view
      |> element("button[phx-click='show_add_break_form'][phx-value-day='1']")
      |> render_click()

      # Client-bypass: UI dropdowns do not enforce start < end, so
      # the server-side validation must reject.
      view
      |> form("form[phx-submit='add_break']", %{"day" => "1", "label" => "Impossible Break"})
      |> render_submit(%{"start" => "14:00", "end" => "13:00"})

      html = render(view)
      refute html =~ "Break added"
      refute html =~ "Impossible Break"
      assert html =~ "End time must be after start time"

      day = WeeklySchedule.get_day_availability(schedule.id, 1)
      assert breaks_for_day(day.id) == []
    end
  end

  describe "add_break — oversized label" do
    @tag :capture_log
    test "label exceeding 50 characters is rejected and no break row is created",
         %{conn: conn, schedule: schedule} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")

      view
      |> element("button[phx-click='show_add_break_form'][phx-value-day='1']")
      |> render_click()

      # The free-text label field is the only surface where an
      # oversized value can reach the server from the real UI.
      oversized_label = String.duplicate("a", 51)

      view
      |> form("form[phx-submit='add_break']", %{"day" => "1", "label" => oversized_label})
      |> render_submit(%{"start" => "12:00", "end" => "13:00"})

      html = render(view)
      refute html =~ "Break added"
      refute html =~ oversized_label
      assert html =~ "Break label must be 50 characters or less"

      day = WeeklySchedule.get_day_availability(schedule.id, 1)
      assert breaks_for_day(day.id) == []
    end
  end

  describe "add_break — outside the day's working hours" do
    test "the pickers only offer times inside the day's hours", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")

      view
      |> element("button[phx-click='show_add_break_form'][phx-value-day='1']")
      |> render_click()

      # Scoped to the break form: the row's own hour selects still offer the
      # whole clock, since those are what set the day's hours in the first place.
      html = view |> element("#add-break-form-1") |> render()

      # Monday runs 09:00–17:00, so the only way to pick an out-of-hours break
      # would be an option outside that window; there is none to pick.
      refute html =~ ~s(<option value="07:00")
      refute html =~ ~s(<option value="18:00")
      assert html =~ ~s(<option value="09:15")
      assert html =~ ~s(<option value="16:45")
    end

    @tag :capture_log
    test "an out-of-hours break is still reported, not crashed on, if one arrives",
         %{conn: conn, schedule: schedule} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")

      view
      |> element("button[phx-click='show_add_break_form'][phx-value-day='1']")
      |> render_click()

      # Sent past the form, because the form no longer offers these times. The
      # server-side guard is what stops a hand-made event, so it stays covered.
      view
      |> with_target("#availability-list")
      |> render_submit("add_break", %{
        "day" => "1",
        "start" => "07:00",
        "end" => "08:00",
        "label" => "Early Break"
      })

      html = render(view)
      refute html =~ "Break added"
      assert html =~ "Break must start within this day&#39;s working hours"

      day = WeeklySchedule.get_day_availability(schedule.id, 1)
      assert breaks_for_day(day.id) == []
    end
  end

  describe "add_break — overlapping an existing break" do
    @tag :capture_log
    test "the clash is flashed and no second break is created",
         %{conn: conn, schedule: schedule} do
      day = WeeklySchedule.get_day_availability(schedule.id, 1)

      insert(:availability_break,
        weekly_availability: day,
        start_time: ~T[12:00:00],
        end_time: ~T[13:00:00],
        label: "Lunch"
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")

      view
      |> element("button[phx-click='show_add_break_form'][phx-value-day='1']")
      |> render_click()

      view
      |> form("form[phx-submit='add_break']", %{"day" => "1", "label" => "Second Lunch"})
      |> render_submit(%{"start" => "12:30", "end" => "13:30"})

      html = render(view)
      refute html =~ "Break added"
      assert html =~ "This break overlaps an existing break"

      assert [%{label: "Lunch"}] = breaks_for_day(day.id)
    end
  end

  describe "day names" do
    # The day labels and the messages naming a day come from the locale, not
    # an English lookup.
    test "are shown in the host's language", %{conn: conn, user: user} do
      user |> Changeset.change(locale: "de") |> Repo.update!()

      {:ok, view, html} = live(conn, ~p"/dashboard/availability")
      assert html =~ "Montag"
      refute html =~ "Monday"

      view
      |> element("button[phx-click='toggle_day_available'][phx-value-day='1']")
      |> render_click()

      assert render(view) =~ "Verfügbarkeit für Montag aktualisiert"
    end
  end

  describe "a break that falls outside its day's hours" do
    test "narrowing the hours past it is refused with the break named",
         %{conn: conn, schedule: schedule} do
      day = WeeklySchedule.get_day_availability(schedule.id, 1)

      insert(:availability_break,
        weekly_availability: day,
        start_time: ~T[16:00:00],
        end_time: ~T[16:30:00]
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")

      view
      |> with_target("#availability-list")
      |> render_change("update_day_hours", %{"day" => "1", "start" => "09:00", "end" => "12:00"})

      assert view
             |> element("#day-hours-errors-1")
             |> render() =~
               "The 4:00 PM - 4:30 PM break no longer fits these hours. Move or delete it first."

      assert %{end_time: ~T[17:00:00]} = WeeklySchedule.get_day_availability(schedule.id, 1)
    end

    test "copying a day with one is stopped with the day and break named",
         %{conn: conn, schedule: schedule} do
      day = WeeklySchedule.get_day_availability(schedule.id, 1)

      insert(:availability_break,
        weekly_availability: day,
        start_time: ~T[18:00:00],
        end_time: ~T[18:30:00]
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")

      view
      |> with_target("#availability-list")
      |> render_click("copy_to_days", %{"from_day" => "1", "to_days" => "6"})

      assert view
             |> element("#app-flash-group-error")
             |> render() =~
               "The 6:00 PM - 6:30 PM break on Monday falls outside that day&#39;s hours."

      assert %{is_available: false} = WeeklySchedule.get_day_availability(schedule.id, 6)
    end
  end
end
