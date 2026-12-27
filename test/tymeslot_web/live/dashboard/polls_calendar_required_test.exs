defmodule TymeslotWeb.Dashboard.PollsCalendarRequiredTest do
  @moduledoc """
  The poll dashboard around the host's calendar: without one there is no way
  to start a poll or invite anyone, since the voting page stays closed; with
  one, the form validates what the host types and the confirmation says when
  a time clashes with the calendar.
  """
  use TymeslotWeb.LiveCase, async: true

  @moduletag :polls
  @moduletag :live

  import Mox
  import Tymeslot.AuthTestHelpers
  import Tymeslot.Factory
  import TymeslotWeb.PollDashboardHelpers

  alias Tymeslot.Polls
  alias Tymeslot.TestMocks
  alias TymeslotWeb.Dashboard.Polls.ConfirmSlotModal

  setup %{conn: conn} do
    TestMocks.setup_calendar_mocks(events: [])
    Gettext.put_locale(TymeslotWeb.Gettext, "en")

    user = insert(:user, onboarding_completed_at: DateTime.utc_now())
    insert(:profile, user: user, username: "calhost", timezone: "Etc/UTC")

    conn = conn |> init_test_session(%{}) |> fetch_session() |> log_in_user(user)
    %{conn: conn, user: user}
  end

  defp select_poll(view, poll) do
    view
    |> element("button[phx-click='select_poll'][phx-value-id='#{poll.id}']")
    |> render_click()
  end

  defp request_confirm(view, slot) do
    view
    |> element("#poll-slot-#{slot.id} button[phx-click='request_confirm_slot']")
    |> render_click()
  end

  defp open_poll(user) do
    poll = insert(:poll, user: user, status: :open, timezone: "Etc/UTC", meeting_type_id: nil)
    base = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)

    slot =
      insert(:poll_time_slot,
        poll: poll,
        start_time: base,
        end_time: DateTime.add(base, 1, :hour)
      )

    %{poll: poll, slot: slot}
  end

  describe "without a calendar" do
    test "asks for one instead of offering a new poll", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/polls")

      assert has_element?(view, "[data-testid='polls-connect-calendar']", "Connect a calendar")
      refute has_element?(view, "button", "New poll")

      # A forged event opens nothing either.
      view
      |> with_target("[data-phx-component]:has(> div > #polls-container)")
      |> render_click("new_poll", %{})

      refute has_element?(view, "form[phx-submit='create_poll']")
      assert Polls.list_polls(user.id) == []
    end

    test "an earlier poll keeps its results but cannot invite anyone", %{conn: conn, user: user} do
      %{poll: poll} = open_poll(user)

      {:ok, view, _html} = live(conn, ~p"/dashboard/polls")
      assert has_element?(view, "[data-testid='polls-connect-calendar']")
      refute has_element?(view, "button", "New poll")

      select_poll(view, poll)
      await_slot_health(view)

      refute has_element?(view, "[data-testid='poll-invite-form']")
      assert has_element?(view, "[data-testid='poll-invite-closed']", "Connect a calendar first")
    end
  end

  describe "with a calendar" do
    setup %{user: user} do
      insert(:calendar_integration, user: user, provider: "debug")
      :ok
    end

    test "offers a new poll and counts its times against the limit", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/polls")
      refute has_element?(view, "[data-testid='polls-connect-calendar']")

      view |> element("button", "New poll") |> render_click()
      view |> element("button", "Add time") |> render_click()

      assert render(view) =~ "1 of 40 times"
    end

    test "refuses a duration that is not a usable length", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/dashboard/polls")
      view |> element("button", "New poll") |> render_click()
      view |> element("button", "Add time") |> render_click()

      date = Date.utc_today() |> Date.add(7) |> Date.to_iso8601()

      for duration <- ["0", ""] do
        html =
          view
          |> form("form[phx-submit='create_poll']", %{
            "poll" => %{"title" => "Sync", "duration" => duration}
          })
          |> render_submit(%{"poll" => %{"slots" => %{"0" => "#{date}T09:00"}}})

        assert html =~ "Duration" and has_element?(view, "form[phx-submit='create_poll']")
      end

      assert Polls.list_polls(user.id) == []
    end

    test "the confirmation warns about a time that clashes with the calendar",
         %{conn: conn, user: user} do
      %{poll: poll, slot: slot} = open_poll(user)

      TestMocks.setup_calendar_mocks(
        events: [
          %{
            summary: "Busy",
            start_time: DateTime.add(slot.start_time, 15, :minute),
            end_time: DateTime.add(slot.end_time, 15, :minute)
          }
        ]
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/polls")
      select_poll(view, poll)

      wait_until(fn ->
        assert has_element?(view, "#poll-slot-#{slot.id}", "Calendar conflict")
        :ok
      end)

      view
      |> element("#poll-slot-#{slot.id} button[phx-click='request_confirm_slot']")
      |> render_click()

      assert has_element?(view, "#confirm-slot-modal [data-testid='confirm-slot-conflict']")
    end

    test "the confirmation says nothing of a clash for a free time", %{conn: conn, user: user} do
      %{poll: poll, slot: slot} = open_poll(user)

      {:ok, view, _html} = live(conn, ~p"/dashboard/polls")
      select_poll(view, poll)
      await_slot_health(view)

      view
      |> element("#poll-slot-#{slot.id} button[phx-click='request_confirm_slot']")
      |> render_click()

      assert has_element?(view, "#confirm-slot-modal")
      refute has_element?(view, "[data-testid='confirm-slot-conflict']")
      refute has_element?(view, "[data-testid='confirm-slot-unknown']")
      refute has_element?(view, "[data-testid='confirm-slot-checking']")
      refute has_element?(view, "[data-testid='poll-slot-health-unknown']")
    end

    test "an unreadable calendar is said to be unchecked, and the time can still be confirmed",
         %{conn: conn, user: user} do
      %{poll: poll, slot: slot} = open_poll(user)
      TestMocks.setup_calendar_mocks(result: {:error, :some_calendars_unavailable})

      {:ok, view, _html} = live(conn, ~p"/dashboard/polls")
      select_poll(view, poll)
      await_slot_health(view)

      assert has_element?(
               view,
               "[data-testid='poll-slot-health-unknown']",
               "Your calendar could not be checked"
             )

      request_confirm(view, slot)

      assert has_element?(
               view,
               "#confirm-slot-modal [data-testid='confirm-slot-unknown']",
               "Your calendar could not be checked"
             )

      assert has_element?(view, "#confirm-slot-modal [data-testid='confirm-slot']")
    end

    test "the confirmation says the calendar is still being checked until it answers",
         %{conn: conn, user: user} do
      %{poll: poll, slot: slot} = open_poll(user)
      test_pid = self()

      stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _from, _to ->
        send(test_pid, {:fetching, self()})

        receive do
          :answer -> {:ok, []}
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/dashboard/polls")
      select_poll(view, poll)
      assert_receive {:fetching, fetcher}, 5_000
      request_confirm(view, slot)

      assert has_element?(view, "#confirm-slot-modal [data-testid='confirm-slot-checking']")
      refute has_element?(view, "[data-testid='confirm-slot-unknown']")
      refute has_element?(view, "[data-testid='poll-slot-health-unknown']")

      send(fetcher, :answer)
      await_slot_health(view)

      refute has_element?(view, "[data-testid='confirm-slot-checking']")
      refute has_element?(view, "[data-testid='confirm-slot-unknown']")
    end

    # A check task that exits leaves no answer for any time.
    test "a time the check gave no answer for is said to be unchecked" do
      start_time = ~U[2027-01-12 10:00:00Z]

      html =
        render_component(&ConfirmSlotModal.confirm_slot_modal/1,
          poll: %{title: "Sync", timezone: "Etc/UTC"},
          slot: %{
            id: "slot-1",
            start_time: start_time,
            end_time: DateTime.add(start_time, 1, :hour)
          },
          slot_health: %{},
          checking?: false,
          time_format: nil,
          myself: %Phoenix.LiveComponent.CID{cid: 1}
        )

      assert html =~ ~s(data-testid="confirm-slot-unknown")
    end

    test "the form says once, not under each time, that the calendar could not be checked",
         %{conn: conn} do
      TestMocks.setup_calendar_mocks(result: {:error, :all_calendars_unavailable})

      {:ok, view, _html} = live(conn, ~p"/dashboard/polls")
      view |> element("button", "New poll") |> render_click()
      view |> element("button", "Add time") |> render_click()
      view |> element("button", "Add time") |> render_click()

      date = Date.utc_today() |> Date.add(7) |> Date.to_iso8601()

      view
      |> form("form[phx-submit='create_poll']", %{"poll" => %{"title" => "Sync"}})
      |> render_change(%{
        "poll" => %{"slots" => %{"0" => "#{date}T09:00", "1" => "#{date}T14:00"}}
      })

      html = render_async(view)

      assert [_before, _after] = String.split(html, "Your calendar could not be checked")
      assert has_element?(view, "[data-testid='poll-form-calendar-unknown']")
      refute has_element?(view, "[data-testid='poll-slot-conflict-warning']")
    end

    test "a check that fails once its last time is removed says nothing", %{conn: conn} do
      test_pid = self()

      stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _from, _to ->
        send(test_pid, {:fetching, self()})

        receive do
          :fail -> {:error, :all_calendars_unavailable}
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/dashboard/polls")
      view |> element("button", "New poll") |> render_click()
      view |> element("button", "Add time") |> render_click()

      date = Date.utc_today() |> Date.add(7) |> Date.to_iso8601()

      view
      |> form("form[phx-submit='create_poll']", %{"poll" => %{"title" => "Sync"}})
      |> render_change(%{"poll" => %{"slots" => %{"0" => "#{date}T09:00"}}})

      assert_receive {:fetching, fetcher}, 5_000

      view |> element("button[phx-click='remove_slot']") |> render_click()
      send(fetcher, :fail)
      render_async(view)

      refute has_element?(view, "button[phx-click='remove_slot']")
      refute has_element?(view, "[data-testid='poll-form-calendar-unknown']")
    end
  end
end
