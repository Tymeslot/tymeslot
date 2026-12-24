defmodule TymeslotWeb.Dashboard.MeetingTypeFormPackageTest do
  @moduledoc """
  Selling a group type's fixed dates as one package from the meeting type
  editor: the choice between booking each date on its own and all of them
  together, planning the dates with their lengths, and what is locked once
  someone has booked, in the markup and against a forged event.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :meeting_types
  @moduletag :live

  import Phoenix.LiveViewTest
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory, only: [insert: 2]
  import Tymeslot.PackageTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.AppEnv
  alias Tymeslot.BookingSeries
  alias Tymeslot.Features.DefaultAccessChecker
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  defmodule DenyRecurringChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour
    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :recurring_bookings_allowed), do: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: :ok
  end

  @locked "People have booked this package, so dates can't be added or removed. You can still move a date."

  @unconfirmable "Meeting types that ask invitees to confirm their email cannot be booked as one package."

  setup :setup_dashboard_user

  setup %{profile: profile} do
    TestMocks.setup_all_mocks()
    profile |> Changeset.change(timezone: "Etc/UTC") |> Repo.update!()
    :ok
  end

  defp reload(type), do: MeetingTypes.get_meeting_type(type.id, type.user_id)

  defp choose(view, choice),
    do: view |> element("[data-testid='dates-booked-#{choice}']") |> render_click()

  defp chosen?(view, choice),
    do: has_element?(view, "[data-testid='dates-booked-#{choice}'][aria-pressed='true']")

  defp forge(view, event, params),
    do: view |> with_target("[id^='meeting-type-form-wrapper-']") |> render_click(event, params)

  defp plan_input(view, fields) do
    view
    |> with_target("[id^='meeting-type-form-wrapper-']")
    |> render_change("update_session_input", %{"session" => fields})
  end

  defp rename(view, name) do
    view
    |> element("input[name='meeting_type[name]']")
    |> render_change(%{"meeting_type" => %{"name" => name}})
  end

  # As another tab of the same host would.
  defp confirm_emails!(type),
    do: type |> Changeset.change(requires_email_verification: true) |> Repo.update!()

  defp deny_recurring_bookings do
    assigns = AppEnv.get_env(:tymeslot, :feature_assigns, [])

    with_scoped_config(:tymeslot,
      feature_access_checker: DenyRecurringChecker,
      feature_assigns: Keyword.put(assigns, :recurring_bookings_allowed, false),
      feature_placeholder_components: nil
    )
  end

  defp booked_package(user) do
    type = package_type(%{user: user})
    starts = [at(5), at(12)]
    dates = Enum.map(starts, &plan!(type, &1))
    {:ok, %{series: series}} = book_package(type, starts)
    %{type: type, dates: dates, series: series}
  end

  describe "choosing how the dates are booked" do
    test "the package is saved, survives a reload and hides the series section",
         %{conn: conn, user: user} do
      type = package_type(%{user: user}, series_mode: nil)
      view = edit_meeting_type(conn, type)

      assert has_element?(view, "[role='group']", "How do people book these dates?")
      assert chosen?(view, "each")
      assert has_element?(view, "[data-testid='series-section']")

      choose(view, "package")

      assert reload(type).series_mode == :package
      assert chosen?(view, "package")
      refute chosen?(view, "each")
      refute has_element?(view, "[data-testid='series-section']")
      refute has_element?(view, "[data-testid='series-locked']")

      reopened = edit_meeting_type(conn, type)
      assert chosen?(reopened, "package")

      # An unrelated change saves the whole form, and keeps the package.
      reopened
      |> element("input[name='meeting_type[name]']")
      |> render_change(%{"meeting_type" => %{"name" => "Wheel throwing"}})

      assert %{name: "Wheel throwing", series_mode: :package} = reload(type)

      choose(reopened, "each")
      assert reload(type).series_mode == nil
    end

    test "is not offered without group bookings and fixed dates", %{conn: conn, user: user} do
      one_to_one = package_type(%{user: user}, series_mode: nil, max_participants: 1)
      view = edit_meeting_type(conn, one_to_one)

      refute has_element?(view, "[data-testid='dates-booked-package']")

      forge(view, "choose_dates_booked", %{"choice" => "package"})
      assert reload(one_to_one).series_mode == nil
    end

    test "replaces a series of picked sessions", %{conn: conn, user: user} do
      type =
        package_type(%{user: user},
          series_mode: :flexible,
          series_min_occurrences: 2,
          series_max_occurrences: 5
        )

      view = edit_meeting_type(conn, type)
      assert chosen?(view, "each")

      # Already how the dates are booked, so the series is left alone.
      choose(view, "each")
      assert %{series_mode: :flexible, series_max_occurrences: 5} = reload(type)

      choose(view, "package")
      assert %{series_mode: :package, series_max_occurrences: nil} = reload(type)
    end

    test "needs no access to recurring bookings", %{conn: conn, user: user} do
      type = package_type(%{user: user}, series_mode: nil)
      deny_recurring_bookings()
      view = edit_meeting_type(conn, type)
      assert has_element?(view, "[data-testid='series-locked']")

      choose(view, "package")

      assert reload(type).series_mode == :package
      refute has_element?(view, "[data-testid='series-locked']")
      refute has_element?(view, "[data-testid='series-paused']")
    end

    test "a type that asks for email confirmation says why it cannot be a package",
         %{conn: conn, user: user} do
      type = package_type(%{user: user}, series_mode: nil, requires_email_verification: true)
      view = edit_meeting_type(conn, type)

      assert has_element?(view, "[data-testid='dates-booked-package'][disabled]")

      assert has_element?(
               view,
               "[data-testid='dates-booked-package-reason']",
               "Meeting types that ask invitees to confirm their email cannot be booked as one package."
             )

      forge(view, "choose_dates_booked", %{"choice" => "package"})
      assert reload(type).series_mode == nil
    end

    test "is disabled with the reason once someone has booked a date",
         %{conn: conn, user: user} do
      %{type: package} = booked_package(user)
      view = edit_meeting_type(conn, package)

      assert has_element?(view, "[data-testid='dates-booked-each'][disabled]")
      assert has_element?(view, "[data-testid='dates-booked-package'][disabled]")

      assert has_element?(
               view,
               "[data-testid='dates-booked-reason']",
               "People have booked these dates, so how they are booked can't be changed."
             )

      forge(view, "choose_dates_booked", %{"choice" => "each"})
      assert reload(package).series_mode == :package
      assert chosen?(view, "package")
    end

    test "a booking made after the page rendered is not overridden", %{conn: conn, user: user} do
      type = package_type(%{user: user})
      starts = [at(5), at(12)]
      Enum.each(starts, &plan!(type, &1))
      view = edit_meeting_type(conn, type)

      {:ok, _booked} = book_package(type, starts)
      choose(view, "each")

      assert reload(type).series_mode == :package
      assert chosen?(view, "package")
      assert has_element?(view, "[data-testid='dates-booked-each'][disabled]")
      assert has_element?(view, "[data-testid='dates-booked-reason']")

      # Nothing was tried and lost, so the form reports no failed save and
      # gives the reason once.
      assert has_element?(view, "[aria-live='polite']", "All changes saved")
      refute has_element?(view, "[role='alert']", "People are booked on these dates")
    end

    test "a forged series change leaves the package alone", %{conn: conn, user: user} do
      type = package_type(%{user: user})
      view = edit_meeting_type(conn, type)

      forge(view, "update_series", %{"series_action" => "toggle"})
      forge(view, "update_series", %{"series_action" => "mode", "mode" => "flexible"})

      assert reload(type).series_mode == :package
      assert chosen?(view, "package")
    end

    for {setting, event} <- [
          {"fixed dates", "toggle_fixed_dates"},
          {"group bookings", "toggle_group_bookings"}
        ] do
      test "turning #{setting} off on a package without dates ends the package",
           %{conn: conn, user: user} do
        type = package_type(%{user: user})
        view = edit_meeting_type(conn, type)

        view |> element("input[phx-click='#{unquote(event)}']") |> render_click()

        assert %{series_mode: nil} = stored = reload(type)
        refute stored.fixed_dates and stored.max_participants > 1
        assert has_element?(view, "[aria-live='polite']", "All changes saved")
        refute has_element?(view, "[data-testid='dates-booked-package']")
      end
    end
  end

  # Refused although the page on screen offered it: another tab, or a booking,
  # changed what the change depends on.
  describe "a change refused as it is saved" do
    for {setting, event} <- [
          {"fixed dates", "toggle_fixed_dates"},
          {"group bookings", "toggle_group_bookings"}
        ] do
      test "turning #{setting} off leaves the package as it is stored",
           %{conn: conn, user: user} do
        type = package_type(%{user: user})
        view = edit_meeting_type(conn, type)
        Enum.each([at(5), at(12)], &plan!(type, &1))

        view |> element("input[phx-click='#{unquote(event)}']") |> render_click()

        assert chosen?(view, "package")
        assert has_element?(view, "input[phx-click='#{unquote(event)}'][checked][disabled]")

        assert has_element?(
                 view,
                 "[data-testid='fixed-dates-section'] .form-error",
                 "cancel the planned dates before turning fixed dates off"
               )

        rename(view, "Wheel throwing")

        assert %{
                 name: "Wheel throwing",
                 series_mode: :package,
                 fixed_dates: true,
                 max_participants: 3
               } = reload(type)
      end
    end

    test "a package chosen while the form could not save does not block the later saves",
         %{conn: conn, user: user} do
      type = package_type(%{user: user}, series_mode: nil)
      [first, _second] = Enum.map([at(5), at(12)], &plan!(type, &1))
      view = edit_meeting_type(conn, type)

      rename(view, "x")
      choose(view, "package")
      assert chosen?(view, "package")
      assert reload(type).series_mode == nil

      insert(:participant, meeting: first)
      rename(view, "Wheel throwing")

      assert chosen?(view, "each")

      assert has_element?(
               view,
               "[data-testid='fixed-dates-section'] [role='alert']",
               "People are booked on these dates"
             )

      rename(view, "Wheel throwing, evenings")
      assert %{name: "Wheel throwing, evenings", series_mode: nil} = reload(type)
    end

    test "each date on its own can be chosen again when it is what is stored",
         %{conn: conn, user: user} do
      type = package_type(%{user: user}, series_mode: nil)
      [first, _second] = Enum.map([at(5), at(12)], &plan!(type, &1))
      view = edit_meeting_type(conn, type)

      rename(view, "x")
      choose(view, "package")
      insert(:participant, meeting: first)
      choose(view, "each")

      assert chosen?(view, "each")
      rename(view, "Wheel throwing")
      assert %{name: "Wheel throwing", series_mode: nil} = reload(type)
    end

    test "a series not saved yet is kept when someone books a date",
         %{conn: conn, user: user} do
      type = package_type(%{user: user}, series_mode: nil)
      first = plan!(type, at(5))
      view = edit_meeting_type(conn, type)

      rename(view, "x")
      forge(view, "update_series", %{"series_action" => "toggle"})
      insert(:participant, meeting: first)
      forge(view, "remove_session", %{"id" => first.id})
      rename(view, "Wheel throwing")

      assert %{name: "Wheel throwing", series_mode: :flexible} = reload(type)
    end

    test "says why a package was refused beside the choice, not among the series",
         %{conn: conn, user: user} do
      type = package_type(%{user: user}, series_mode: nil)
      view = edit_meeting_type(conn, type)
      confirm_emails!(type)

      choose(view, "package")

      assert chosen?(view, "each")
      assert has_element?(view, "[data-testid='dates-booked'] [role='alert']", @unconfirmable)
      refute has_element?(view, "[data-testid='series-section']", @unconfirmable)
    end

    test "says why to a host without recurring bookings too", %{conn: conn, user: user} do
      deny_recurring_bookings()
      type = package_type(%{user: user}, series_mode: nil)
      view = edit_meeting_type(conn, type)
      assert has_element?(view, "[data-testid='series-locked']")
      confirm_emails!(type)

      choose(view, "package")

      assert has_element?(view, "[data-testid='dates-booked'] [role='alert']", @unconfirmable)
    end

    test "a refused series is still explained in the series section", %{conn: conn, user: user} do
      type = package_type(%{user: user}, series_mode: nil)
      view = edit_meeting_type(conn, type)
      confirm_emails!(type)

      forge(view, "update_series", %{"series_action" => "toggle"})

      refused =
        "Meeting types that ask invitees to confirm their email cannot be booked as a series."

      assert has_element?(view, "[data-testid='series-section'] .form-error", refused)
      refute has_element?(view, "[data-testid='dates-booked'] [role='alert']")
    end
  end

  describe "planning the dates of a package" do
    test "a date takes a length of its own, and the row says when it ends",
         %{conn: conn, user: user} do
      type = package_type(%{user: user})
      view = edit_meeting_type(conn, type)

      assert has_element?(
               view,
               "[data-testid='package-note']",
               "Plan at least two dates to open the package for booking."
             )

      day = Date.to_iso8601(DateTime.to_date(at(5)))
      plan_input(view, %{"date" => day, "time" => "10:00", "length" => "90"})
      view |> element("[data-testid='add-session']") |> render_click()

      assert [session] = PlannedSessions.list(type)
      assert DateTime.diff(session.end_time, session.start_time, :minute) == 90
      assert has_element?(view, "[data-testid='planned-session']", "– 11:30")

      next = Date.to_iso8601(DateTime.to_date(at(12)))
      plan_input(view, %{"date" => next, "time" => "10:00"})
      view |> element("[data-testid='add-session']") |> render_click()

      assert [_first, second] = PlannedSessions.list(type)
      assert DateTime.diff(second.end_time, second.start_time, :minute) == 60
      refute has_element?(view, "[data-testid='package-note']")
    end

    test "a length no meeting may have is refused with the bounds", %{conn: conn, user: user} do
      type = package_type(%{user: user})
      view = edit_meeting_type(conn, type)
      day = Date.to_iso8601(DateTime.to_date(at(5)))

      for length <- ["7", "2000", "an hour"] do
        plan_input(view, %{"date" => day, "time" => "10:00", "length" => length})
        view |> element("[data-testid='add-session']") |> render_click()

        assert has_element?(
                 view,
                 "[data-testid='session-error']",
                 "Enter a length from 5 to 1440 minutes, in steps of 5."
               )
      end

      assert PlannedSessions.list(type) == []
    end

    test "a package holds up to 26 dates", %{conn: conn, user: user} do
      type = package_type(%{user: user})
      Enum.each(1..26, &plan!(type, at(&1)))
      view = edit_meeting_type(conn, type)

      day = Date.to_iso8601(DateTime.to_date(at(40)))
      plan_input(view, %{"date" => day, "time" => "10:00"})
      forge(view, "add_session", %{})

      assert has_element?(
               view,
               "[data-testid='session-error']",
               "A package can have up to 26 dates."
             )

      assert length(PlannedSessions.list(type)) == 26
    end

    test "once a date has started none can be added", %{conn: conn, user: user} do
      type = package_type(%{user: user})
      [first, _second] = Enum.map([at(5), at(12)], &plan!(type, &1))
      now = DateTime.utc_now(:second)

      first
      |> Changeset.change(
        start_time: DateTime.add(now, -3, :hour),
        end_time: DateTime.add(now, -2, :hour)
      )
      |> Repo.update!()

      view = edit_meeting_type(conn, type)
      started = "This package has started. Duplicate the meeting type to run it again."

      assert has_element?(view, "[data-testid='package-note']", started)
      refute has_element?(view, "[data-testid='add-session']")

      day = Date.to_iso8601(DateTime.to_date(at(20)))
      plan_input(view, %{"date" => day, "time" => "10:00"})
      forge(view, "add_session", %{})

      assert length(PlannedSessions.list(type)) == 2
    end
  end

  describe "a booked package" do
    test "neither offers nor accepts adding or cancelling a date, and still edits one",
         %{conn: conn, user: user} do
      %{type: type, dates: [first, _second]} = booked_package(user)
      view = edit_meeting_type(conn, type)

      assert has_element?(view, "[data-testid='package-note']", @locked)
      refute has_element?(view, "[data-testid='add-session']")
      refute has_element?(view, "[data-testid='remove-session']")
      assert has_element?(view, "[data-testid='edit-session-button']")

      day = Date.to_iso8601(DateTime.to_date(at(20)))
      plan_input(view, %{"date" => day, "time" => "10:00"})
      forge(view, "add_session", %{})
      assert length(PlannedSessions.list(type)) == 2

      forge(view, "remove_session", %{"id" => first.id})
      refute has_element?(view, "[data-testid='confirm-cancel-session']")

      forge(view, "cancel_session", %{"id" => first.id})
      assert Repo.get!(MeetingSchema, first.id).status == :confirmed
      assert has_element?(view, ".flash-group", @locked)
    end

    test "holds fixed dates and group bookings on", %{conn: conn, user: user} do
      %{type: type} = booked_package(user)
      view = edit_meeting_type(conn, type)

      for event <- ~w(toggle_fixed_dates toggle_group_bookings) do
        assert has_element?(view, "input[phx-click='#{event}'][disabled]")
        forge(view, event, %{})
      end

      refute render(view) =~ "Cancel the planned dates"
      assert %{fixed_dates: true, max_participants: 3, series_mode: :package} = reload(type)
    end

    test "is unlocked once its last booking is cancelled", %{conn: conn, user: user} do
      %{type: type, dates: [first, _second], series: series} = booked_package(user)

      {:ok, _cancelled} =
        BookingSeries.cancel_remaining(series, caller: :organizer, acting_user: user)

      view = edit_meeting_type(conn, type)

      refute has_element?(view, "[data-testid='package-note']")
      assert has_element?(view, "[data-testid='add-session']")
      refute has_element?(view, "[data-testid='dates-booked-each'][disabled]")

      view
      |> element("[data-testid='remove-session'][phx-value-id='#{first.id}']")
      |> render_click()

      assert Repo.get!(MeetingSchema, first.id).status == :cancelled
    end
  end

  describe "a package someone is still booking" do
    test "says so, not that people have booked it", %{conn: conn, user: user} do
      type = package_type(%{user: user})
      [first, _second] = Enum.map([at(5), at(12)], &plan!(type, &1))
      insert(:seat_hold, meeting: first)

      view = edit_meeting_type(conn, type)

      held = "Someone is booking this package right now, so dates can't be added or removed."
      assert has_element?(view, "[data-testid='package-note'][data-status='held']", held)
      assert has_element?(view, "[data-testid='session-seats-held']", "1 seat on hold")
      refute has_element?(view, "[data-testid='add-session']")
      refute has_element?(view, "[data-testid='remove-session']")

      reason = "Someone is booking these dates right now, so this can't be changed."
      assert has_element?(view, "[data-testid='dates-booked-reason']", reason)

      for event <- ~w(toggle_fixed_dates toggle_group_bookings) do
        assert has_element?(view, "input[phx-click='#{event}'][disabled]")
        forge(view, event, %{})
      end

      forge(view, "cancel_session", %{"id" => first.id})
      assert has_element?(view, ".flash-group", held)

      refute render(view) =~ "People have booked"
      assert %{fixed_dates: true, max_participants: 3} = reload(type)
      assert Repo.get!(MeetingSchema, first.id).status == :confirmed
    end
  end

  describe "what the rest of the form says of a package" do
    test "guests, limits and notice do not apply to it", %{conn: conn, user: user} do
      type = package_type(%{user: user}, allow_guests: true)
      view = edit_meeting_type(conn, type)

      refute has_element?(view, "#allow-guests-toggle")
      assert has_element?(view, "[data-testid='package-guests']", "guests can't be added")
      assert has_element?(view, "[data-testid='package-scheduling-rules']")
      assert has_element?(view, "[data-testid='package-limits']")
      refute has_element?(view, "[data-testid='booking-window-series-note']")

      choose(view, "each")

      assert has_element?(view, "#allow-guests-toggle")
      refute has_element?(view, "[data-testid='package-limits']")
    end
  end

  describe "on the Meeting types page" do
    test "the card counts the dates, and says why the package is not offered",
         %{conn: conn, user: user} do
      type = package_type(%{user: user})
      plan!(type, at(5), duration_minutes: 90)
      {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

      assert has_element?(view, "[data-testid='no-open-dates']")
      assert render(view) =~ "until the package has at least two dates"

      plan!(type, at(12))
      {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

      refute has_element?(view, "[data-testid='no-open-dates']")
      assert has_element?(view, "[data-testid='meeting-type-length']", "2 dates")
      refute has_element?(view, "[data-testid='meeting-type-length']", "min")
    end

    test "the Booking pages list counts its dates too", %{conn: conn, user: user} do
      type = package_type(%{user: user}, name: "Pottery course")
      plan!(type, at(5))
      plan!(type, at(12))
      {:ok, _view, html} = live(conn, ~p"/dashboard/pages")

      assert html =~ "2 dates"
      refute html =~ "#{type.duration_minutes} min"
    end

    test "deleting it counts each person once", %{conn: conn, user: user} do
      %{type: type} = booked_package(user)
      {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")
      view |> element("#meeting-type-card-delete-#{type.id}") |> render_click()

      assert has_element?(
               view,
               "[data-testid='delete-cancels-dates']",
               "Its 2 upcoming dates are cancelled."
             )

      assert has_element?(
               view,
               "[data-testid='delete-cancels-dates']",
               "The 1 person who signed up is told by email."
             )
    end
  end

  describe "a paid package" do
    setup %{user: user} do
      with_scoped_config(:tymeslot,
        feature_access_checker: DefaultAccessChecker,
        meeting_payments_enabled: true
      )

      insert(:connect_account, user: user, charges_enabled: true, default_currency: "eur")
      :ok
    end

    test "is saved, priced as a whole", %{conn: conn, user: user} do
      type =
        package_type(%{user: user},
          series_mode: nil,
          payment_required: true,
          price_cents: 24_000
        )

      view = edit_meeting_type(conn, type)
      assert render(view) =~ "Price per seat (EUR)"

      choose(view, "package")

      assert %{series_mode: :package, payment_required: true, price_cents: 24_000} = reload(type)
      assert render(view) =~ "Price for the whole package (EUR)"
      refute render(view) =~ "Price per seat"
      refute render(view) =~ "guests included"
    end

    test "a paid group type still cannot offer a series of picked sessions",
         %{conn: conn, user: user} do
      type =
        package_type(%{user: user}, series_mode: nil, payment_required: true, price_cents: 24_000)

      view = edit_meeting_type(conn, type)

      assert has_element?(view, "input[phx-value-series_action='toggle'][disabled]")
      forge(view, "update_series", %{"series_action" => "toggle"})

      assert reload(type).series_mode == nil
    end
  end
end
