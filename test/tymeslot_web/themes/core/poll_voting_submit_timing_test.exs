defmodule TymeslotWeb.Themes.Core.PollVotingSubmitTimingTest do
  @moduledoc """
  The time-to-submit check on a poll's voting link request: a request sent
  the instant the page appears is refused with a message the visitor can act
  on and adds nobody to the poll; sent again a second later, it goes through.
  """
  # Sets the global threshold.
  use TymeslotWeb.LiveCase, async: false

  @moduletag :polls
  @moduletag :security
  @moduletag sync: :app_env

  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]
  import Tymeslot.ConfigTestHelpers, only: [setup_config: 3]
  import Tymeslot.Factory
  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.Clock
  alias Tymeslot.Polls.PollParticipantSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.SubmitTiming

  setup %{conn: conn} do
    RateLimiter.clear_all()
    setup_config(:tymeslot, SubmitTiming, min_ms: 1_000)

    %{user: user, profile: profile} = seed_booking_account("1", "timing-poll", "Etc/UTC")
    poll = insert(:poll, user: user)
    insert(:poll_time_slot, poll: poll)

    {:ok, view, _html} = live(conn, "/#{profile.username}/poll/#{poll.token}")
    %{view: view, poll: poll}
  end

  defp request_link(view) do
    view
    |> form("form[data-testid='poll-register-form']", %{
      "name" => "Ada Lovelace",
      "email" => "ada@example.com"
    })
    |> render_submit()
  end

  test "refuses a link request sent as the page appears, then accepts it a second later",
       %{view: view, poll: poll} do
    html = request_link(view)

    assert html =~ SubmitTiming.message()
    refute Repo.get_by(PollParticipantSchema, poll_id: poll.id)

    freeze_clock(DateTime.add(Clock.utc_now(), 1, :second))
    request_link(view)

    assert Repo.get_by!(PollParticipantSchema, poll_id: poll.id).email == "ada@example.com"
    assert has_element?(view, "[data-testid='poll-link-sent']")
  end

  # The request limit allows five a minute from one address. Refusals for
  # speed come before it, so a visitor who keeps pressing too soon still has
  # the whole allowance when they press in time.
  test "a request refused as too fast spends nothing of the request limit",
       %{view: view, poll: poll} do
    for _attempt <- 1..6 do
      assert request_link(view) =~ SubmitTiming.message()
    end

    freeze_clock(DateTime.add(Clock.utc_now(), 1, :second))
    request_link(view)

    assert Repo.get_by!(PollParticipantSchema, poll_id: poll.id).email == "ada@example.com"
  end
end
