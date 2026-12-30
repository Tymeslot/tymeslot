defmodule Tymeslot.Workers.VideoIntegrationDisconnectWorkerTest do
  @moduledoc """
  Drives the worker that deletes provider-side rooms for a disconnected video
  integration and then purges the soft-deleted row. Covers the happy path, the
  retry path, the give-up path, and the undecryptable-credentials path.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Integrations.Video.VideoIntegrationQueries
  alias Tymeslot.InviteeData
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Workers.VideoIntegrationDisconnectWorker
  alias Tymeslot.ZoomOAuthHelperMock

  # A grant without the update scope; the factory's Zoom holds all three.
  @zoom_scope "meeting:write:meeting meeting:delete:meeting"

  setup :verify_on_exit!

  test "deletes each upcoming room, clears the booking, and purges the row" do
    %{user: user} = create_user_with_profile()
    integration = insert(:zoom_video_integration, user: user, oauth_scope: @zoom_scope)

    meeting =
      insert_meeting_for_user(user, %{
        video_integration_id: integration.id,
        video_provider: "zoom",
        video_room_id: "777",
        video_room_enabled: true,
        meeting_url: "https://zoom.us/j/777",
        location: "https://zoom.us/j/777"
      })

    # Held at an address as well, which is no part of the room.
    at_office =
      insert_meeting_for_user(user, %{
        video_integration_id: integration.id,
        video_provider: "zoom",
        start_offset: 2 * 86_400,
        video_room_id: "778",
        meeting_url: "https://zoom.us/j/778",
        location_kind: :in_person,
        location: "1 High Street"
      })

    {:ok, _soft} = VideoIntegrationQueries.soft_delete(integration)

    stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

    expect(HTTPClientMock, :request, 2, fn :delete, url, _body, _headers, _opts ->
      assert url =~ ~r{^https://api.zoom.us/v2/meetings/77[78]$}
      {:ok, %Req.Response{status: 204, body: ""}}
    end)

    assert :ok =
             perform_job(VideoIntegrationDisconnectWorker, %{"integration_id" => integration.id})

    reloaded = Repo.reload!(meeting)
    assert reloaded.video_room_id == nil
    refute reloaded.video_room_enabled
    assert reloaded.organizer_video_url == nil
    assert reloaded.attendee_video_url == nil
    assert reloaded.meeting_url == nil
    assert reloaded.location == nil

    assert %{meeting_url: nil, location: "1 High Street"} = Repo.reload!(at_office)

    # The attendee's invite must stop advertising a URL that no longer works.
    assert_enqueued(
      worker: Tymeslot.Workers.CalendarEventWorker,
      args: %{"action" => "update", "meeting_id" => meeting.id}
    )

    assert {:error, :not_found} = VideoIntegrationQueries.get(integration.id)
  end

  test "leaves past bookings alone" do
    %{user: user} = create_user_with_profile()
    integration = insert(:zoom_video_integration, user: user, oauth_scope: @zoom_scope)

    past =
      insert_meeting_for_user(user, %{
        start_offset: -7200,
        duration: 3600,
        video_integration_id: integration.id,
        video_provider: "zoom",
        video_room_id: "history"
      })

    {:ok, _soft} = VideoIntegrationQueries.soft_delete(integration)

    # No HTTP expectation: the provider must not be contacted at all.
    assert :ok =
             perform_job(VideoIntegrationDisconnectWorker, %{"integration_id" => integration.id})

    assert Repo.reload!(past).video_room_id == "history"
    assert {:error, :not_found} = VideoIntegrationQueries.get(integration.id)
  end

  # A Talk conversation stays on the organiser's server until something deletes
  # it, and once the row is purged nothing can: the nightly clean-up has no
  # credentials left to use. So the drain takes the ended meetings' rooms too.
  test "deletes the conversations of ended Talk meetings before purging the row" do
    %{user: user} = create_user_with_profile()
    host = "disconnect-ended.example.com"
    integration = insert(:talk_video_integration, user: user, base_url: "https://" <> host)

    ended =
      insert_meeting_for_user(user, %{
        start_offset: -2 * 86_400,
        duration: 1800,
        video_integration_id: integration.id,
        video_provider: "nextcloud_talk",
        video_room_id: "ended001"
      })

    {:ok, _soft} = VideoIntegrationQueries.soft_delete(integration)

    expect(HTTPClientMock, :request, fn :delete, url, _body, _headers, _opts ->
      assert url == "https://#{host}/ocs/v2.php/apps/spreed/api/v4/room/ended001"

      # The credentials must still exist while the conversation is deleted.
      assert {:ok, _still_there} = VideoIntegrationQueries.get(integration.id)

      {:ok, %Req.Response{status: 200, body: talk_ocs(nil)}}
    end)

    assert :ok =
             perform_job(VideoIntegrationDisconnectWorker, %{"integration_id" => integration.id})

    assert Repo.reload!(ended).video_room_id == nil
    assert {:error, :not_found} = VideoIntegrationQueries.get(integration.id)
  end

  # Scrubbing a one-to-one meeting's invitee data nils the attendee fields
  # the full meeting changeset requires, so a room clear written through it
  # failed: the room stayed on the meeting, and the drain met it again on
  # every later page and run. Both scrub paths are covered: the retention
  # purge, and an operator's erasure, which leaves `invitee_data_erased_at`
  # nil.
  describe "an ended one-to-one Talk meeting whose invitee data was erased" do
    for {label, scrub} <- [
          {"by the retention purge", :anonymise_expired},
          {"by an erasure request", :erase}
        ] do
      @scrub scrub

      test "has its room cleared, and the row purged, on the first run (#{label})" do
        %{user: user} = create_user_with_profile()
        host = "disconnect-erased.example.com"
        integration = insert(:talk_video_integration, user: user, base_url: "https://" <> host)

        ended =
          insert_meeting_for_user(user, %{
            start_offset: -2 * 86_400,
            duration: 1800,
            video_integration_id: integration.id,
            video_provider: "nextcloud_talk",
            video_room_id: "erased01"
          })

        scrub!(@scrub, ended)
        assert Repo.reload!(ended).attendee_email == nil

        {:ok, _soft} = VideoIntegrationQueries.soft_delete(integration)

        expect(HTTPClientMock, :request, fn :delete, _url, _body, _headers, _opts ->
          {:ok, %Req.Response{status: 200, body: talk_ocs(nil)}}
        end)

        assert :ok =
                 perform_job(VideoIntegrationDisconnectWorker, %{
                   "integration_id" => integration.id
                 })

        assert Repo.reload!(ended).video_room_id == nil
        assert {:error, :not_found} = VideoIntegrationQueries.get(integration.id)
      end
    end
  end

  defp scrub!(:anonymise_expired, _meeting), do: {1, nil} = InviteeData.anonymise_expired(1)

  defp scrub!(:erase, meeting),
    do: {:ok, _counts} = InviteeData.erase(meeting.attendee_email)

  # Refreshing a cancelled booking's event would put it back on the
  # organiser's calendar (an update recreates an event it cannot find), and an
  # ended one's is history.
  test "refreshes the calendar event of a booking still to come only" do
    %{user: user} = create_user_with_profile()

    integration =
      insert(:talk_video_integration,
        user: user,
        base_url: "https://disconnect-refresh.example.com"
      )

    room = fn attrs ->
      insert_meeting_for_user(
        user,
        Map.merge(
          %{video_integration_id: integration.id, video_provider: "nextcloud_talk"},
          attrs
        )
      )
    end

    upcoming = room.(%{video_room_id: "upcoming1"})
    cancelled = room.(%{video_room_id: "cancelled1", status: :cancelled})
    ended = room.(%{video_room_id: "ended0001", start_offset: -2 * 86_400, duration: 1800})

    {:ok, _soft} = VideoIntegrationQueries.soft_delete(integration)

    expect(HTTPClientMock, :request, 3, fn :delete, _url, _body, _headers, _opts ->
      {:ok, %Req.Response{status: 200, body: talk_ocs(nil)}}
    end)

    assert :ok =
             perform_job(VideoIntegrationDisconnectWorker, %{"integration_id" => integration.id})

    assert Enum.map([upcoming, cancelled, ended], &Repo.reload!(&1).video_room_id) ==
             [nil, nil, nil]

    assert [%{args: %{"meeting_id" => refreshed}}] =
             all_enqueued(worker: Tymeslot.Workers.CalendarEventWorker)

    assert refreshed == upcoming.id
  end

  test "retries and keeps the row when the provider call fails" do
    %{user: user} = create_user_with_profile()
    integration = insert(:zoom_video_integration, user: user, oauth_scope: @zoom_scope)

    insert_meeting_for_user(user, %{
      video_integration_id: integration.id,
      video_provider: "zoom",
      video_room_id: "888"
    })

    {:ok, _soft} = VideoIntegrationQueries.soft_delete(integration)

    stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

    expect(HTTPClientMock, :request, fn :delete, _url, _body, _headers, _opts ->
      {:error, :timeout}
    end)

    assert {:error, _reason} =
             perform_job(VideoIntegrationDisconnectWorker, %{"integration_id" => integration.id})

    # The credentials must survive so the retry can authenticate.
    assert {:ok, _still_there} = VideoIntegrationQueries.get(integration.id)
  end

  test "purges the row on the final attempt even if a room could not be deleted" do
    %{user: user} = create_user_with_profile()
    integration = insert(:zoom_video_integration, user: user, oauth_scope: @zoom_scope)

    insert_meeting_for_user(user, %{
      video_integration_id: integration.id,
      video_provider: "zoom",
      video_room_id: "999"
    })

    {:ok, _soft} = VideoIntegrationQueries.soft_delete(integration)

    stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

    expect(HTTPClientMock, :request, fn :delete, _url, _body, _headers, _opts ->
      {:error, :timeout}
    end)

    # Stranding the user's OAuth credentials for ever is worse than leaving a
    # room the provider will not delete.
    assert :ok =
             perform_job(
               VideoIntegrationDisconnectWorker,
               %{"integration_id" => integration.id},
               attempt: 5
             )

    assert {:error, :not_found} = VideoIntegrationQueries.get(integration.id)
  end

  describe "a Zoom rate limit during the drain" do
    setup do
      %{user: user} = create_user_with_profile()
      integration = insert(:zoom_video_integration, user: user, oauth_scope: @zoom_scope)

      for day <- 1..3 do
        insert_meeting_for_user(user, %{
          video_integration_id: integration.id,
          video_provider: "zoom",
          video_room_id: "100#{day}",
          start_offset: day * 86_400
        })
      end

      {:ok, _soft} = VideoIntegrationQueries.soft_delete(integration)

      stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

      %{integration: integration}
    end

    test "snoozes and keeps the row, without calling Zoom for the rest of the page",
         %{integration: integration} do
      # One room deletes and the next is refused. Every call is counted
      # rather than left to `expect`, as an unexpected call raising inside the
      # provider would be caught there as one more failed room.
      calls =
        count_zoom_deletes(fn
          1 ->
            {:ok, %Req.Response{status: 204, body: ""}}

          _later ->
            {:ok,
             %Req.Response{status: 429, body: ~s({"code":429,"message":"Too many requests"})}}
        end)

      assert {:snooze, _seconds} =
               perform_job(VideoIntegrationDisconnectWorker, %{"integration_id" => integration.id})

      assert {:ok, _still_there} = VideoIntegrationQueries.get(integration.id)
      assert :counters.get(calls, 1) == 2
    end

    test "outlasts a throttle longer than the retries, which are then still all there",
         %{integration: integration} do
      rate_limited_runs = 8

      # Each throttled run stops at its first call. The run after them fails on
      # all three rooms for another reason, and the last one gets through.
      count_zoom_deletes(fn
        n when n <= rate_limited_runs -> {:ok, %Req.Response{status: 429, body: ""}}
        n when n <= rate_limited_runs + 3 -> {:error, :timeout}
        _later -> {:ok, %Req.Response{status: 204, body: ""}}
      end)

      assert {:ok, :scheduled} = VideoIntegrationDisconnectWorker.enqueue(integration.id)

      for _run <- 1..rate_limited_runs do
        assert %{snoozed: 1} = run_cleanup_job()
      end

      assert %{failure: 1} = run_cleanup_job()
      assert {:ok, _still_there} = VideoIntegrationQueries.get(integration.id)

      assert %{success: 1} = run_cleanup_job()
      assert {:error, :not_found} = VideoIntegrationQueries.get(integration.id)
      assert Enum.map(Repo.all(MeetingSchema), & &1.video_room_id) == [nil, nil, nil]
    end

    test "waits longer each time, up to an hour, and never past 24 hours from the disconnect",
         %{integration: integration} do
      count_zoom_deletes(fn _any -> {:ok, %Req.Response{status: 429, body: ""}} end)

      snooze_after = fn waits ->
        assert {:snooze, seconds} =
                 perform_job(
                   VideoIntegrationDisconnectWorker,
                   %{"integration_id" => integration.id},
                   meta: %{"snoozed" => waits, "rate_limit_waits" => waits}
                 )

        seconds
      end

      assert Enum.map([0, 1, 5, 20], snooze_after) == [60, 120, 1800, 3600]

      disconnected_ago(integration, 24 * 3600 - 600)
      assert snooze_after.(20) in 590..600
    end

    test "purges the row once 24 hours have passed, without moving on to the next page",
         %{integration: integration} do
      disconnected_ago(integration, 24 * 3600)

      # A full page that deleted one room has made progress, which on its own
      # would send the drain on to the next page.
      with_scoped_config(:tymeslot, :video_disconnect_drain_page_limit, 2)

      calls =
        count_zoom_deletes(fn
          1 -> {:ok, %Req.Response{status: 204, body: ""}}
          _later -> {:ok, %Req.Response{status: 429, body: ""}}
        end)

      assert :ok =
               perform_job(VideoIntegrationDisconnectWorker, %{"integration_id" => integration.id})

      assert {:error, :not_found} = VideoIntegrationQueries.get(integration.id)
      assert :counters.get(calls, 1) == 2
    end
  end

  test "does not queue a second cleanup beside one that has been waiting for hours" do
    assert {:ok, :scheduled} = VideoIntegrationDisconnectWorker.enqueue(123)

    Repo.update_all(Oban.Job,
      set: [state: "scheduled", inserted_at: DateTime.add(DateTime.utc_now(), -20, :hour)]
    )

    assert {:ok, :already_scheduled} = VideoIntegrationDisconnectWorker.enqueue(123)
    assert [_only_one] = all_enqueued(worker: VideoIntegrationDisconnectWorker)
  end

  # Runs the queued cleanup job once, however long its snooze or backoff.
  defp run_cleanup_job, do: Oban.drain_queue(queue: :video_rooms, with_scheduled: true)

  defp disconnected_ago(integration, seconds) do
    deleted_at = DateTime.add(DateTime.utc_now(:second), -seconds, :second)

    integration
    |> Repo.reload!()
    |> Changeset.change(deleted_at: deleted_at)
    |> Repo.update!()
  end

  # Answers the nth Zoom delete with `respond.(n)` and returns the counter.
  defp count_zoom_deletes(respond) do
    calls = :counters.new(1, [])

    stub(HTTPClientMock, :request, fn :delete, _url, _body, _headers, _opts ->
      :counters.add(calls, 1, 1)
      respond.(:counters.get(calls, 1))
    end)

    calls
  end

  test "discards when the integration is already gone" do
    assert {:discard, _reason} =
             perform_job(VideoIntegrationDisconnectWorker, %{"integration_id" => 999_999})
  end

  test "skips the sweep entirely when the integration was reconnected before this attempt ran" do
    %{user: user} = create_user_with_profile()
    integration = insert(:zoom_video_integration, user: user, oauth_scope: @zoom_scope)

    meeting =
      insert_meeting_for_user(user, %{
        video_integration_id: integration.id,
        video_provider: "zoom",
        video_room_id: "reconnected-before-run"
      })

    {:ok, soft} = VideoIntegrationQueries.soft_delete(integration)
    {:ok, _reconnected} = VideoIntegrationQueries.update_credentials(soft, %{is_active: true})

    # No HTTP expectation: draining a reconnected integration's rooms is
    # exactly the bug being guarded against, so the provider must not be
    # contacted at all.
    assert :ok =
             perform_job(VideoIntegrationDisconnectWorker, %{"integration_id" => integration.id})

    assert Repo.reload!(meeting).video_room_id == "reconnected-before-run"
    assert {:ok, still_there} = VideoIntegrationQueries.get(integration.id)
    assert still_there.is_active
  end

  # Every call to Zoom would be refused, so none is made (no HTTP expectation
  # is set) and the row does not wait out the retries.
  test "purges a row whose credentials cannot be read at once, leaving its rooms behind" do
    %{user: user} = create_user_with_profile()
    unreadable = :crypto.strong_rand_bytes(40)
    integration = insert(:zoom_video_integration, user: user, access_token_encrypted: unreadable)

    meeting =
      insert_meeting_for_user(user, %{
        video_integration_id: integration.id,
        video_provider: "zoom",
        video_room_id: "left-behind"
      })

    {:ok, _soft} = VideoIntegrationQueries.soft_delete(integration)
    assert {:error, :requires_reencryption, _row} = VideoIntegrationQueries.get(integration.id)

    assert :ok =
             perform_job(VideoIntegrationDisconnectWorker, %{"integration_id" => integration.id})

    assert Repo.reload(integration) == nil
    assert Repo.reload!(meeting).video_room_id == "left-behind"
  end

  test "keeps a reconnect that lands mid-drain, even though the purge acted on a stale read" do
    %{user: user} = create_user_with_profile()
    integration = insert(:zoom_video_integration, user: user, oauth_scope: @zoom_scope)

    meeting =
      insert_meeting_for_user(user, %{
        video_integration_id: integration.id,
        video_provider: "zoom",
        video_room_id: "777"
      })

    {:ok, _soft} = VideoIntegrationQueries.soft_delete(integration)

    stub(ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

    # The reconnect commits while the provider call for the only room in this
    # batch is in flight — after `perform/1`'s up-front guard already passed,
    # and before `purge/3` runs.
    expect(HTTPClientMock, :request, fn :delete, _url, _body, _headers, _opts ->
      {:ok, fetched} = VideoIntegrationQueries.get(integration.id)

      {:ok, _reconnected} =
        VideoIntegrationQueries.update_credentials(fetched, %{is_active: true})

      {:ok, %Req.Response{status: 204, body: ""}}
    end)

    assert :ok =
             perform_job(VideoIntegrationDisconnectWorker, %{"integration_id" => integration.id})

    # The room delete itself still happened (it raced ahead of the reconnect),
    # but the reconnected row must not be purged out from under the user.
    refute Repo.reload!(meeting).video_room_id
    assert {:ok, still_there} = VideoIntegrationQueries.get(integration.id)
    assert still_there.is_active
  end

  defp talk_ocs(data),
    do: Jason.encode!(%{"ocs" => %{"meta" => %{"status" => "ok"}, "data" => data}})
end
