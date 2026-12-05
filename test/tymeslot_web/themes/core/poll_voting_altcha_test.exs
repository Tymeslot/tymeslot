defmodule TymeslotWeb.Themes.Core.PollVotingAltchaTest do
  @moduledoc """
  The poll voting page's link request under the ALTCHA provider: the widget
  posts flat (`altcha`), a solved payload registers the voter, and a refused
  request resets the widget, since the payload it spent is accepted only once.
  """
  use TymeslotWeb.LiveCase, async: false

  @moduletag :polls
  @moduletag :security
  @moduletag sync: :app_env

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Tymeslot.ConfigTestHelpers, only: [setup_config: 3]
  import Tymeslot.Factory
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]

  alias Tymeslot.Polls.{PollParticipantSchema, PollSchema}
  alias Tymeslot.Repo
  alias Tymeslot.Security.Captcha.Altcha
  alias Tymeslot.Test.AltchaHelpers

  setup %{conn: conn} do
    setup_config(:tymeslot, :captcha, booking_enabled: true, provider: "altcha")

    %{user: user, profile: profile} = seed_booking_account("1", "altcha-host", "Etc/UTC")
    poll = insert(:poll, user: user, title: "Altcha poll")
    insert(:poll_time_slot, poll: poll)

    {:ok, view, _html} = live(conn, "/#{profile.username}/poll/#{poll.token}")
    %{view: view, poll: poll}
  end

  test "poll form uses the flat altcha name", %{view: view} do
    assert has_element?(
             view,
             "form#poll-register-form div#poll-altcha[phx-update='ignore'][phx-hook='Altcha'] altcha-widget[name='altcha']"
           )

    refute has_element?(view, "form#poll-register-form[phx-hook]")
    refute has_element?(view, ".recaptcha-notice")
  end

  test "a solved payload registers the participant", %{view: view, poll: poll} do
    register_with_payload(view, "ada@example.com", AltchaHelpers.solved_payload())

    assert participant_count(poll) == 1
  end

  test "a replayed payload is refused and the widget is reset", %{view: view, poll: poll} do
    payload = AltchaHelpers.solved_payload()
    :ok = Altcha.verify(payload)

    html = register_with_payload(view, "ada@example.com", payload)

    assert html =~ "Security verification failed"
    assert_push_event(view, "captcha:reset", %{})
    assert participant_count(poll) == 0
  end

  # The request is checked before the bot check: a typo costs no new solve.
  test "a refused address leaves the payload unspent and the widget as it is", %{
    view: view,
    poll: poll
  } do
    payload = AltchaHelpers.solved_payload()

    register_with_payload(view, "not-an-address", payload)

    refute_push_event(view, "captcha:reset", %{})
    assert :ok = Altcha.verify(payload)
    assert participant_count(poll) == 0
  end

  test "a corrected address after a refused one goes through with the same payload", %{
    view: view,
    poll: poll
  } do
    payload = AltchaHelpers.solved_payload()

    register_with_payload(view, "not-an-address", payload)
    register_with_payload(view, "ada@example.com", payload)

    assert participant_count(poll) == 1
  end

  test "a request refused after a passed check resets the widget", %{view: view, poll: poll} do
    insert_list(PollSchema.max_participants(), :poll_participant, poll: poll)
    payload = AltchaHelpers.solved_payload()

    register_with_payload(view, "late@example.com", payload)

    assert_push_event(view, "captcha:reset", %{})
    assert {:error, :replayed} = Altcha.verify(payload)
  end

  # A submit without a payload spent nothing; a reset would cut short a solve
  # still running in the visitor's browser.
  test "a submit without a payload leaves the widget as it is", %{view: view, poll: poll} do
    html = register_with_payload(view, "ada@example.com", "")

    assert html =~ "Security verification is currently unavailable"
    refute_push_event(view, "captcha:reset", %{})
    assert participant_count(poll) == 0
  end

  test "a page served over plain HTTP is told the form cannot be verified", %{
    view: view,
    poll: poll
  } do
    html = register_with_payload(view, "ada@example.com", "ALTCHA_INSECURE_CONTEXT")

    assert html =~ "Security verification needs a secure (HTTPS) connection"
    refute_push_event(view, "captcha:reset", %{})
    assert participant_count(poll) == 0
  end

  # The widget writes its hidden input on the client, so the event is sent the
  # way the browser posts the form.
  defp register_with_payload(view, email, payload) do
    render_submit(view, "register_participant", %{
      "name" => "Ada Lovelace",
      "email" => email,
      "altcha" => payload
    })
  end

  defp participant_count(poll) do
    Repo.aggregate(from(p in PollParticipantSchema, where: p.poll_id == ^poll.id), :count)
  end
end
