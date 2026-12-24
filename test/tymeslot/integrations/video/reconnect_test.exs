defmodule Tymeslot.Integrations.Video.ReconnectTest do
  @moduledoc """
  A proven reconnect resets the integration's health row and catches its rooms
  up on the changes they missed while it needed reconnecting: live bookings'
  rooms are updated, released bookings' rooms deleted, and only when the row
  was flagged and its provider keeps the booking's time on the room. Whatever
  the provider, upcoming bookings without a room get one.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :integrations
  @moduletag :video

  import Tymeslot.WorkerTestHelpers, only: [insert_unhealthy_health_row: 3]

  alias Ecto.Changeset
  alias Tymeslot.Integrations.HealthCheck
  alias Tymeslot.Integrations.Video.Reconnect
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Workers.IntegrationHealthWorker
  alias Tymeslot.Workers.VideoRoomWorker
  alias Tymeslot.Workers.VideoSyncWorker

  setup do
    %{user: insert(:user)}
  end

  test "queues an update for live bookings and a delete for released ones", %{user: user} do
    integration = insert(:video_integration, user: user, provider: "zoom", needs_reauth: true)

    live = room(integration, 1)
    pending = room(integration, 2, status: :pending)
    cancelled = room(integration, 3, status: :cancelled)
    expired = room(integration, 4, status: :expired)
    room(integration, -3)

    assert {:ok, updated} = Reconnect.save(integration, %{access_token: "new-token"})

    refute updated.needs_reauth
    assert queued("update") == Enum.sort([live.id, pending.id])
    assert queued("delete") == Enum.sort([cancelled.id, expired.id])
  end

  describe "bookings without a room" do
    # Google Meet and Whereby rooms are never updated on a reschedule, so the
    # catch-up of existing rooms leaves them out.
    for provider <- ~w(zoom teams google_meet nextcloud_talk whereby) do
      test "get one created when #{provider} is reconnected", %{user: user} do
        integration =
          insert(:video_integration, user: user, provider: unquote(provider), needs_reauth: true)

        missing = room(integration, 1, video_room_id: nil)

        assert {:ok, _updated} = Reconnect.save(integration, %{name: "Reconnected"})

        assert rooms_to_create() == [missing.id]
      end
    end

    test "get one too when the integration was switched off, not flagged", %{user: user} do
      integration = insert(:video_integration, user: user, provider: "zoom", is_active: false)
      missing = room(integration, 1, video_room_id: nil)

      assert {:ok, _updated} = Reconnect.save(integration, %{is_active: true})

      assert rooms_to_create() == [missing.id]
    end

    test "are left alone when over, released, or on another integration", %{user: user} do
      integration = insert(:video_integration, user: user, provider: "zoom", needs_reauth: true)
      other = insert(:video_integration, user: user, provider: "teams")

      room(integration, -1, video_room_id: nil)
      room(integration, 1, video_room_id: nil, status: :cancelled)
      room(integration, 2)
      room(other, 3, video_room_id: nil)

      assert {:ok, _updated} = Reconnect.save(integration, %{access_token: "new-token"})

      assert rooms_to_create() == []
    end
  end

  describe "health" do
    test "a saved reconnect clears the unhealthy badge and queues a probe", %{user: user} do
      integration = insert(:video_integration, user: user, provider: "nextcloud_talk")
      insert_unhealthy_health_row(user, :video, integration.id)
      assert video_health(user, integration.id).status == :unhealthy

      assert {:ok, _updated} = Reconnect.save(integration, %{access_token: "new-token"})

      assert video_health(user, integration.id) == nil

      assert_enqueued(
        worker: IntegrationHealthWorker,
        args: %{"type" => "video", "integration_id" => integration.id}
      )
    end

    test "a refused save leaves the health row unhealthy", %{user: user} do
      integration = insert(:video_integration, user: user, provider: "nextcloud_talk")
      insert_unhealthy_health_row(user, :video, integration.id)

      assert {:error, %Changeset{}} = Reconnect.save(integration, %{name: nil})

      assert video_health(user, integration.id).status == :unhealthy
      refute_enqueued(worker: IntegrationHealthWorker)
    end
  end

  test "a saved reconnect is reported, a refused one is not", %{user: user} do
    integration = insert(:video_integration, user: user, provider: "zoom", needs_reauth: true)
    ref = TelemetryCapture.attach([[:tymeslot, :integration, :reconnected]])

    assert {:error, %Changeset{}} = Reconnect.save(integration, %{name: nil})
    refute_received {[:tymeslot, :integration, :reconnected], ^ref, _, _}

    assert {:ok, _updated} = Reconnect.save(integration, %{access_token: "new-token"})

    assert_received {[:tymeslot, :integration, :reconnected], ^ref, %{count: 1},
                     %{kind: :video, provider: :zoom}}
  end

  test "queues nothing for an integration that was not flagged", %{user: user} do
    integration = insert(:video_integration, user: user, provider: "zoom")
    room(integration, 1)

    assert {:ok, _updated} = Reconnect.save(integration, %{access_token: "new-token"})

    refute_enqueued(worker: VideoSyncWorker)
  end

  test "queues nothing for a provider whose rooms are only links", %{user: user} do
    integration =
      insert(:video_integration, user: user, provider: "google_meet", needs_reauth: true)

    room(integration, 1)

    assert {:ok, updated} = Reconnect.save(integration, %{access_token: "new-token"})

    refute updated.needs_reauth
    refute_enqueued(worker: VideoSyncWorker)
  end

  test "catches up a row flagged after the integration was read", %{user: user} do
    integration = insert(:video_integration, user: user, provider: "nextcloud_talk")
    meeting = room(integration, 1)
    Repo.update!(Changeset.change(Repo.reload!(integration), needs_reauth: true))

    assert {:ok, _updated} = Reconnect.save(integration, %{client_secret: "New-App-Password"})

    refute Repo.reload!(integration).needs_reauth
    assert queued("update") == [meeting.id]
  end

  test "queues nothing when the write is refused", %{user: user} do
    integration = insert(:video_integration, user: user, provider: "zoom", needs_reauth: true)
    room(integration, 1)

    assert {:error, %Changeset{}} = Reconnect.save(integration, %{name: nil})

    refute_enqueued(worker: VideoSyncWorker)
    assert Repo.reload!(integration).needs_reauth
  end

  test "says so when it catches up only the first rooms", %{user: user} do
    LogCapture.attach()
    integration = insert(:video_integration, user: user, provider: "zoom", needs_reauth: true)
    now = DateTime.utc_now(:second)

    Repo.insert_all(
      MeetingSchema,
      for minutes <- 1..501 do
        start_time = DateTime.add(now, minutes, :hour)

        :meeting
        |> build(
          organizer_user_id: user.id,
          video_integration_id: integration.id,
          video_room_id: "room-#{minutes}",
          start_time: start_time,
          end_time: DateTime.add(start_time, 30, :minute),
          inserted_at: now,
          updated_at: now
        )
        |> Map.take(MeetingSchema.__schema__(:fields))
        |> Map.delete(:id)
      end
    )

    assert {:ok, _updated} = Reconnect.save(integration, %{access_token: "new-token"})

    event = LogCapture.await_log("caught up only the first rooms")
    assert %{integration_id: id, limit: 500} = LogCapture.user_metadata(event)
    assert id == integration.id
    assert length(all_enqueued(worker: VideoSyncWorker)) == 500
  end

  # A meeting holding one of `integration`'s rooms, starting `offset_days` from
  # now.
  defp room(integration, offset_days, overrides \\ []) do
    start_time = DateTime.add(DateTime.utc_now(:second), offset_days, :day)

    insert(
      :meeting,
      Keyword.merge(
        [
          organizer_user_id: integration.user_id,
          video_integration_id: integration.id,
          video_provider: integration.provider,
          video_room_id: "room-#{System.unique_integer([:positive])}",
          start_time: start_time,
          end_time: DateTime.add(start_time, 30, :minute)
        ],
        overrides
      )
    )
  end

  defp queued(action) do
    [worker: VideoSyncWorker, args: %{"action" => action}]
    |> all_enqueued()
    |> Enum.map(& &1.args["meeting_id"])
    |> Enum.sort()
  end

  defp rooms_to_create,
    do: Enum.map(all_enqueued(worker: VideoRoomWorker), & &1.args["meeting_id"])

  # The row the dashboard reads; `nil` once the integration is no longer unhealthy.
  defp video_health(user, integration_id),
    do: HealthCheck.health_states_for_user(user.id).video[integration_id]
end
