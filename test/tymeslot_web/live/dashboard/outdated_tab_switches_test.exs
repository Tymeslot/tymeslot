defmodule TymeslotWeb.Dashboard.OutdatedTabSwitchesTest do
  @moduledoc """
  The dashboard's on/off switches, clicked in a tab that still shows a state
  another tab has changed since: what is stored ends up as the click asked,
  not flipped from whatever it was.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :live
  @moduletag :integrations
  @moduletag :automation
  @moduletag :meeting_types

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Repo

  setup do
    with_scoped_config(:tymeslot,
      telegram_notifications_allowed: true,
      slack_notifications_allowed: true
    )

    :ok
  end

  setup :setup_dashboard_user

  test "a meeting type switched off elsewhere stays off", %{conn: conn, user: user} do
    type = insert(:meeting_type, user: user, is_active: true)
    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

    switch_off_elsewhere(type)

    assert_switch_off_holds(view, "toggle_type", type)
  end

  test "a calendar switched off elsewhere stays off", %{conn: conn, user: user} do
    calendar = insert(:calendar_integration, user: user, is_active: true)
    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=calendars")

    switch_off_elsewhere(calendar)

    assert_switch_off_holds(view, "toggle_integration", calendar)
  end

  test "a video account switched off elsewhere stays off", %{conn: conn, user: user} do
    video = insert(:video_integration, user: user, is_active: true)
    {:ok, view, _html} = live(conn, ~p"/dashboard/integrations?tab=video")

    switch_off_elsewhere(video)

    assert_switch_off_holds(view, "toggle_integration", video)
  end

  test "a webhook switched off elsewhere stays off", %{conn: conn, user: user} do
    webhook = insert(:webhook, user: user, is_active: true)
    {:ok, view, _html} = live(conn, ~p"/dashboard/automation")

    switch_off_elsewhere(webhook)

    assert_switch_off_holds(view, "toggle_webhook", webhook)
  end

  test "a Telegram chat switched off elsewhere stays off", %{conn: conn, user: user} do
    telegram = insert(:telegram_integration, user: user, is_active: true)
    {:ok, view, _html} = live(conn, ~p"/dashboard/automation")
    view |> element("#automation-tabs-tab-telegram") |> render_click()

    switch_off_elsewhere(telegram)

    assert_switch_off_holds(view, "toggle_telegram", telegram)
  end

  test "a Slack channel switched off elsewhere stays off", %{conn: conn, user: user} do
    slack = insert(:slack_integration, user: user, is_active: true)
    {:ok, view, _html} = live(conn, ~p"/dashboard/automation")
    view |> element("#automation-tabs-tab-slack") |> render_click()

    switch_off_elsewhere(slack)

    assert_switch_off_holds(view, "slack_toggle_active", slack)
  end

  defp switch_off_elsewhere(record),
    do: record |> Changeset.change(is_active: false) |> Repo.update!()

  # The tab still shows the switch on, so the click asks for off. The page
  # then shows it off, and the next click switches it on again.
  defp assert_switch_off_holds(view, event, record) do
    switch = "[role='switch'][phx-click='#{event}'][phx-value-id='#{record.id}']"

    view |> element("#{switch}[aria-checked='true']") |> render_click()
    refute Repo.reload!(record).is_active

    view |> element("#{switch}[aria-checked='false']") |> render_click()
    assert Repo.reload!(record).is_active
  end
end
