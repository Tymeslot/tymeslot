defmodule TymeslotWeb.Dashboard.MeetingTypeFormTimezoneChangeTest do
  @moduledoc """
  A host who changes their time zone in another tab while a row of the
  meeting-type form's fixed dates is filled in: the row's times stay in the
  zone they were entered in, and the form says so.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :meeting_types
  @moduletag :live

  import Phoenix.LiveViewTest
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.PackageTestHelpers

  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes.OfferedTimes
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  setup :setup_dashboard_user

  setup %{profile: profile} do
    TestMocks.setup_all_mocks()
    {:ok, profile} = Profiles.update_timezone(profile, "Etc/UTC")
    %{profile: profile}
  end

  # In another tab. Rendering waits until the form in `view` has heard of it.
  defp move_to_tokyo(profile, view) do
    {:ok, _profile} =
      fn -> Profiles.update_timezone(profile, "Asia/Tokyo") end |> Task.async() |> Task.await()

    render(view)
  end

  defp type_in(view, row, fields) do
    for {field, value} <- fields do
      view
      |> element("input[name='#{row}[#{field}]']")
      |> render_change(%{row => %{field => value}})
    end
  end

  defp click(view, testid), do: view |> element("[data-testid='#{testid}']") |> render_click()

  defp open_row(view, session) do
    view
    |> element("[data-testid='edit-session-button'][phx-value-id='#{session.id}']")
    |> render_click()
  end

  defp day(days), do: days |> at() |> DateTime.to_date() |> Date.to_iso8601()

  describe "a planned date open for editing" do
    setup %{conn: conn, user: user} do
      type = package_type(%{user: user}, series_mode: nil)
      session = plan!(type, at(5), registration_closes_at: at(4))
      view = edit_meeting_type(conn, type)
      open_row(view, session)
      %{view: view, session: session}
    end

    test "stays where it is when saved untouched", ctx do
      refute has_element?(ctx.view, "[data-testid='edit-session-timezone']")

      move_to_tokyo(ctx.profile, ctx.view)

      assert has_element?(ctx.view, "[data-testid='edit-session-timezone']", "Etc/UTC")

      click(ctx.view, "save-session-edit")

      refute has_element?(ctx.view, "[data-testid='edit-session']")
      saved = Repo.reload!(ctx.session)
      assert saved.start_time == at(5)
      assert saved.registration_closes_at == at(4)
    end

    test "moves to the time typed, in the zone the row names", ctx do
      move_to_tokyo(ctx.profile, ctx.view)

      type_in(ctx.view, "session_edit", %{"time" => "11:00"})
      click(ctx.view, "save-session-edit")

      assert Repo.reload!(ctx.session).start_time == DateTime.add(at(5), 1, :hour)
    end

    test "opened again, is filled in and read in the new zone", ctx do
      move_to_tokyo(ctx.profile, ctx.view)
      open_again(ctx.view, ctx.session)

      refute has_element?(ctx.view, "[data-testid='edit-session-timezone']")

      type_in(ctx.view, "session_edit", %{"time" => "20:00"})
      click(ctx.view, "save-session-edit")

      # 20:00 in Tokyo is 11:00 UTC the same day.
      assert Repo.reload!(ctx.session).start_time == DateTime.add(at(5), 1, :hour)
    end
  end

  defp open_again(view, session) do
    view |> element("button[phx-click='discard_session_edit']") |> render_click()
    open_row(view, session)
  end

  describe "a new date being entered" do
    setup %{conn: conn, user: user} do
      type = package_type(%{user: user}, series_mode: nil)
      %{view: edit_meeting_type(conn, type), type: type}
    end

    test "is planned in the zone it was typed in, and the next one in the new zone", ctx do
      type_in(ctx.view, "session", %{
        "date" => day(5),
        "time" => "10:00",
        "closes_at" => "#{day(4)}T10:00"
      })

      refute has_element?(ctx.view, "[data-testid='new-session-timezone']")

      move_to_tokyo(ctx.profile, ctx.view)

      assert has_element?(ctx.view, "[data-testid='new-session-timezone']", "Etc/UTC")

      click(ctx.view, "add-session")

      assert [%{start_time: start, registration_closes_at: closes}] =
               PlannedSessions.list(ctx.type)

      assert start == at(5)
      assert closes == at(4)
      refute has_element?(ctx.view, "[data-testid='new-session-timezone']")

      type_in(ctx.view, "session", %{"date" => day(12), "time" => "19:00"})
      click(ctx.view, "add-session")

      # 19:00 in Tokyo is 10:00 UTC the same day.
      assert [_first, %{start_time: second}] = PlannedSessions.list(ctx.type)
      assert second == at(12)
    end

    test "emptied and typed again, is planned in the new zone", ctx do
      type_in(ctx.view, "session", %{"date" => day(5), "length" => "60"})
      move_to_tokyo(ctx.profile, ctx.view)

      type_in(ctx.view, "session", %{"date" => ""})
      refute has_element?(ctx.view, "[data-testid='new-session-timezone']")

      type_in(ctx.view, "session", %{"date" => day(5), "time" => "19:00"})
      click(ctx.view, "add-session")

      assert [%{start_time: start}] = PlannedSessions.list(ctx.type)
      assert start == at(5)
    end
  end

  test "the dates planned and the times offered are shown in the new zone", ctx do
    planned = package_type(%{user: ctx.user}, series_mode: nil)
    plan!(planned, at(5))
    dates = edit_meeting_type(ctx.conn, planned)

    offered = package_type(%{user: ctx.user}, name: "Tour", series_mode: nil, max_participants: 1)
    times = edit_meeting_type(ctx.conn, offered)
    type_in(times, "offered_time", %{"date" => day(5), "time" => "10:00"})
    click(times, "add-offered-time")

    # 10:00 UTC is 7:00 PM in Tokyo.
    for view <- [dates, times] do
      assert has_element?(view, "li", "10:00")
      refute has_element?(view, "li", "7:00")
    end

    move_to_tokyo(ctx.profile, dates)
    render(times)

    for view <- [dates, times] do
      assert has_element?(view, "li", "7:00")
      refute has_element?(view, "li", "10:00")
    end
  end

  test "a time being offered is added in the zone it was typed in", ctx do
    type = package_type(%{user: ctx.user}, series_mode: nil, max_participants: 1)
    view = edit_meeting_type(ctx.conn, type)
    type_in(view, "offered_time", %{"date" => day(5), "time" => "10:00"})

    move_to_tokyo(ctx.profile, view)

    assert has_element?(view, "[data-testid='new-offered-time-timezone']", "Etc/UTC")

    click(view, "add-offered-time")

    assert Enum.map(OfferedTimes.list(type), & &1.starts_at) == [at(5)]
    refute has_element?(view, "[data-testid='new-offered-time-timezone']")
  end
end
