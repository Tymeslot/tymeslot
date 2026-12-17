defmodule TymeslotWeb.Themes.Core.PollVotingNameLengthTest do
  @moduledoc """
  The longest name the public poll voting page takes, when a visitor asks for
  a voting link and when an invitee without a name first votes.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :polls

  import Phoenix.LiveViewTest
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]
  import Tymeslot.Factory

  alias Tymeslot.Polls.PollParticipantSchema
  alias Tymeslot.Repo

  setup %{conn: conn} do
    %{user: user, profile: profile} = seed_booking_account("1", "long-name-host", "Etc/UTC")
    poll = insert(:poll, user: user, title: "Pick a time")
    slot = insert(:poll_time_slot, poll: poll)

    {:ok, view, _html} = live(conn, poll_path(profile.username, poll.token))
    %{view: view, poll: poll, slot: slot, profile: profile}
  end

  defp poll_path(username, token), do: "/#{username}/poll/#{token}"

  test "a name of few emoji but many codepoints is refused beside the field, not stored", %{
    conn: conn,
    view: view,
    poll: poll,
    slot: slot,
    profile: profile
  } do
    # 40 characters to a reader, 280 codepoints to the column.
    name = String.duplicate("👨‍👩‍👧‍👦", 40)

    render_submit(view, "register_participant", %{
      "name" => name,
      "email" => "grace@example.com"
    })

    assert has_element?(
             view,
             "[data-testid='poll-name-error']",
             "Name is too long (maximum 100 characters)"
           )

    refute Repo.get_by(PollParticipantSchema, email: "grace@example.com")

    invitee = insert(:poll_participant, poll: poll, name: nil, email: "ada@example.com")

    {:ok, view, _html} =
      live(conn, poll_path(profile.username, poll.token) <> "?p=#{invitee.token}")

    view
    |> form("form[data-testid='poll-vote-form']", %{
      "name" => name,
      "votes" => %{slot.id => "yes"}
    })
    |> render_submit()

    assert has_element?(
             view,
             "[data-testid='poll-voter-name-error']",
             "Name is too long (maximum 100 characters)"
           )

    assert %{name: nil, voted_at: nil} = Repo.get!(PollParticipantSchema, invitee.id)
  end
end
