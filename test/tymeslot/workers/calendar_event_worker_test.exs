defmodule Tymeslot.Workers.CalendarEventWorkerTest do
  use Tymeslot.DataCase, async: true

  @moduletag :workers

  use Oban.Testing, repo: Tymeslot.Repo
  import ExUnit.CaptureLog
  import Mox
  import Tymeslot.Factory
  import Tymeslot.WorkerTestHelpers

  alias Ecto.UUID
  alias Tymeslot.Availability.Cache
  alias Tymeslot.Integrations.Calendar.CalendarEventScheduler
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!
  setup {CalDAVAccountStub, :stub_without_events}

  describe "perform/1 - create action" do
    test "successfully creates a calendar event" do
      %{integration: integration, meeting: meeting} = setup_calendar_scenario()

      # Mock the event creation and post-creation integration info fetch
      # Note: get_booking_integration_info is called AFTER create_event succeeds
      # to persist which calendar was used
      expect_calendar_create_success(integration.id)

      assert :ok =
               perform_job(CalendarEventWorker, %{
                 "action" => "create",
                 "meeting_id" => meeting.id
               })

      # Verify meeting was updated with integration info
      updated_meeting = Repo.get(MeetingSchema, meeting.id)
      assert updated_meeting.calendar_integration_id == integration.id
      assert updated_meeting.calendar_path == "primary"
    end

    test "invalidates the organiser's availability cache after a successful create" do
      %{integration: integration, meeting: meeting} = setup_calendar_scenario()
      expect_calendar_create_success(integration.id)

      cache_key =
        Cache.availability_range_key(
          meeting.organizer_user_id,
          ~D[2026-06-01],
          ~D[2026-06-30],
          "UTC",
          30,
          nil,
          nil
        )

      # Seed the cache the way a booking-page render would, so we can prove
      # the worker's post-create write clears it rather than leaving the
      # busy block computed before the event existed.
      assert "stale" == Cache.get_or_compute(cache_key, fn -> "stale" end)

      assert :ok =
               perform_job(CalendarEventWorker, %{
                 "action" => "create",
                 "meeting_id" => meeting.id
               })

      assert "fresh" == Cache.get_or_compute(cache_key, fn -> "fresh" end)
    end

    test "handles rate limiting by snoozing with exponential backoff" do
      meeting = insert(:meeting)

      expect(Tymeslot.CalendarMock, :create_event, fn _event_data, _user_id ->
        {:error, :rate_limited}
      end)

      # First attempt - should snooze for 60 seconds (60 * attempt 1)
      assert {:snooze, snooze_seconds} =
               perform_job(
                 CalendarEventWorker,
                 %{
                   "action" => "create",
                   "meeting_id" => meeting.id
                 },
                 attempt: 1
               )

      # Rate limit snooze is min(300, 60 * attempt)
      assert snooze_seconds == 60

      # Third attempt - should snooze for 180 seconds (60 * attempt 3)
      expect(Tymeslot.CalendarMock, :create_event, fn _event_data, _user_id ->
        {:error, :rate_limited}
      end)

      assert {:snooze, snooze_seconds_3} =
               perform_job(
                 CalendarEventWorker,
                 %{
                   "action" => "create",
                   "meeting_id" => meeting.id
                 },
                 attempt: 3
               )

      assert snooze_seconds_3 == 180
    end

    test "snoozes for as long as the provider's rate limit asked" do
      meeting = insert(:meeting)

      expect(Tymeslot.CalendarMock, :create_event, fn _event_data, _user_id ->
        {:error, {:rate_limited, 45}}
      end)

      assert {:snooze, 45} =
               perform_job(CalendarEventWorker, %{
                 "action" => "create",
                 "meeting_id" => meeting.id
               })
    end

    # The provider refuses this deployment's own OAuth app until the operator
    # fixes it, after which the event is written by itself.
    test "waits out a refusal of the OAuth app without telling the owner" do
      meeting = insert(:meeting)

      stub(Tymeslot.CalendarMock, :create_event, fn _event_data, _user_id ->
        {:error, :oauth_client_rejected}
      end)

      waits =
        for waited <- [0, 4] do
          # Recorded on the job, so the job has to exist.
          job =
            persisted_job(
              CalendarEventWorker,
              %{"action" => "create", "meeting_id" => meeting.id},
              meta: %{"operator_waits" => waited, "snoozed" => waited + 11},
              unique: false
            )

          assert {:snooze, seconds} = CalendarEventWorker.perform(job)

          seconds
        end

      assert [first, fifth] = waits
      assert first in 300..360
      assert fifth in 4800..4860
      refute_enqueued(worker: EmailWorker)
    end

    test "tells the owner once the wait for the operator and the attempts are spent" do
      meeting = insert(:meeting)
      args = %{"action" => "create", "meeting_id" => meeting.id}
      waited = %{"operator_waits" => 11, "snoozed" => 11}

      stub(Tymeslot.CalendarMock, :create_event, fn _event_data, _user_id ->
        {:error, :oauth_client_rejected}
      end)

      assert {:error, reason} =
               perform_job(CalendarEventWorker, args, attempt: 4, max_attempts: 5, meta: waited)

      refute_enqueued(worker: EmailWorker)

      # The refusal is recorded where it is met, so a job failing with it is
      # not; the booking given up on has to be.
      log =
        capture_log(fn ->
          assert {:error, ^reason} =
                   perform_job(CalendarEventWorker, args,
                     attempt: 5,
                     max_attempts: 5,
                     meta: waited
                   )
        end)

      assert log =~ "JobDiscardedError"

      assert_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_calendar_sync_error", "meeting_id" => meeting.id}
      )
    end

    test "a server's outage after a long wait for the operator is still waited out" do
      meeting = insert(:meeting)

      expect(Tymeslot.CalendarMock, :create_event, fn _event_data, _user_id ->
        {:error, :circuit_open}
      end)

      assert {:snooze, _seconds} =
               perform_job(
                 CalendarEventWorker,
                 %{"action" => "create", "meeting_id" => meeting.id},
                 meta: %{"operator_waits" => 11, "snoozed" => 11}
               )
    end

    test "discards on unauthorized" do
      %{integration: integration, meeting: meeting} = setup_calendar_scenario(provider: "google")

      expect(Tymeslot.CalendarMock, :create_event, fn _event_data, _user_id ->
        {:error, {:unauthorized, sent_to(integration)}}
      end)

      assert {:discard, "Authentication failed"} =
               perform_job(CalendarEventWorker, %{
                 "action" => "create",
                 "meeting_id" => meeting.id
               })
    end

    test "discards a refused create on its first attempt and tells the owner" do
      meeting = insert(:meeting)

      expect(Tymeslot.CalendarMock, :create_event, fn _event_data, _user_id ->
        {:error, :refused}
      end)

      assert {:discard, "Calendar refused the request"} =
               perform_job(CalendarEventWorker, %{
                 "action" => "create",
                 "meeting_id" => meeting.id
               })

      assert_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_calendar_sync_error", "error_reason" => "refused"}
      )
    end

    # A read-only grant (Google's "insufficient authentication scopes") can
    # never write the event: the owner is asked to reconnect, once.
    test "flags the integration for reconnection when a write is unauthorised, emailing once" do
      %{integration: integration, meeting: meeting, user: user} =
        setup_calendar_scenario(provider: "google")

      second_meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          calendar_integration_id: integration.id,
          calendar_path: "primary",
          start_time: DateTime.add(meeting.start_time, 1, :day),
          end_time: DateTime.add(meeting.end_time, 1, :day)
        )

      expect(Tymeslot.CalendarMock, :create_event, 2, fn _event_data, _ctx ->
        {:error, {:unauthorized, sent_to(integration)}}
      end)

      for %{id: meeting_id} <- [meeting, second_meeting] do
        assert {:discard, "Authentication failed"} =
                 perform_job(CalendarEventWorker, %{
                   "action" => "create",
                   "meeting_id" => meeting_id
                 })
      end

      flagged = Repo.get!(CalendarIntegrationSchema, integration.id)
      assert flagged.needs_reauth
      assert flagged.sync_error =~ "does not allow Tymeslot to add bookings"

      assert [_one] =
               all_enqueued(
                 worker: EmailWorker,
                 args: %{
                   "action" => "send_integration_reauth_notification",
                   "integration_id" => integration.id
                 }
               )
    end

    test "tells the owner of a password calendar once its login was refused on every attempt" do
      %{integration: integration, meeting: meeting} = setup_calendar_scenario()

      expect(Tymeslot.CalendarMock, :create_event, 2, fn _event_data, _ctx ->
        {:error, {:unauthorized, sent_to(integration)}}
      end)

      args = %{"action" => "create", "meeting_id" => meeting.id}

      assert {:error, :login_refused} = perform_job(CalendarEventWorker, args, attempt: 4)
      refute_enqueued(worker: EmailWorker)

      assert {:error, :login_refused} = perform_job(CalendarEventWorker, args, attempt: 5)

      assert_enqueued(
        worker: EmailWorker,
        args: %{
          "action" => "send_calendar_sync_error",
          "meeting_id" => meeting.id,
          "error_reason" => "login_refused"
        }
      )

      refute Repo.get!(CalendarIntegrationSchema, integration.id).needs_reauth
    end

    test "sends notification on final failure" do
      meeting = insert(:meeting)

      expect(Tymeslot.CalendarMock, :create_event, fn _event_data, _user_id ->
        {:error, "Fatal server error"}
      end)

      # Final attempt is 5
      assert {:error, "Fatal server error"} =
               perform_job(
                 CalendarEventWorker,
                 %{
                   "action" => "create",
                   "meeting_id" => meeting.id
                 },
                 attempt: 5
               )

      assert_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_calendar_sync_error", "meeting_id" => meeting.id}
      )
    end
  end

  describe "perform/1 - input validation" do
    test "handles missing meeting_id" do
      # Missing meeting_id should cause an error (caught by pattern match failure)
      assert_raise FunctionClauseError, fn ->
        perform_job(CalendarEventWorker, %{"action" => "create"})
      end
    end

    test "handles malformed meeting_id (string when UUID expected)" do
      # String meeting_id that's not a valid UUID will cause a CastError in DB query
      result =
        perform_job(CalendarEventWorker, %{
          "action" => "create",
          "meeting_id" => "not-a-number"
        })

      # Worker discards jobs for non-existent meetings
      assert {:discard, "Meeting not found"} = result
    end

    test "handles negative meeting_id (invalid for binary_id)" do
      # Negative integer when binary_id (UUID) expected will cause a CastError in DB query
      result =
        perform_job(CalendarEventWorker, %{
          "action" => "create",
          "meeting_id" => -1
        })

      # Worker discards jobs for non-existent meetings
      assert {:discard, "Meeting not found"} = result
    end

    test "handles missing action" do
      meeting = insert(:meeting)

      assert_raise FunctionClauseError, fn ->
        perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id})
      end
    end

    test "handles unknown action" do
      meeting = insert(:meeting)

      assert {:discard, "Unknown action: invalid"} =
               perform_job(CalendarEventWorker, %{
                 "action" => "invalid",
                 "meeting_id" => meeting.id
               })
    end

    test "handles non-existent meeting gracefully (with valid UUID)" do
      # Use a valid UUID that doesn't exist
      non_existent_uuid = UUID.generate()

      result =
        perform_job(CalendarEventWorker, %{
          "action" => "create",
          "meeting_id" => non_existent_uuid
        })

      assert {:discard, "Meeting not found"} = result
    end

    test "handles missing calendar integration on update" do
      meeting = insert(:meeting, calendar_integration_id: nil)
      uid = meeting.calendar_uid

      # Should attempt update with nil integration_id
      expect(Tymeslot.CalendarMock, :update_event, fn ^uid, _data, meeting ->
        assert meeting.calendar_integration_id == nil
        {:error, :not_found}
      end)

      # When not found, it tries to create
      expect(Tymeslot.CalendarMock, :create_event, fn _data, _user_id ->
        {:ok, CreatedEvent.new("new-uid")}
      end)

      # persist_calendar_mapping is called after create — no integration so it returns error
      expect(Tymeslot.CalendarMock, :get_booking_integration_info, fn _meeting ->
        {:error, :not_found}
      end)

      assert :ok =
               perform_job(CalendarEventWorker, %{
                 "action" => "update",
                 "meeting_id" => meeting.id
               })
    end
  end

  describe "perform/1 - update action" do
    test "updates existing event" do
      %{meeting: meeting} = setup_calendar_scenario()
      uid = meeting.calendar_uid

      expect(Tymeslot.CalendarMock, :update_event, fn ^uid, _data, _id -> :ok end)

      assert :ok =
               perform_job(CalendarEventWorker, %{
                 "action" => "update",
                 "meeting_id" => meeting.id
               })
    end

    test "creates new event if not found during update" do
      %{integration: integration, meeting: meeting} = setup_calendar_scenario()
      uid = meeting.calendar_uid

      # Update fails with not_found
      expect(Tymeslot.CalendarMock, :update_event, fn ^uid, _data, meeting ->
        assert meeting.calendar_integration_id == integration.id
        {:error, :not_found}
      end)

      # Falls back to creating the event in the booking's own calendar
      meeting_id = meeting.id

      expect(Tymeslot.CalendarMock, :create_event, fn _data, %{id: ^meeting_id} ->
        {:ok, CreatedEvent.new("new-uid")}
      end)

      # persist_calendar_mapping is called after create to save the new UID
      expect(Tymeslot.CalendarMock, :get_booking_integration_info, fn _meeting ->
        {:ok, %{integration_id: integration.id, calendar_path: "primary"}}
      end)

      assert :ok =
               perform_job(CalendarEventWorker, %{
                 "action" => "update",
                 "meeting_id" => meeting.id
               })
    end
  end

  describe "perform/1 - organiser with no calendar to write to" do
    test "a create ends the job without retrying or emailing the owner" do
      meeting = insert(:meeting)

      expect(Tymeslot.CalendarMock, :create_event, fn _event_data, _meeting ->
        {:error, :no_calendar_client}
      end)

      # The final attempt is the one that would email the owner; with no
      # calendar there is nothing to tell them, so the email mock is never set.
      assert {:discard, reason} =
               perform_job(
                 CalendarEventWorker,
                 %{"action" => "create", "meeting_id" => meeting.id},
                 attempt: 5
               )

      assert CalendarEventWorker.expected_outcome?(reason)
    end

    test "an update ends the job without retrying" do
      %{meeting: meeting} = setup_calendar_scenario()

      expect(Tymeslot.CalendarMock, :update_event, fn _uid, _data, _meeting ->
        {:error, :no_calendar_integration}
      end)

      assert {:discard, reason} =
               perform_job(CalendarEventWorker, %{
                 "action" => "update",
                 "meeting_id" => meeting.id
               })

      assert CalendarEventWorker.expected_outcome?(reason)
    end
  end

  describe "perform/1 - update the provider cannot apply" do
    # Issue #158: iCloud reported the event missing to the update while the
    # recovery create found it present, and the job finished as a success
    # with the event never moved.
    test "fails the job rather than counting a contradicted absence as done" do
      %{meeting: meeting} = setup_calendar_scenario()

      expect(Tymeslot.CalendarMock, :update_event, 2, fn _uid, _data, _ctx ->
        {:error, :not_found}
      end)

      expect(Tymeslot.CalendarMock, :create_event, fn _data, _ctx ->
        {:error, :precondition_failed}
      end)

      assert {:error, :calendar_event_not_updatable} =
               perform_job(CalendarEventWorker, %{
                 "action" => "update",
                 "meeting_id" => meeting.id
               })
    end
  end

  # A guest picks a new time after the host has deleted the calendar, and before
  # Tymeslot has taken it off its list.
  describe "perform/1 - update of an event whose calendar was deleted" do
    test "ends the job as a failure and tells the host once" do
      %{meeting: meeting} = setup_calendar_scenario()

      stub(Tymeslot.CalendarMock, :update_event, fn _id, _data, _ctx -> {:error, :not_found} end)
      stub(Tymeslot.CalendarMock, :create_event, fn _data, _ctx -> {:error, :not_found} end)

      args = %{"action" => "update", "meeting_id" => meeting.id}

      for _run <- 1..2 do
        assert {:discard, reason} = perform_job(CalendarEventWorker, args)
        assert CalendarEventWorker.expected_outcome?(reason)
      end

      assert [%{args: notice}] = all_enqueued(worker: EmailWorker)

      assert %{
               "action" => "send_calendar_sync_error",
               "change" => "update",
               "error_reason" => "booking_calendar_unavailable"
             } = notice
    end
  end

  describe "perform/1 - delete action" do
    # Deletion is only ever scheduled once the meeting's slot has already
    # been voided (cancellation, or a pending reschedule request) — mirror
    # that here so `CalendarEventSync.delete/2`'s `expects_calendar_event?/1`
    # guard doesn't skip these as stale.
    test "deletes event" do
      %{meeting: meeting} = setup_calendar_scenario()
      {:ok, meeting} = MeetingQueries.update_meeting(meeting, %{status: :cancelled})
      uid = meeting.calendar_uid

      expect(Tymeslot.CalendarMock, :delete_event, fn ^uid, _id, _opts -> :ok end)

      assert :ok =
               perform_job(CalendarEventWorker, %{
                 "action" => "delete",
                 "meeting_id" => meeting.id
               })
    end

    test "considers not_found as success for deletion (idempotent)" do
      %{integration: integration, meeting: meeting} = setup_calendar_scenario()
      {:ok, meeting} = MeetingQueries.update_meeting(meeting, %{status: :cancelled})
      uid = meeting.calendar_uid

      expect(Tymeslot.CalendarMock, :delete_event, fn ^uid, meeting, _opts ->
        assert meeting.calendar_integration_id == integration.id
        {:error, :not_found}
      end)

      assert :ok =
               perform_job(CalendarEventWorker, %{
                 "action" => "delete",
                 "meeting_id" => meeting.id
               })
    end

    test "succeeds even if meeting not found (graceful degradation)" do
      # Meeting doesn't exist, but deletion should still succeed
      # Use a valid UUID that doesn't exist
      non_existent_uuid = UUID.generate()

      assert :ok =
               perform_job(CalendarEventWorker, %{
                 "action" => "delete",
                 "meeting_id" => non_existent_uuid
               })
    end
  end

  describe "perform/1 - idempotency and concurrency" do
    test "duplicate creation is safe (idempotent)" do
      %{integration: integration, meeting: meeting} = setup_calendar_scenario()

      # First call: switches from UUID to external ID
      expect(Tymeslot.CalendarMock, :create_event, 1, fn _event_data, _user_id ->
        {:ok, CreatedEvent.new("remote-uid-123")}
      end)

      expect(Tymeslot.CalendarMock, :get_booking_integration_info, 1, fn _user_id ->
        {:ok, %{integration_id: integration.id, calendar_path: "primary"}}
      end)

      # Second call: meeting now has "remote-uid-123", so it's an update
      expect(Tymeslot.CalendarMock, :update_event, 1, fn "remote-uid-123", _data, meeting ->
        assert meeting.calendar_integration_id == integration.id
        :ok
      end)

      # Execute twice - should not cause errors
      assert :ok =
               perform_job(CalendarEventWorker, %{
                 "action" => "create",
                 "meeting_id" => meeting.id
               })

      assert :ok =
               perform_job(CalendarEventWorker, %{
                 "action" => "create",
                 "meeting_id" => meeting.id
               })

      # Meeting should have integration info from last execution
      updated_meeting = Repo.get(MeetingSchema, meeting.id)
      assert updated_meeting.calendar_integration_id == integration.id
      assert updated_meeting.calendar_uid == "remote-uid-123"
      assert updated_meeting.uid == meeting.uid
    end
  end

  describe "perform/1 - migration safety" do
    test "handles job with unknown fields (forward compatibility)" do
      %{integration: integration, meeting: meeting} = setup_calendar_scenario()

      # Initial creation
      expect(Tymeslot.CalendarMock, :create_event, 1, fn _event_data, _user_id ->
        {:ok, CreatedEvent.new("remote-uid-future")}
      end)

      expect(Tymeslot.CalendarMock, :get_booking_integration_info, 1, fn _user_id ->
        {:ok, %{integration_id: integration.id, calendar_path: "primary"}}
      end)

      # Job contains a field from a future version
      assert :ok =
               perform_job(CalendarEventWorker, %{
                 "action" => "create",
                 "meeting_id" => meeting.id,
                 "future_field" => "unknown_value",
                 "priority" => "high"
               })
    end
  end

  describe "scheduling" do
    test "schedule_calendar_update/1 enqueues job" do
      assert {:ok, _result} = CalendarEventScheduler.schedule_calendar_update(123)

      assert_enqueued(
        worker: CalendarEventWorker,
        args: %{"action" => "update", "meeting_id" => 123}
      )
    end

    test "schedule_calendar_deletion/1 enqueues job" do
      assert {:ok, _result} = CalendarEventScheduler.schedule_calendar_deletion(123)

      assert_enqueued(
        worker: CalendarEventWorker,
        args: %{"action" => "delete", "meeting_id" => 123}
      )
    end
  end
end
