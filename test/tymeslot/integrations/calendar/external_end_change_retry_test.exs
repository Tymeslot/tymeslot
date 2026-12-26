defmodule Tymeslot.Integrations.Calendar.ExternalEndChangeRetryTest do
  @moduledoc """
  A host changes a booking's end in their own calendar, and the job that tells
  its guests, or the one that moves its video room, cannot be queued: the
  booking keeps its old end, and the sync does not advance past the change, so
  that the next one follows and announces it.

  Outlook's reads are covered in `Outlook.DeltaSyncReconciliationTest` and
  `Outlook.GraphSubscriptionTest`.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :meetings
  @moduletag :integration

  import Mox
  import Tymeslot.CalDAVMissingBookingHelpers
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Phoenix.PubSub
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SyncGoogleCalendarWorker
  alias Tymeslot.Workers.VideoSyncWorker

  setup :verify_on_exit!

  @google_event "booked-evt-1"

  describe "a booking in a Google calendar" do
    setup do
      TestMocks.setup_all_mocks()

      integration = insert(:calendar_integration, provider: "google", google_sync_token: "old")
      start_time = DateTime.add(DateTime.utc_now(:second), 10, :day)

      meeting =
        insert(:meeting,
          organizer_user_id: integration.user_id,
          calendar_integration_id: integration.id,
          provider_event_id: @google_event,
          calendar_sync_status: :externally_modified,
          start_time: start_time,
          end_time: DateTime.add(start_time, 30, :minute),
          duration: 30,
          video_room_id: "room-1"
        )

      %{integration: integration, meeting: Repo.reload!(meeting)}
    end

    for worker <- [EmailWorker, VideoSyncWorker] do
      test "keeps its end when #{inspect(worker)} cannot be queued, and follows at the next sync",
           ctx do
        new_end = DateTime.add(ctx.meeting.start_time, 90, :minute)

        JobRefusal.with_refused_inserts(JobRefusal.worker(unquote(worker)), :unavailable, fn ->
          assert {:error, :end_change_not_followed} = sync_google(ctx, new_end)
        end)

        assert Repo.reload!(ctx.meeting) == ctx.meeting
        assert Repo.reload!(ctx.integration).google_sync_token == "old"
        refute_enqueued(worker: EmailWorker)
        refute_enqueued(worker: VideoSyncWorker)

        assert :ok = sync_google(ctx, new_end)

        assert_followed(ctx.meeting, new_end)
        assert Repo.reload!(ctx.integration).google_sync_token == "new"
      end
    end
  end

  describe "a booking in a CalDAV calendar" do
    setup do
      with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
      with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
      :ok
    end

    # Tier 1 reads what changed since its sync token, tier 2 everything once
    # its CTag has changed; neither reads the event again past its token.
    for tier <- [1, 2] do
      test "keeps its end when the notice cannot be queued, and follows at the next sync, on tier #{tier}" do
        integration = integration(unquote(tier))
        booked = booking(integration, path1())
        event = {"#{path1()}#{booking_uid()}.ics", ical_of(booked)}
        event_end = booked.end_time
        meeting = shorten(booked)

        serve(%{resources: %{path1() => [event]}, deltas: %{path1() => %{changed: [event]}}})

        JobRefusal.with_refused_inserts(JobRefusal.worker(EmailWorker), :unavailable, fn ->
          assert {:error, :end_change_not_followed} = sync(integration)
        end)

        assert Repo.reload!(meeting) == meeting
        refute_enqueued(worker: VideoSyncWorker)

        # The other calendar is read all the same, and the owner is not told
        # of a failure that is not their calendar's.
        assert tokens(integration) == %{path1() => "old", path2() => "new"}
        assert Repo.reload!(integration).sync_error == nil

        assert :ok = sync(integration)

        assert_followed(meeting, event_end)
        assert tokens(integration) == %{path1() => "new", path2() => "new"}
      end

      test "counts a forced full read as done, and follows the end at the next sync, on tier #{tier}" do
        integration = integration(unquote(tier))
        booked = booking(integration, path1())
        event = {"#{path1()}#{booking_uid()}.ics", ical_of(booked)}
        event_end = booked.end_time
        meeting = shorten(booked)
        serve(%{resources: %{path1() => [event]}})
        PubSub.subscribe(Tymeslot.PubSub, "calendar_events:#{integration.user_id}")

        JobRefusal.with_refused_inserts(JobRefusal.worker(EmailWorker), :unavailable, fn ->
          assert {:error, :end_change_not_followed} =
                   sync(integration, %{"force_full_fetch" => true})
        end)

        assert Repo.reload!(meeting) == meeting
        assert %DateTime{} = Repo.reload!(integration).last_full_sync_at
        # Without its token, a calendar is read in full again.
        assert tokens(integration) == %{}
        integration_id = integration.id
        assert_received {:calendar_sync_complete, _user_id, ^integration_id}

        assert :ok = sync(integration)
        assert_followed(meeting, event_end)
      end
    end
  end

  # The event still shows the end the booking had.
  defp shorten(meeting) do
    end_time = DateTime.add(meeting.start_time, 30, :minute)

    meeting
    |> Repo.reload!()
    |> Changeset.change(
      end_time: end_time,
      seen_calendar_end_time: end_time,
      duration: 30,
      video_room_id: "room-1"
    )
    |> Repo.update!()
    |> Repo.reload!()
  end

  defp assert_followed(meeting, new_end) do
    followed = Repo.reload!(meeting)
    assert followed.end_time == new_end
    assert followed.seen_calendar_end_time == new_end
    assert followed.calendar_sync_status == nil
    assert followed.ical_sequence == meeting.ical_sequence + 1

    assert [%{args: %{"action" => "send_end_change_emails", "meeting_id" => told}}] =
             all_enqueued(worker: EmailWorker)

    assert told == meeting.id

    assert_enqueued(
      worker: VideoSyncWorker,
      args: %{"meeting_id" => meeting.id, "action" => "update"}
    )
  end

  defp sync_google(%{integration: integration, meeting: meeting}, end_time) do
    event = %{
      "id" => @google_event,
      "iCalUID" => @google_event,
      "status" => "confirmed",
      "summary" => "Booked meeting",
      "start" => %{"dateTime" => DateTime.to_iso8601(meeting.start_time)},
      "end" => %{"dateTime" => DateTime.to_iso8601(end_time)}
    }

    expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
      {:ok, %{events: [event], next_sync_token: "new"}}
    end)

    perform_job(SyncGoogleCalendarWorker, %{"calendar_integration_id" => integration.id})
  end
end
