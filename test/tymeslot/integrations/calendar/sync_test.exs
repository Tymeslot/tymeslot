defmodule Tymeslot.Integrations.Calendar.SyncTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :integrations
  @moduletag :unit

  import Mox

  alias Tymeslot.Integrations.Calendar.CalendarEvent
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventQueries
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    :ok
  end

  describe "reconcile/4 with :deleted signal" do
    test "sets calendar_sync_status to 'externally_deleted' and auto-cancels the meeting" do
      integration = insert(:calendar_integration)

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: "evt-abc-123"
        )

      assert :ok = Sync.reconcile(integration.id, "evt-abc-123", nil, :deleted)

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      assert updated.calendar_sync_status == :externally_deleted
      assert updated.status == :cancelled
      assert %DateTime{} = updated.cancelled_at
      assert updated.cancellation_reason == "Cancelled externally via calendar sync"
    end

    test "does not cancel an already cancelled meeting" do
      integration = insert(:calendar_integration)

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: "evt-cancelled-1",
          status: :cancelled,
          cancelled_at: DateTime.utc_now(:second)
        )

      assert :ok = Sync.reconcile(integration.id, "evt-cancelled-1", nil, :deleted)

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      # A cancelled meeting's slot is void: we deleted its provider event
      # ourselves, so the absence is expected and must not be mislabelled.
      assert updated.calendar_sync_status == nil
      # Status remains cancelled, no double-cancel
      assert updated.status == :cancelled
      assert updated.cancelled_at == meeting.cancelled_at
    end

    test "does not cancel a completed meeting" do
      integration = insert(:calendar_integration)

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: "evt-completed-1",
          status: :completed
        )

      assert :ok = Sync.reconcile(integration.id, "evt-completed-1", nil, :deleted)

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      # A completed meeting is no longer interactive, so it never expects a
      # provider event either: nothing is left to flag or act on.
      assert updated.calendar_sync_status == nil
      # Status remains completed
      assert updated.status == :completed
    end

    test "does not cancel a confirmed meeting with a pending reschedule request, and does not mislabel its sync status" do
      integration = insert(:calendar_integration)

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: "evt-resched-pending-1",
          status: :confirmed,
          reschedule_requested_at: DateTime.utc_now(:second)
        )

      assert :ok = Sync.reconcile(integration.id, "evt-resched-pending-1", nil, :deleted)

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      # We deleted the provider event ourselves when the reschedule was
      # requested — its absence is expected, not an external deletion.
      assert updated.calendar_sync_status == nil
      assert updated.status == :confirmed
      assert updated.cancelled_at == nil

      assert all_enqueued(worker: EmailWorker) == []
    end

    test "does not cancel a meeting with the legacy reschedule_requested status" do
      integration = insert(:calendar_integration)

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: "evt-resched-legacy-1",
          status: :reschedule_requested
        )

      assert :ok = Sync.reconcile(integration.id, "evt-resched-legacy-1", nil, :deleted)

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      assert updated.calendar_sync_status == nil
      assert updated.status == :reschedule_requested
      assert updated.cancelled_at == nil

      assert all_enqueued(worker: EmailWorker) == []
    end
  end

  describe "reconcile/4 with :modified signal" do
    test "sets calendar_sync_status to 'externally_modified' without cancelling" do
      integration = insert(:calendar_integration)

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: "evt-xyz-456"
        )

      assert :ok = Sync.reconcile(integration.id, "evt-xyz-456", nil, :modified)

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      assert updated.calendar_sync_status == :externally_modified
      # Meeting status unchanged — :modified does not cancel
      assert updated.status == meeting.status
    end

    test "does not mislabel a meeting with a pending reschedule request as externally modified" do
      integration = insert(:calendar_integration)

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: "evt-resched-pending-modified-1",
          status: :confirmed,
          reschedule_requested_at: DateTime.utc_now(:second)
        )

      assert :ok =
               Sync.reconcile(integration.id, "evt-resched-pending-modified-1", nil, :modified)

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      # We deleted the provider event ourselves when the reschedule was
      # requested — a lingering async edit signal for it must not be
      # mislabelled as an external modification of a live event.
      assert updated.calendar_sync_status == nil
      assert updated.status == :confirmed
    end
  end

  describe "reconcile/4 for a meeting whose slot has elapsed" do
    test "does not flag a confirmed meeting that has already happened" do
      integration = insert(:calendar_integration)

      meeting = insert_elapsed_meeting(integration, "evt-elapsed-modified-1")

      assert :ok = Sync.reconcile(integration.id, "evt-elapsed-modified-1", nil, :modified)

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      assert updated.calendar_sync_status == nil
      assert all_enqueued(worker: EmailWorker) == []
    end

    test "does not cancel a confirmed meeting that has already happened" do
      integration = insert(:calendar_integration)

      meeting = insert_elapsed_meeting(integration, "evt-elapsed-deleted-1")

      assert :ok = Sync.reconcile(integration.id, "evt-elapsed-deleted-1", nil, :deleted)

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      assert updated.calendar_sync_status == nil
      assert updated.status == :confirmed
      assert updated.cancelled_at == nil
      assert all_enqueued(worker: EmailWorker) == []
    end

    test "still flags a meeting that is currently under way" do
      integration = insert(:calendar_integration)
      now = DateTime.utc_now(:second)

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: "evt-in-progress-1",
          status: :confirmed,
          start_time: DateTime.add(now, -15, :minute),
          end_time: DateTime.add(now, 15, :minute)
        )

      assert :ok = Sync.reconcile(integration.id, "evt-in-progress-1", nil, :modified)

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      assert updated.calendar_sync_status == :externally_modified
    end

    defp insert_elapsed_meeting(integration, provider_event_id) do
      start_time = DateTime.add(DateTime.utc_now(:second), -30, :day)

      insert(:meeting,
        calendar_integration_id: integration.id,
        provider_event_id: provider_event_id,
        status: :confirmed,
        start_time: start_time,
        end_time: DateTime.add(start_time, 30, :minute)
      )
    end
  end

  describe "reconcile/4 idempotency" do
    test "does not write to the DB when status already matches the incoming signal" do
      integration = insert(:calendar_integration)

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: "evt-idem-789",
          calendar_sync_status: :externally_deleted
        )

      assert :ok = Sync.reconcile(integration.id, "evt-idem-789", nil, :deleted)

      {:ok, after_second_call} = MeetingQueries.get_meeting(meeting.id)

      # Status unchanged
      assert after_second_call.calendar_sync_status == :externally_deleted

      # updated_at should not have advanced (no DB write occurred)
      assert after_second_call.updated_at == meeting.updated_at
    end

    test "does not send duplicate email when :modified signal arrives twice" do
      integration = insert(:calendar_integration)

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: "evt-dup-email-1",
          calendar_sync_status: nil
        )

      # First call: sets status and sends notification
      assert :ok = Sync.reconcile(integration.id, "evt-dup-email-1", nil, :modified)

      {:ok, after_first} = MeetingQueries.get_meeting(meeting.id)
      assert after_first.calendar_sync_status == :externally_modified
      first_updated_at = after_first.updated_at

      # Second call: status already matches, should be a no-op
      assert :ok = Sync.reconcile(integration.id, "evt-dup-email-1", nil, :modified)

      {:ok, after_second} = MeetingQueries.get_meeting(meeting.id)
      assert after_second.calendar_sync_status == :externally_modified
      # updated_at should NOT have changed — no DB write, no email
      assert after_second.updated_at == first_updated_at
    end

    test "does not re-cancel when :deleted signal arrives twice" do
      integration = insert(:calendar_integration)

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: "evt-dup-cancel-1",
          calendar_sync_status: nil
        )

      # First call: sets status and cancels
      assert :ok = Sync.reconcile(integration.id, "evt-dup-cancel-1", nil, :deleted)

      {:ok, after_first} = MeetingQueries.get_meeting(meeting.id)
      assert after_first.calendar_sync_status == :externally_deleted
      assert after_first.status == :cancelled
      first_updated_at = after_first.updated_at

      # Second call: already deleted, should be a no-op
      assert :ok = Sync.reconcile(integration.id, "evt-dup-cancel-1", nil, :deleted)

      {:ok, after_second} = MeetingQueries.get_meeting(meeting.id)
      assert after_second.updated_at == first_updated_at
    end
  end

  describe "reconcile/4 UID fallback" do
    test "finds meeting by uid when provider_event_id is nil" do
      integration = insert(:calendar_integration)
      uid = "caldav-uid-#{System.unique_integer([:positive])}"

      meeting =
        insert(:meeting,
          calendar_uid: uid,
          calendar_integration_id: integration.id,
          provider_event_id: nil
        )

      assert :ok = Sync.reconcile(integration.id, nil, uid, :deleted)

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      assert updated.calendar_sync_status == :externally_deleted
    end

    test "falls back to uid when the provider_event_id is present but matches nothing" do
      integration = insert(:calendar_integration)
      uid = "caldav-uid-#{System.unique_integer([:positive])}"

      meeting =
        insert(:meeting,
          calendar_uid: uid,
          calendar_integration_id: integration.id,
          provider_event_id: nil
        )

      # A CalDAV cache row offers its href as the provider event id. No
      # meeting carries that href, so the lookup must fall back to the UID
      # rather than giving up on the first miss.
      assert :ok = Sync.reconcile(integration.id, "/cal/primary/#{uid}.ics", uid, :deleted)

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      assert updated.calendar_sync_status == :externally_deleted
    end
  end

  describe "reconcile/4 not-found behaviour" do
    test "returns :ok without error when no meeting matches the provider_event_id" do
      integration = insert(:calendar_integration)

      assert :ok = Sync.reconcile(integration.id, "no-such-event-id", nil, :deleted)
    end

    test "returns :ok without error when no meeting matches the uid" do
      integration = insert(:calendar_integration)

      assert :ok = Sync.reconcile(integration.id, nil, "no-such-uid", :deleted)
    end

    test "returns :ok without error when both provider_event_id and uid are nil" do
      integration = insert(:calendar_integration)

      assert :ok = Sync.reconcile(integration.id, nil, nil, :deleted)
    end
  end

  describe "reconcile_deletions/3" do
    test "deletes the cache row by uid and reconciles the linked meeting" do
      integration = insert(:calendar_integration)

      insert(:provider_calendar_event,
        calendar_integration: integration,
        uid: "del-uid-1",
        provider_event_id: "del-evt-1"
      )

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: "del-evt-1"
        )

      assert :ok =
               Sync.reconcile_deletions(integration, [
                 %{provider_event_id: "del-evt-1", uid: "del-uid-1"}
               ])

      assert {:error, :not_found} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "del-uid-1")

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      assert updated.calendar_sync_status == :externally_deleted
      assert updated.status == :cancelled
    end

    test "falls back to provider_event_id for the cache delete when uid is nil" do
      integration = insert(:calendar_integration)

      insert(:provider_calendar_event,
        calendar_integration: integration,
        uid: "del-uid-2",
        provider_event_id: "del-evt-2"
      )

      assert :ok =
               Sync.reconcile_deletions(integration, [
                 %{provider_event_id: "del-evt-2", uid: nil}
               ])

      assert {:error, :not_found} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "del-uid-2")
    end

    test "a deleted series master takes its occurrences' cache rows with it" do
      integration = insert(:calendar_integration)

      for {uid, instance_id} <- [
            {"series@google.com_20260504T080000Z", "master1_20260504T080000Z"},
            {"series@google.com_20260511T080000Z", "master1_20260511T080000Z"}
          ] do
        insert(:provider_calendar_event,
          calendar_integration: integration,
          uid: uid,
          provider_event_id: instance_id,
          recurring_event_id: "master1"
        )
      end

      insert(:provider_calendar_event,
        calendar_integration: integration,
        uid: "single@google.com",
        provider_event_id: "single1"
      )

      assert :ok =
               Sync.reconcile_deletions(integration, [
                 %{provider_event_id: "master1", uid: "series@google.com"}
               ])

      for uid <- ["series@google.com_20260504T080000Z", "series@google.com_20260511T080000Z"] do
        assert {:error, :not_found} = ProviderCalendarEventQueries.get_by_uid(integration.id, uid)
      end

      assert {:ok, _single} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "single@google.com")
    end

    test "delete_cache: false reconciles without touching the cache row" do
      integration = insert(:calendar_integration)

      insert(:provider_calendar_event,
        calendar_integration: integration,
        uid: "del-uid-3",
        provider_event_id: "del-evt-3"
      )

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: "del-evt-3"
        )

      assert :ok =
               Sync.reconcile_deletions(
                 integration,
                 [%{provider_event_id: "del-evt-3", uid: "del-uid-3"}],
                 delete_cache: false
               )

      assert {:ok, _event} = ProviderCalendarEventQueries.get_by_uid(integration.id, "del-uid-3")

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      assert updated.calendar_sync_status == :externally_deleted
    end

    test "returns :ok for an empty ref list" do
      integration = insert(:calendar_integration)
      assert :ok = Sync.reconcile_deletions(integration, [])
    end

    test "a batch deletes every cache row and reconciles every linked meeting" do
      integration = insert(:calendar_integration)

      refs =
        for n <- 1..5 do
          insert(:provider_calendar_event,
            calendar_integration: integration,
            uid: "batch-uid-#{n}",
            provider_event_id: "batch-evt-#{n}"
          )

          %{provider_event_id: "batch-evt-#{n}", uid: "batch-uid-#{n}"}
        end

      meetings =
        for n <- 1..5 do
          insert(:meeting,
            calendar_integration_id: integration.id,
            provider_event_id: "batch-evt-#{n}"
          )
        end

      assert :ok = Sync.reconcile_deletions(integration, refs)

      # Assert on the rejects rather than inside a loop, so an empty or
      # short-circuiting collection cannot pass for success.
      assert Enum.reject(refs, fn ref ->
               ProviderCalendarEventQueries.get_by_uid(integration.id, ref.uid) ==
                 {:error, :not_found}
             end) == []

      assert Enum.reject(meetings, fn meeting ->
               {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
               updated.calendar_sync_status == :externally_deleted
             end) == []
    end

    test "uid-only refs still find their meetings, as CalDAV deletions need" do
      # A CalDAV event carries an href in provider_event_id while the meeting
      # it mirrors has no provider event ID at all and is reachable only by
      # uid. A batched lookup that matched on provider_event_id alone would
      # silently stop reconciling every CalDAV deletion.
      integration = insert(:calendar_integration)

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: nil,
          calendar_uid: "caldav-uid-1"
        )

      assert :ok =
               Sync.reconcile_deletions(integration, [
                 %{provider_event_id: nil, uid: "caldav-uid-1"}
               ])

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      assert updated.calendar_sync_status == :externally_deleted
    end

    test "a repeated ref and two refs naming one meeting both reconcile cleanly" do
      # Batching lets one meeting be named twice (by its uid and by its
      # provider event id arriving as separate deletions) and lets the same
      # ref appear twice. Neither may raise or leave the meeting half-handled.
      integration = insert(:calendar_integration)

      insert(:provider_calendar_event,
        calendar_integration: integration,
        uid: "dup-uid-1",
        provider_event_id: "dup-evt-1"
      )

      meeting =
        insert(:meeting,
          calendar_integration_id: integration.id,
          provider_event_id: "dup-evt-1",
          calendar_uid: "dup-uid-1"
        )

      assert :ok =
               Sync.reconcile_deletions(integration, [
                 %{provider_event_id: "dup-evt-1", uid: nil},
                 %{provider_event_id: nil, uid: "dup-uid-1"},
                 %{provider_event_id: "dup-evt-1", uid: nil}
               ])

      assert {:error, :not_found} =
               ProviderCalendarEventQueries.get_by_uid(integration.id, "dup-uid-1")

      {:ok, updated} = MeetingQueries.get_meeting(meeting.id)
      assert updated.calendar_sync_status == :externally_deleted
      assert updated.status == :cancelled
    end
  end

  describe "refuse_empty_over_populated/4" do
    setup do
      integration = insert(:calendar_integration)

      insert(:provider_calendar_event,
        calendar_integration: integration,
        role: "busy_only",
        start_at: ~U[2026-06-15 10:00:00Z],
        end_at: ~U[2026-06-15 11:00:00Z]
      )

      %{integration: integration, june: {~U[2026-06-01 00:00:00Z], ~U[2026-06-30 23:59:59Z]}}
    end

    test "refuses an empty read over rows the window holds", %{integration: i, june: june} do
      assert {:error, :empty_feed_with_populated_cache} =
               Sync.refuse_empty_over_populated(i, nil, [], june)

      assert {:error, :empty_feed_with_populated_cache} =
               Sync.refuse_empty_over_populated(i, "busy_only", [], june)
    end

    test "lets an empty read through where nothing would be lost", %{integration: i, june: june} do
      assert :ok = Sync.refuse_empty_over_populated(i, "display_only", [], june)

      assert :ok =
               Sync.refuse_empty_over_populated(
                 i,
                 nil,
                 [],
                 {~U[2026-07-01 00:00:00Z], ~U[2026-07-31 23:59:59Z]}
               )
    end

    test "lets an empty read through over rows kept while the calendar was off, until a sync completes",
         %{integration: i, june: june} do
      Repo.update_all(ProviderCalendarEventSchema,
        set: [synced_at: ~U[2026-06-01 08:00:00.000000Z]]
      )

      switched_on = %{i | switched_on_at: ~U[2026-06-02 08:00:00.000000Z]}
      synced_at = &%{switched_on | last_external_sync_at: &1}

      assert :ok = Sync.refuse_empty_over_populated(synced_at.(nil), "busy_only", [], june)

      assert :ok =
               Sync.refuse_empty_over_populated(
                 synced_at.(~U[2026-06-01 08:00:01Z]),
                 "busy_only",
                 [],
                 june
               )

      # A completed sync may have found the rows unchanged and left them.
      assert {:error, :empty_feed_with_populated_cache} =
               Sync.refuse_empty_over_populated(
                 synced_at.(~U[2026-06-02 08:00:05Z]),
                 "busy_only",
                 [],
                 june
               )

      # Read since, by a cycle that then failed.
      Repo.update_all(ProviderCalendarEventSchema,
        set: [synced_at: ~U[2026-06-02 08:00:03.000000Z]]
      )

      assert {:error, :empty_feed_with_populated_cache} =
               Sync.refuse_empty_over_populated(synced_at.(nil), "busy_only", [], june)
    end

    test "lets any non-empty read through", %{integration: i, june: june} do
      event = %CalendarEvent{
        uid: "kept",
        calendar_integration_id: i.id,
        provider: "caldav",
        provider_calendar_id: "default",
        all_day: false,
        synced_at: DateTime.utc_now()
      }

      assert :ok = Sync.refuse_empty_over_populated(i, nil, [event], june)
    end
  end

  test "window/1 reads the same span back and forward around now" do
    now = ~U[2026-10-09 12:00:00Z]
    {from, to} = Sync.window(now)

    assert DateTime.diff(now, from, :day) == Sync.window_past_days()
    assert DateTime.diff(to, now, :day) == Sync.window_past_days()
  end
end
