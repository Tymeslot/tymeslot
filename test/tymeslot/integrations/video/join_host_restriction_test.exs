defmodule Tymeslot.Integrations.Video.JoinHostRestrictionTest do
  @moduledoc """
  With `:restrict_new_account_video_hosts` on, a new account can only point a
  video link or server at a well-known meeting service; an older account, or
  any account with the switch off, can point it anywhere. Links that already
  exist are never refused.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :integrations
  @moduletag :video
  @moduletag :security

  import Mox
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 2]

  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Integrations.Video.VideoIntegrationSchema
  alias Tymeslot.Repo

  setup :verify_on_exit!

  setup do
    stub(HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: 200, body: "{}"}}
    end)

    with_scoped_config(:tymeslot, restrict_new_account_video_hosts: true)

    %{user: insert(:user)}
  end

  describe "a new account" do
    test "cannot save a custom link to an unknown host", %{user: user} do
      assert {:error, {:not_permitted, message}} =
               connect(user, :custom, custom_meeting_url: "https://login.example.net/room")

      assert message =~ "well-known meeting service"
      assert message =~ "once your account is a few days old"
      assert Repo.all(VideoIntegrationSchema) == []
    end

    test "can save a custom link to a known meeting service", %{user: user} do
      assert {:ok, integration} =
               connect(user, :custom, custom_meeting_url: "https://acme.zoom.us/j/123")

      assert integration.custom_meeting_url == "https://acme.zoom.us/j/123"
    end

    test "cannot hide an unknown host behind a known one's name", %{user: user} do
      assert {:error, {:not_permitted, _message}} =
               connect(user, :custom, custom_meeting_url: "https://zoom.us.example.net/j/1")
    end

    test "cannot point Jitsi at its own server, but can use meet.jit.si", %{user: user} do
      assert {:error, {:not_permitted, _message}} =
               connect(user, :jitsi, base_url: "https://jitsi.example.net")

      assert {:ok, _integration} = connect(user, :jitsi, base_url: "https://meet.jit.si")
    end

    test "cannot move an existing link to an unknown host", %{user: user} do
      {:ok, integration} = connect(user, :custom, custom_meeting_url: "https://zoom.us/j/1")

      assert {:error, {:not_permitted, _message}} =
               edit(user, integration, custom_meeting_url: "https://login.example.net/room")

      assert Repo.reload!(integration).custom_meeting_url == "https://zoom.us/j/1"
    end
  end

  describe "a link saved before the restriction applied" do
    setup %{user: user} do
      integration =
        insert(:video_integration,
          user: user,
          provider: "custom",
          name: "Own server",
          custom_meeting_url: "https://video.example.net/room"
        )

      %{integration: integration}
    end

    test "is saved again unchanged", %{user: user, integration: integration} do
      assert {:ok, renamed} =
               edit(user, integration,
                 name: "Renamed",
                 custom_meeting_url: "https://video.example.net/room"
               )

      assert renamed.name == "Renamed"
    end

    test "can change its path on the same host", %{user: user, integration: integration} do
      assert {:ok, edited} =
               edit(user, integration, custom_meeting_url: "https://video.example.net/other")

      assert edited.custom_meeting_url == "https://video.example.net/other"
    end

    test "cannot move to another unknown host", %{user: user, integration: integration} do
      assert {:error, {:not_permitted, _message}} =
               edit(user, integration, custom_meeting_url: "https://elsewhere.example.net/room")
    end
  end

  test "an established account can save any host" do
    user = insert(:user, inserted_at: DateTime.add(DateTime.utc_now(:second), -30, :day))

    assert {:ok, _integration} =
             connect(user, :custom, custom_meeting_url: "https://video.example.net/room")
  end

  test "with the restriction off, a new account can save any host", %{user: user} do
    with_scoped_config(:tymeslot, restrict_new_account_video_hosts: false)

    assert {:ok, _integration} =
             connect(user, :custom, custom_meeting_url: "https://video.example.net/room")
  end

  defp connect(user, provider, attrs) do
    Video.create_integration(
      user.id,
      provider,
      Map.new([{:name, "Video #{System.unique_integer([:positive])}"} | attrs]),
      recent_auth(user.id)
    )
  end

  defp edit(user, integration, attrs) do
    Video.update_integration(
      user.id,
      integration.id,
      Map.new([{:name, integration.name} | attrs]),
      recent_auth(user.id)
    )
  end
end
