defmodule Tymeslot.Workers.VideoSyncAccountChangeTest do
  @moduledoc """
  Bookings whose video integration was given another server or account: the
  rooms made before may be on the other one, so an answer "not found" from
  this one replaces nothing, and the host gets one email about all of them.

  The email is the real one, sent by the job the code under test queued.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :video
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Integrations.Video.OAuthCallback
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoRoomWorker
  alias Tymeslot.Workers.VideoSyncWorker
  alias Tymeslot.ZoomOAuthHelperMock

  @old_server "https://cloud.example.com"
  @new_server "https://talk.example.org"
  @app_password "Abcde-Fghij-Klmno-Pqrst-Uvwxy"

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    TestMocks.stub_no_calendar_events()
    with_scoped_config(:tymeslot, :email_service_module, EmailService)
    %{user: user} = create_user_with_profile()
    %{user: user}
  end

  describe "a Nextcloud Talk integration moved to another server" do
    setup %{user: user} do
      integration = insert(:talk_video_integration, user: user, needs_reauth: true)
      %{integration: integration}
    end

    test "keeps the rooms it does not find, and asks the host about all of them once", ctx do
      meetings = for day <- 1..3, do: booking(ctx.integration, day)
      stub_talk(:not_found)

      edit_server(ctx)
      assert %{success: 3} = drain_syncs()

      for meeting <- meetings do
        assert %{video_room_id: room_id, meeting_url: url} = Repo.reload!(meeting)
        assert room_id == meeting.video_room_id
        assert url == meeting.meeting_url
      end

      refute_enqueued(worker: VideoRoomWorker)

      assert [email] = deliver_emails()
      assert [{_name, address}] = email.to
      assert address == ctx.user.email
      assert email.subject == "Check the video links of 3 bookings"
      assert email.text_body =~ "on the Nextcloud Talk account you have connected"
      for day <- 1..3, do: assert(email.text_body =~ "Booking #{day} (")

      # Asked once: nothing is left to ask about.
      assert Enum.all?(meetings, &is_nil(Repo.reload!(&1).video_room_not_found_at))
    end

    test "still finds its rooms when only the server's address changed", ctx do
      meeting = booking(ctx.integration, 1)
      stub_talk(:found)

      edit_server(ctx)
      assert %{success: 1} = drain_syncs()

      assert Repo.reload!(meeting).video_room_id == meeting.video_room_id
      assert deliver_emails() == []
    end

    test "asks nothing once the right server is back before the email went out", ctx do
      meeting = booking(ctx.integration, 1)
      stub_talk(:not_found)
      edit_server(ctx)
      drain_syncs()
      assert Repo.reload!(meeting).video_room_not_found_at

      stub_talk(:found)
      assert :ok = sync(meeting)

      assert {:discard, "No video room needs a look any more"} =
               perform_job(EmailWorker, hd(host_jobs()).args)
    end

    test "replaces a deleted room it made since", ctx do
      stub_talk(:not_found)
      edit_server(ctx)

      ctx.integration
      |> Repo.reload!()
      |> Changeset.change(account_changed_at: DateTime.add(DateTime.utc_now(:second), -3, :day))
      |> Repo.update!()

      meeting = booking(ctx.integration, 1)
      assert :ok = sync(meeting)

      refute Repo.reload!(meeting).video_room_id
      assert_enqueued(worker: VideoRoomWorker, args: %{"meeting_id" => meeting.id})
      assert host_jobs() == []
    end
  end

  test "a new app password for the same account leaves a deleted room to be replaced",
       %{user: user} do
    integration =
      insert(:talk_video_integration, user: user, app_password: "Old", needs_reauth: true)

    meeting = booking(integration, 1)
    stub_talk(:not_found)
    assert {:ok, _updated} = edit_talk(user, integration, @old_server)
    assert %{success: 1} = drain_syncs()

    refute Repo.reload!(meeting).video_room_id
    assert_enqueued(worker: VideoRoomWorker, args: %{"meeting_id" => meeting.id})
  end

  test "a Zoom integration reconnected without a stored account to compare asks the host",
       %{user: user} do
    integration = insert(:zoom_video_integration, user: user, provider_account_id: nil)
    meeting = booking(integration, 1)

    assert {:ok, _reconnected} =
             OAuthCallback.match_or_create(
               user.id,
               "zoom",
               "Zoom",
               "another-account",
               integration.id,
               %{
                 access_token: "new",
                 refresh_token: "new",
                 provider_account_id: "another-account"
               }
             )

    stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

    expect(HTTPClientMock, :request, fn :patch, _url, _body, _headers, _opts ->
      body = Jason.encode!(%{"code" => 3001, "message" => "Meeting does not exist."})
      {:ok, %Req.Response{status: 404, body: body}}
    end)

    assert :ok = sync(meeting)
    assert Repo.reload!(meeting).video_room_id == meeting.video_room_id

    assert [email] = deliver_emails()
    assert email.subject =~ "Check the video link of \"Booking 1\""
    assert email.text_body =~ "meeting=#{meeting.id}"
  end

  defp booking(integration, day) do
    link = "https://video.example.com/room-#{day}"
    start_time = DateTime.add(DateTime.utc_now(:second), day, :day)

    insert(:meeting,
      title: "Booking #{day}",
      organizer_user_id: integration.user_id,
      video_integration_id: integration.id,
      video_provider: integration.provider,
      video_room_id: "room#{day}",
      video_room_enabled: true,
      video_room_created_at: DateTime.add(DateTime.utc_now(:second), -1, :day),
      meeting_url: link,
      location: link,
      start_time: start_time,
      end_time: DateTime.add(start_time, 1, :hour)
    )
  end

  defp edit_server(%{user: user, integration: integration}) do
    assert {:ok, _updated} = edit_talk(user, integration, @new_server)
  end

  defp edit_talk(user, integration, server) do
    Video.update_integration(
      user.id,
      integration.id,
      %{base_url: server, client_id: "organiser", client_secret: @app_password},
      recent_auth(user)
    )
  end

  # The server the integration is connected to, which holds the rooms or not.
  defp stub_talk(rooms) do
    stub(HTTPClientMock, :request, fn method, url, _body, _headers, _opts ->
      cond do
        method == :get and String.ends_with?(url, "/cloud/user") ->
          ocs(200, %{"id" => "organiser"})

        method == :get and String.ends_with?(url, "/cloud/capabilities") ->
          ocs(200, capabilities())

        rooms == :found ->
          ocs(200, %{})

        true ->
          ocs(404, %{})
      end
    end)
  end

  defp ocs(status, data) do
    body = Jason.encode!(%{"ocs" => %{"meta" => %{"statuscode" => status}, "data" => data}})
    {:ok, %Req.Response{status: status, body: body}}
  end

  defp capabilities do
    %{
      "capabilities" => %{
        "spreed" => %{
          "version" => "25.0.0",
          "features" => ["conversation-creation-all"],
          "config" => %{"conversations" => %{"can-create" => true, "force-passwords" => false}}
        }
      }
    }
  end

  defp sync(meeting),
    do: perform_job(VideoSyncWorker, %{"meeting_id" => meeting.id, "action" => "update"})

  defp drain_syncs, do: Oban.drain_queue(queue: :video_rooms)

  defp host_jobs,
    do: all_enqueued(worker: EmailWorker, args: %{"action" => "send_video_room_out_of_reach"})

  defp deliver_emails do
    Oban.drain_queue(queue: :emails, with_scheduled: true)
    received_emails()
  end

  defp received_emails do
    receive do
      {:email, email} -> [email | received_emails()]
    after
      0 -> []
    end
  end
end
