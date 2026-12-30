defmodule Tymeslot.Integrations.Video.OAuthCallbackTest do
  use Tymeslot.DataCase, async: true

  @moduletag :integrations

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Shared.OAuth.State
  alias Tymeslot.Integrations.Video.OAuthCallback
  alias Tymeslot.Integrations.Video.VideoIntegrationQueries
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.TelemetryCapture

  setup :verify_on_exit!

  # The state is the only thing binding a provider's code to a Tymeslot user,
  # so it is checked against the user completing the callback before the code
  # is spent. No HTTP expectation is set: any token request fails the test.
  describe "complete/4" do
    test "refuses a state issued to another user" do
      user = insert(:user)
      state = State.generate(insert(:user).id, "test-outlook-state-secret")

      assert {:error, :state_user_mismatch} =
               OAuthCallback.complete(:teams, "code", state, user.id)
    end

    test "refuses a malformed state" do
      assert {:error, _reason} =
               OAuthCallback.complete(:google_meet, "code", "bogus", insert(:user).id)
    end
  end

  # A row that is already there keeps its id, and with it the meeting types
  # and bookings that name it, and works again with the new grant.
  describe "match_or_create/6 on an account already connected" do
    @tokens %{
      access_token: "new-access",
      refresh_token: "new-refresh",
      provider_account_id: "zoom-account"
    }

    setup do
      %{user: insert(:user)}
    end

    test "switches a paused integration back on, with the new tokens", %{user: user} do
      paused = zoom(user, is_active: false)

      assert {:ok, reconnected} = connect(user, nil)

      assert reconnected.id == paused.id
      assert_only_working_integration(user, paused.id)
    end

    test "replaces credentials that cannot be read, when that integration is reconnected",
         %{user: user} do
      unreadable =
        zoom(user, access_token_encrypted: :crypto.strong_rand_bytes(40), needs_reauth: true)

      assert {:error, :requires_reencryption, _row} =
               VideoIntegrationQueries.get_for_user(unreadable.id, user.id)

      assert {:ok, reconnected} = connect(user, unreadable.id)

      assert reconnected.id == unreadable.id
      assert_only_working_integration(user, unreadable.id)
    end

    test "leaves unreadable credentials alone when another account signed in", %{user: user} do
      unreadable =
        zoom(user,
          access_token_encrypted: :crypto.strong_rand_bytes(40),
          provider_account_id: "someone-else",
          needs_reauth: true
        )

      assert {:error, message} = connect(user, unreadable.id)
      assert message =~ "different account"
      assert %{needs_reauth: true, access_token_encrypted: kept} = Repo.reload!(unreadable)
      assert kept == unreadable.access_token_encrypted
    end

    # Two callbacks for one account at once: the other one's row is written
    # while this one, having found none, is about to create its own.
    test "saves its tokens on a row another callback created meanwhile", %{user: user} do
      test_pid = self()

      TelemetryCapture.attach_handler([[:tymeslot, :repo, :query]], fn _event, _times, query ->
        if query.query =~ "count(" and query.source == "video_integrations" and
             Process.put(:raced, true) == nil,
           do: send(test_pid, {:other_row, zoom(user, []).id})
      end)

      assert {:ok, saved} = connect(user, nil)

      assert_received {:other_row, id}
      assert saved.id == id
      assert_only_working_integration(user, id)
    end

    defp zoom(user, attrs) do
      insert(
        :zoom_video_integration,
        Keyword.merge([user: user, provider_account_id: "zoom-account"], attrs)
      )
    end

    defp connect(user, integration_id) do
      OAuthCallback.match_or_create(
        user.id,
        "zoom",
        "Zoom",
        "zoom-account",
        integration_id,
        @tokens
      )
    end

    defp assert_only_working_integration(user, id) do
      assert [%{id: ^id, is_active: true, needs_reauth: false}] =
               Repo.all_by(VideoIntegrationSchema, user_id: user.id)

      assert {:ok, %{access_token: "new-access", refresh_token: "new-refresh"}} =
               VideoIntegrationQueries.get_for_user(id, user.id)
    end
  end
end
