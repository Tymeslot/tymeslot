defmodule TymeslotWeb.Live.Dashboard.Availability.ScheduleSwitcherTest do
  @moduledoc """
  LiveView coverage for the availability page's schedule manager: creating a
  schedule and switching the page onto it, and the guard that keeps the default
  schedule undeletable.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :availability
  @moduletag :live

  import Phoenix.LiveViewTest
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Availability.AvailabilityScheduleSchema
  alias Tymeslot.Availability.Schedules
  alias Tymeslot.Availability.WeeklySchedule
  alias Tymeslot.Repo

  setup :setup_dashboard_user

  setup %{profile: profile} = ctx do
    {:ok, default_schedule} = Schedules.create_default(profile.id)

    Map.put(ctx, :default_schedule, default_schedule)
  end

  describe "duplicating a schedule" do
    setup %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")
      view |> element("[phx-click='toggle_schedule_menu']") |> render_click()

      %{view: view}
    end

    test "says nothing extra when there were no overrides to lose", %{view: view} do
      view |> element("[phx-click='duplicate_schedule']") |> render_click()

      html = render(view)
      assert html =~ "Schedule duplicated"
      refute html =~ "not copied"
    end

    test "warns that date overrides did not come along", %{
      view: view,
      default_schedule: default_schedule
    } do
      # A copy takes the hours, breaks and rules but not the dated exceptions,
      # so a host who blocked a holiday would otherwise find it silently absent.
      insert(:availability_override, schedule: default_schedule, date: ~D[2026-12-24])

      view |> element("[phx-click='duplicate_schedule']") |> render_click()

      assert render(view) =~ "extra available times for specific dates were not copied"
    end
  end

  describe "duplicating a schedule with a break outside its day's hours" do
    test "is stopped with the day and break named, and creates no copy", %{
      conn: conn,
      default_schedule: default_schedule
    } do
      # A break left behind by an hours edit from before narrowing was refused.
      day =
        default_schedule.id
        |> WeeklySchedule.get_weekly_schedule()
        |> Enum.find(&match?(%Time{}, &1.start_time))

      insert(:availability_break,
        weekly_availability: day,
        start_time: ~T[23:00:00],
        end_time: ~T[23:30:00]
      )

      count = Repo.aggregate(AvailabilityScheduleSchema, :count)

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")
      view |> element("[phx-click='toggle_schedule_menu']") |> render_click()
      view |> element("[phx-click='duplicate_schedule']") |> render_click()

      assert view
             |> element("#app-flash-group-error")
             |> render() =~
               "The 11:00 PM - 11:30 PM break on #{weekday(day.day_of_week)} falls outside that day&#39;s hours."

      assert Repo.aggregate(AvailabilityScheduleSchema, :count) == count
    end
  end

  describe "duplicating a schedule whose name is at the length limit" do
    test "copies it twice under distinct names that fit the limit", %{
      conn: conn,
      profile: profile
    } do
      max = AvailabilityScheduleSchema.name_max_length()
      long_name = String.duplicate("a", max)
      {:ok, source} = Schedules.create(profile.id, %{name: long_name})

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability?schedule=#{source.id}")

      # Bounded, so a naming loop fails this test instead of hanging the suite,
      # with room for a machine loaded by parallel test partitions.
      duplicate_source = fn ->
        Task.await(
          Task.async(fn ->
            view |> element("#schedule-tabs-tab-#{source.id}") |> render_click()
            view |> element("[phx-click='toggle_schedule_menu']") |> render_click()
            view |> element("[phx-click='duplicate_schedule']") |> render_click()
          end),
          25_000
        )
      end

      duplicate_source.()
      duplicate_source.()

      assert render(view) =~ "Schedule duplicated"

      copies =
        profile.id
        |> Schedules.list_for_profile()
        |> Enum.map(& &1.name)
        |> Enum.reject(&(&1 in [long_name, "Working hours"]))

      assert MapSet.new(copies) ==
               MapSet.new([
                 String.duplicate("a", max - 7) <> " (copy)",
                 String.duplicate("a", max - 9) <> " (copy) 2"
               ])

      assert length(copies) == 2
    end
  end

  describe "creating a schedule" do
    test "an empty name is refused beside the field, with the form left open", %{
      conn: conn,
      profile: profile
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")
      before_count = length(Schedules.list_for_profile(profile.id))

      view
      |> element("[phx-click='show_schedule_form'][phx-value-mode='create']")
      |> render_click()

      assert has_element?(view, "#schedule-name-form[novalidate]")

      view |> form("#schedule-name-form", %{"name" => ""}) |> render_submit()

      assert has_element?(view, "#schedule-name-input-error")
      assert length(Schedules.list_for_profile(profile.id)) == before_count
    end

    test "creates it and switches the page onto the new schedule", %{
      conn: conn,
      profile: profile
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")

      view
      |> element("[phx-click='show_schedule_form'][phx-value-mode='create']")
      |> render_click()

      view
      |> form("#schedule-name-form", %{"name" => "Consulting hours"})
      |> render_submit()

      html = render(view)
      assert html =~ "Schedule created"
      assert html =~ "Consulting hours"

      created =
        Enum.find(Schedules.list_for_profile(profile.id), &(&1.name == "Consulting hours"))

      refute created.is_default

      # The page follows the new schedule: its tab is the selected one, and the
      # actions only a non-default schedule offers are now available.
      assert has_element?(view, "#schedule-tabs-tab-#{created.id}[aria-selected='true']")

      view |> element("[phx-click='toggle_schedule_menu']") |> render_click()
      assert has_element?(view, "[phx-click='set_default_schedule']")
    end

    test "switching back to the default schedule reselects it", %{
      conn: conn,
      profile: profile,
      default_schedule: default_schedule
    } do
      other = insert(:availability_schedule, profile: profile, name: "Evening hours")

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")

      view |> element("#schedule-tabs-tab-#{other.id}") |> render_click()

      assert has_element?(view, "#schedule-tabs-tab-#{other.id}[aria-selected='true']")

      view |> element("#schedule-tabs-tab-#{default_schedule.id}") |> render_click()

      assert has_element?(view, "#schedule-tabs-tab-#{default_schedule.id}[aria-selected='true']")
    end

    test "reopens the schedule named in the query string", %{
      conn: conn,
      profile: profile
    } do
      other = insert(:availability_schedule, profile: profile, name: "Evening hours")

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability?schedule=#{other.id}")

      assert has_element?(view, "#schedule-tabs-tab-#{other.id}[aria-selected='true']")
    end

    test "falls back to the default when the query string names a stale schedule", %{
      conn: conn,
      default_schedule: default_schedule
    } do
      {:ok, view, _html} = live(conn, ~p"/dashboard/availability?schedule=999999")

      assert has_element?(view, "#schedule-tabs-tab-#{default_schedule.id}[aria-selected='true']")
    end
  end

  describe "renaming a schedule" do
    setup %{conn: conn, profile: profile} do
      other = insert(:availability_schedule, profile: profile, name: "Evening hours")

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability?schedule=#{other.id}")
      view |> element("[phx-click='toggle_schedule_menu']") |> render_click()

      view
      |> element("[phx-click='show_schedule_form'][phx-value-mode='rename']")
      |> render_click()

      %{view: view, other: other}
    end

    test "opens with the current name, then shows and stores the new one", %{
      view: view,
      other: other
    } do
      assert has_element?(view, "#schedule-name-input[value='Evening hours']")

      view |> form("#schedule-name-form", %{"name" => "Late shift"}) |> render_submit()

      assert view |> element("#app-flash-group-info") |> render() =~ "Schedule renamed"
      refute has_element?(view, "#schedule-name-form")

      assert has_element?(
               view,
               "#schedule-tabs-tab-#{other.id}[aria-selected='true']",
               "Late shift"
             )

      assert Repo.reload!(other).name == "Late shift"
    end

    test "a name another schedule holds is refused beside the field, with what was typed kept", %{
      view: view,
      default_schedule: default_schedule,
      other: other
    } do
      view |> form("#schedule-name-form", %{"name" => default_schedule.name}) |> render_submit()

      assert has_element?(view, "#schedule-name-input-error", "already been taken")
      assert has_element?(view, "#schedule-name-input[value='#{default_schedule.name}']")
      assert has_element?(view, "#schedule-tabs-tab-#{other.id}", "Evening hours")
      assert Repo.reload!(other).name == "Evening hours"
    end
  end

  describe "setting the default schedule" do
    test "moves the default to the selected schedule", %{
      conn: conn,
      profile: profile,
      default_schedule: default_schedule
    } do
      other = insert(:availability_schedule, profile: profile, name: "Evening hours")

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability?schedule=#{other.id}")
      view |> element("[phx-click='toggle_schedule_menu']") |> render_click()
      view |> element("[phx-click='set_default_schedule']") |> render_click()

      assert view |> element("#app-flash-group-info") |> render() =~ "Default schedule updated"
      assert Repo.reload!(other).is_default
      refute Repo.reload!(default_schedule).is_default

      # The page stays on the schedule, which no longer offers the action.
      assert has_element?(view, "#schedule-tabs-tab-#{other.id}[aria-selected='true']")
      view |> element("[phx-click='toggle_schedule_menu']") |> render_click()
      assert has_element?(view, "[phx-click='show_schedule_form'][phx-value-mode='rename']")
      refute has_element?(view, "[phx-click='set_default_schedule']")
    end
  end

  describe "the schedule limit" do
    test "stops offering creation once the profile owns the maximum", %{
      conn: conn,
      profile: profile
    } do
      # One default already exists, so this fills the remaining slots.
      for n <- 2..Schedules.max_schedules() do
        insert(:availability_schedule, profile: profile, name: "Schedule #{n}")
      end

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")

      # The button stays put and greys out, so the ceiling is visible rather
      # than inferred from a control that vanished.
      refute has_element?(view, "[phx-click='show_schedule_form'][phx-value-mode='create']")

      assert has_element?(
               view,
               "button[disabled][aria-describedby='schedule-limit-hint']",
               "New schedule"
             )

      assert has_element?(view, "#schedule-limit-hint", "reached the limit")

      # Duplicating would also push past the cap, so the menu drops it too.
      view |> element("[phx-click='toggle_schedule_menu']") |> render_click()
      refute has_element?(view, "[phx-click='duplicate_schedule']")
    end

    test "refuses to create past the maximum", %{profile: profile} do
      for n <- 2..Schedules.max_schedules() do
        insert(:availability_schedule, profile: profile, name: "Schedule #{n}")
      end

      assert {:error, :schedule_limit_reached} =
               Schedules.create(profile.id, %{name: "One too many"})

      assert length(Schedules.list_for_profile(profile.id)) == Schedules.max_schedules()
    end
  end

  describe "the default schedule" do
    test "offers no delete action, while another schedule does", %{
      conn: conn,
      profile: profile
    } do
      other = insert(:availability_schedule, profile: profile, name: "Evening hours")

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")

      view |> element("[phx-click='toggle_schedule_menu']") |> render_click()

      # The default schedule is selected first: neither deleting it nor making
      # it the default again is offered.
      refute has_element?(view, "[phx-click='show_delete_schedule_modal']")
      refute has_element?(view, "[phx-click='set_default_schedule']")

      view |> element("#schedule-tabs-tab-#{other.id}") |> render_click()
      view |> element("[phx-click='toggle_schedule_menu']") |> render_click()

      assert has_element?(view, "[phx-click='show_delete_schedule_modal']")
    end

    test "the management actions stay behind the menu until it is opened", %{
      conn: conn,
      profile: profile
    } do
      insert(:availability_schedule, profile: profile, name: "Evening hours")

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")

      # Closed by default, so the tabs are the loudest thing on the strip.
      refute has_element?(view, "[phx-click='show_schedule_form'][phx-value-mode='rename']")

      view |> element("[phx-click='toggle_schedule_menu']") |> render_click()

      assert has_element?(view, "[phx-click='show_schedule_form'][phx-value-mode='rename']")
    end
  end

  describe "what a schedule applies to" do
    test "names the meeting types booked against the selected schedule", %{
      conn: conn,
      user: user,
      profile: profile
    } do
      other = insert(:availability_schedule, profile: profile, name: "Evening hours")

      insert(:meeting_type,
        user: user,
        name: "Evening Consultation",
        availability_schedule_id: other.id
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability?schedule=#{other.id}")

      assert render(view) =~ "Used by Evening Consultation."
    end

    test "says so when a non-default schedule is used by nothing", %{
      conn: conn,
      profile: profile
    } do
      other = insert(:availability_schedule, profile: profile, name: "Evening hours")

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability?schedule=#{other.id}")

      assert render(view) =~ "No meeting type uses these hours yet"
    end

    test "explains that the default catches everything unassigned", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")

      assert render(view) =~ "Used by every meeting type that has no schedule of its own."
    end

    test "the default still says it catches everything unassigned when named explicitly", %{
      conn: conn,
      user: user,
      profile: profile
    } do
      # Naming the default on a meeting type does not stop it applying to the
      # ones that name nothing, so listing only the explicit user would
      # understate what editing these hours affects.
      default = Schedules.get_default(profile.id)

      insert(:meeting_type,
        user: user,
        name: "Standing Review",
        availability_schedule_id: default.id
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability?schedule=#{default.id}")

      html = render(view)

      assert html =~ "Used by Standing Review, and by every meeting type"
      assert html =~ "that has no schedule of its own."
    end
  end

  describe "deleting a schedule" do
    test "names the meeting types that fall back to the default", %{
      conn: conn,
      user: user,
      profile: profile
    } do
      other = insert(:availability_schedule, profile: profile, name: "Evening hours")

      insert(:meeting_type,
        user: user,
        name: "Evening Consultation",
        availability_schedule_id: other.id
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")

      view |> element("#schedule-tabs-tab-#{other.id}") |> render_click()

      view |> element("[phx-click='toggle_schedule_menu']") |> render_click()
      view |> element("[phx-click='show_delete_schedule_modal']") |> render_click()

      html = render(view)
      assert html =~ "Evening Consultation"

      view |> element("#delete-schedule-modal button", "Delete Schedule") |> render_click()

      assert render(view) =~ "Schedule deleted"
      refute Enum.any?(Schedules.list_for_profile(profile.id), &(&1.id == other.id))
    end

    test "cancelling the confirmation keeps the schedule", %{
      conn: conn,
      profile: profile
    } do
      other = insert(:availability_schedule, profile: profile, name: "Evening hours")

      {:ok, view, _html} = live(conn, ~p"/dashboard/availability")

      view |> element("#schedule-tabs-tab-#{other.id}") |> render_click()
      view |> element("[phx-click='toggle_schedule_menu']") |> render_click()
      view |> element("[phx-click='show_delete_schedule_modal']") |> render_click()

      assert has_element?(view, "#delete-schedule-modal[style*='display: flex']")

      view |> element("#delete-schedule-modal button", "Cancel") |> render_click()

      refute has_element?(view, "#delete-schedule-modal[style*='display: flex']")
      assert has_element?(view, "#delete-schedule-modal[style*='display: none']")
      assert Enum.any?(Schedules.list_for_profile(profile.id), &(&1.id == other.id))
      assert has_element?(view, "#schedule-tabs-tab-#{other.id}")
      refute render(view) =~ "Schedule deleted"
    end
  end

  describe "a page left behind by a change made in another tab" do
    setup %{conn: conn, profile: profile} do
      other = insert(:availability_schedule, profile: profile, name: "Evening hours")
      {:ok, view, _html} = live(conn, ~p"/dashboard/availability?schedule=#{other.id}")
      view |> element("[phx-click='toggle_schedule_menu']") |> render_click()

      %{view: view, other: other}
    end

    test "refuses to delete a schedule that has become the default, and shows it as such", %{
      view: view,
      profile: profile,
      other: other
    } do
      view |> element("[phx-click='show_delete_schedule_modal']") |> render_click()
      {:ok, _promoted} = Schedules.set_default(other)

      view |> element("#delete-schedule-modal button", "Delete Schedule") |> render_click()

      assert view |> element("#app-flash-group-error") |> render() =~
               "Your default schedule cannot be deleted."

      assert Schedules.get_default(profile.id).id == other.id
      assert has_element?(view, "#delete-schedule-modal[style*='display: none']")
      assert has_element?(view, "#schedule-tabs-tab-#{other.id}[aria-selected='true']")

      # The reloaded copy knows it is the default, so deleting is not offered.
      view |> element("[phx-click='toggle_schedule_menu']") |> render_click()
      assert has_element?(view, "[phx-click='show_schedule_form'][phx-value-mode='rename']")
      refute has_element?(view, "[phx-click='show_delete_schedule_modal']")
    end

    test "refuses to make a deleted schedule the default, and drops it from the page", %{
      view: view,
      profile: profile,
      default_schedule: default_schedule,
      other: other
    } do
      {:ok, _deleted} = Schedules.delete(other)

      view |> element("[phx-click='set_default_schedule']") |> render_click()

      assert view |> element("#app-flash-group-error") |> render() =~
               "This item no longer exists."

      refute render(view) =~ "Default schedule updated"
      assert Schedules.get_default(profile.id).id == default_schedule.id
      refute has_element?(view, "#schedule-tabs-tab-#{other.id}")
      assert has_element?(view, "#schedule-tabs-tab-#{default_schedule.id}[aria-selected='true']")
    end

    test "drops a schedule already deleted when its deletion is confirmed", %{
      view: view,
      default_schedule: default_schedule,
      other: other
    } do
      view |> element("[phx-click='show_delete_schedule_modal']") |> render_click()
      {:ok, _deleted} = Schedules.delete(other)

      view |> element("#delete-schedule-modal button", "Delete Schedule") |> render_click()

      assert view |> element("#app-flash-group-error") |> render() =~
               "This item no longer exists."

      refute has_element?(view, "#schedule-tabs-tab-#{other.id}")
      assert has_element?(view, "#schedule-tabs-tab-#{default_schedule.id}[aria-selected='true']")
    end
  end

  defp weekday(n),
    do: Enum.at(~w(Monday Tuesday Wednesday Thursday Friday Saturday Sunday), n - 1)
end
