defmodule TymeslotWeb.Dashboard.PollAccountTotalTest do
  @moduledoc """
  A host at their total of drafts and open polls who submits the new poll
  form is told why nothing was created, in the page's error flash.
  """
  use TymeslotWeb.LiveCase, async: true

  @moduletag :polls
  @moduletag :security
  @moduletag :live

  import Tymeslot.AuthTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Polls
  alias Tymeslot.TestMocks

  setup %{conn: conn} do
    TestMocks.setup_calendar_mocks(events: [])

    Mox.stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _id, _from, _to ->
      {:ok, []}
    end)

    Gettext.put_locale(TymeslotWeb.Gettext, "en")

    user = insert(:user, onboarding_completed_at: DateTime.utc_now())
    insert(:profile, user: user, timezone: "Etc/UTC")
    insert(:calendar_integration, user: user, provider: "debug")
    conn = conn |> init_test_session(%{}) |> fetch_session() |> log_in_user(user)
    %{conn: conn, user: user}
  end

  test "creating a poll past the total shows the reason and creates nothing", %{
    conn: conn,
    user: user
  } do
    with_scoped_config(:tymeslot, :account_totals, open_polls: 1)
    existing = insert(:poll, user: user, status: :open, title: "Already open")

    {:ok, view, _html} = live(conn, ~p"/dashboard/polls")
    view |> element("button", "New poll") |> render_click()
    view |> element("button", "Add time") |> render_click()

    date = Date.utc_today() |> Date.add(7) |> Date.to_iso8601()

    view
    |> form("form[phx-submit='create_poll']", %{"poll" => %{"title" => "One too many"}})
    |> render_submit(%{"poll" => %{"duration" => "30", "slots" => %{"0" => "#{date}T09:00"}}})

    assert has_element?(
             view,
             "#app-flash-group-error",
             "An account can have at most 1 poll open or in draft, and you have reached that."
           )

    assert [%{id: id}] = Polls.list_polls(user.id)
    assert id == existing.id
  end
end
