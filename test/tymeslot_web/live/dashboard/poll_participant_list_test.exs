defmodule TymeslotWeb.Dashboard.PollParticipantListTest do
  @moduledoc """
  The participant list in the poll editor as a disclosure: it opens and
  closes on the host's click, and stays open while the host works through it.
  """
  use TymeslotWeb.LiveCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :polls
  @moduletag :live

  import Tymeslot.AuthTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Polls.PollParticipantSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker

  @toggle "[data-testid='poll-participants-toggle']"

  setup %{conn: conn} do
    TestMocks.setup_calendar_mocks(events: [])

    user = insert(:user, onboarding_completed_at: DateTime.utc_now())
    insert(:profile, user: user, username: "listhost", timezone: "Etc/UTC")
    insert(:calendar_integration, user: user, is_active: true)

    poll =
      insert(:poll,
        user: user,
        status: :open,
        timezone: "Etc/UTC",
        meeting_type_id: nil,
        deadline_at: DateTime.add(DateTime.utc_now(:second), 3, :day)
      )

    insert(:poll_time_slot, poll: poll)
    grace = insert(:poll_participant, poll: poll, name: "Grace")

    conn = conn |> init_test_session(%{}) |> fetch_session() |> log_in_user(user)
    {:ok, view, _html} = live(conn, ~p"/dashboard/polls")

    view
    |> element("button[phx-click='select_poll'][phx-value-id='#{poll.id}']")
    |> render_click()

    view |> element("[data-testid='poll-edit-details']") |> render_click()
    %{view: view, poll: poll, grace: grace}
  end

  test "starts closed and opens on a click", %{view: view, poll: poll} do
    assert has_element?(view, @toggle <> "[aria-expanded='false']")
    assert has_element?(view, "#poll-participants-#{poll.id}[hidden]")

    view |> element(@toggle) |> render_click()

    assert has_element?(view, @toggle <> "[aria-expanded='true']")
    refute has_element?(view, "#poll-participants-#{poll.id}[hidden]")
  end

  test "says the link could not be sent when its email cannot be queued", %{
    view: view,
    grace: grace
  } do
    view |> element(@toggle) |> render_click()

    JobRefusal.with_refused_inserts(
      JobRefusal.action("send_poll_invitation"),
      :queue_not_available,
      fn ->
        view
        |> element("[data-testid='poll-resend-invitation'][phx-value-id='#{grace.id}']")
        |> render_click()
      end
    )

    assert render(view) =~ "Couldn&#39;t send the invitations. Please try again."
    assert has_element?(view, @toggle <> "[aria-expanded='true']")
    refute_enqueued(worker: EmailWorker)
  end

  test "says the poll could not be saved when removing someone cannot queue the host's nudge", %{
    view: view,
    poll: poll,
    grace: grace
  } do
    insert(:poll_participant, poll: poll, voted_at: DateTime.utc_now(:second))
    view |> element(@toggle) |> render_click()

    view
    |> element("[data-testid='poll-remove-participant'][phx-value-id='#{grace.id}']")
    |> render_click()

    JobRefusal.with_refused_inserts(
      JobRefusal.action("send_poll_host_nudge"),
      :queue_not_available,
      fn ->
        view
        |> element(
          "#remove-participant-modal-#{poll.id} [data-testid='confirm-remove-participant']"
        )
        |> render_click()
      end
    )

    assert render(view) =~ "Couldn&#39;t save this poll. Please try again."
    assert Repo.get(PollParticipantSchema, grace.id)
  end

  test "stays open after the host sends someone their link again", %{
    view: view,
    poll: poll,
    grace: grace
  } do
    view |> element(@toggle) |> render_click()

    view
    |> element("[data-testid='poll-resend-invitation'][phx-value-id='#{grace.id}']")
    |> render_click()

    assert render(view) =~ "Sent Grace their link again."
    assert has_element?(view, @toggle <> "[aria-expanded='true']")
    refute has_element?(view, "#poll-participants-#{poll.id}[hidden]")
  end
end
