defmodule Tymeslot.Webhooks.RecentAuthTest do
  @moduledoc """
  A webhook receives every booking's attendee details, so creating one, or
  pointing one at a new URL, needs a recent sign-in
  (`Tymeslot.Auth.RecentAuth`); a refusal leaves nothing written. Changes that
  send nothing elsewhere need none.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :webhooks
  @moduletag :security

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Webhooks
  alias Tymeslot.Webhooks.WebhookSchema

  setup do
    with_scoped_config(:tymeslot, feature_access_checker: Tymeslot.Features.DefaultAccessChecker)
    :ok
  end

  @attrs %{name: "Bookings", url: "https://example.com/hook", events: ["meeting.created"]}

  # A token for a session that signed in an hour ago: still valid, no
  # longer recent.
  defp lapsed_auth(user) do
    token = recent_session_token(user)
    age_sessions(user)
    [session_token: token]
  end

  test "create_webhook/3 refuses a lapsed or missing sign-in and writes nothing" do
    user = insert(:user)

    for opts <- [lapsed_auth(user), []] do
      assert Webhooks.create_webhook(user.id, @attrs, opts) ==
               {:error, :reauthentication_required}
    end

    assert Webhooks.list_webhooks(user.id) == []
  end

  test "create_webhook/3 refuses another user's session" do
    user = insert(:user)

    assert Webhooks.create_webhook(user.id, @attrs, recent_auth(insert(:user))) ==
             {:error, :reauthentication_required}

    assert Webhooks.list_webhooks(user.id) == []
  end

  test "update_webhook/4 refuses a new URL without a recent sign-in and keeps the old one" do
    user = insert(:user)
    webhook = insert(:webhook, user: user, url: "https://example.com/hook")
    opts = lapsed_auth(user)

    assert Webhooks.update_webhook(user.id, webhook.id, %{url: "https://evil.example/x"}, opts) ==
             {:error, :reauthentication_required}

    assert Webhooks.update_webhook(user.id, webhook.id, %{"url" => "https://evil.example/x"}) ==
             {:error, :reauthentication_required}

    assert Repo.get!(WebhookSchema, webhook.id).url == "https://example.com/hook"
  end

  test "update_webhook/4 saves a new URL with a recent sign-in" do
    user = insert(:user)
    webhook = insert(:webhook, user: user, url: "https://example.com/hook")

    assert {:ok, %{url: "https://example.com/moved"}} =
             Webhooks.update_webhook(
               user.id,
               webhook.id,
               %{url: "https://example.com/moved"},
               recent_auth(user)
             )
  end

  test "renaming, changing the events or resending the same URL needs none" do
    user = insert(:user)
    webhook = insert(:webhook, user: user, url: "https://example.com/hook")
    age_sessions(user)

    assert {:ok, updated} =
             Webhooks.update_webhook(user.id, webhook.id, %{
               name: "Renamed",
               url: "https://example.com/hook",
               events: ["meeting.cancelled"]
             })

    assert {updated.name, updated.url, updated.events} ==
             {"Renamed", "https://example.com/hook", ["meeting.cancelled"]}
  end

  test "toggling, regenerating the token and deleting need none" do
    user = insert(:user)
    webhook = insert(:webhook, user: user, is_active: true)
    age_sessions(user)

    assert {:ok, %{is_active: false}} = Webhooks.set_webhook_active(user.id, webhook.id, false)
    assert {:ok, _regenerated} = Webhooks.regenerate_token(user.id, webhook.id)
    assert {:ok, _deleted} = Webhooks.delete_webhook(user.id, webhook.id)
    assert Webhooks.list_webhooks(user.id) == []
  end
end
