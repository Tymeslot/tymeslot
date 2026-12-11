defmodule Tymeslot.Meetings.AttendeeNotifications.WorkerTest do
  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :integration
  @moduletag :meetings
  @moduletag :notifications
  @moduletag sync: :migrations

  import Ecto.Query, only: [from: 2]

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Meetings.AttendeeNotifications.LastNotifiedState
  alias Tymeslot.Meetings.AttendeeNotifications.Worker
  alias Tymeslot.Repo
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Workers.EmailWorker

  setup do
    starts_at = ~U[2026-01-01 10:00:00.000000Z]
    ends_at = ~U[2026-01-01 11:00:00.000000Z]

    baseline_state =
      LastNotifiedState.serialise(
        %{
          title: "original",
          starts_at: starts_at,
          ends_at: ends_at,
          location: "",
          description: "",
          video_link: nil
        },
        [%{email: "a@x.com"}]
      )

    event =
      insert(:provider_calendar_event,
        summary: "original",
        location: "",
        description: "",
        start_at: starts_at,
        end_at: ends_at,
        attendees: [%{"email" => "a@x.com"}],
        ical_sequence: 0,
        last_notified_state: baseline_state
      )

    {:ok, event: event, baseline_state: baseline_state}
  end

  describe "perform/1 for provider_calendar_event updates" do
    test "re-diffs at execution and persists new baseline when fields changed", %{event: event} do
      {:ok, event} =
        event
        |> Changeset.change(summary: "new title")
        |> Repo.update()

      assert :ok = perform_job(Worker, update_args(event))

      reloaded = Repo.get!(ProviderCalendarEventSchema, event.id)
      assert reloaded.ical_sequence == 1
      assert reloaded.last_notified_state["title"] == "new title"
    end

    # Nothing is charged where the job sends, so a guest never charged for
    # the event is left out; with nobody left, the change waits for the next
    # notice the organiser asks for, which charges them and announces it.
    test "keeps the baseline, sending nothing, when none of the guests was charged for it", %{
      event: event,
      baseline_state: baseline_state
    } do
      {:ok, event} = event |> Changeset.change(summary: "new title") |> Repo.update()
      args = %{"event_id" => event.id, "kind" => "provider_calendar_event", "action" => "update"}

      LogCapture.with_capture([scope: :test], fn -> assert :ok = perform_job(Worker, args) end)

      assert all_enqueued(worker: EmailWorker) == []

      reloaded = Repo.get!(ProviderCalendarEventSchema, event.id)
      assert reloaded.ical_sequence == 0
      assert reloaded.last_notified_state == baseline_state

      dropped = LogCapture.await_log("never charged for the event")
      assert %{dropped: 1, kept: 0} = LogCapture.user_metadata(dropped)

      assert :ok = perform_job(Worker, update_args(event))

      assert [job] =
               all_enqueued(
                 worker: EmailWorker,
                 args: %{"action" => "send_event_update_notification"}
               )

      assert job.args["attendee_emails"] == ["a@x.com"]
    end

    # The dispatch (an EmailWorker insert) and the new baseline commit in one
    # transaction, so a job the Oban lifeline re-runs after that commit diffs
    # against the baseline it already wrote and finds nothing to send.
    test "a rescued job dispatches the change notification once", %{event: event} do
      {:ok, event} =
        event
        |> Changeset.change(summary: "new title")
        |> Repo.update()

      {:ok, job} =
        event
        |> update_args()
        |> Worker.new()
        |> Oban.insert()

      assert :ok = Worker.perform(job)
      assert :ok = Worker.perform(job)

      reloaded = Repo.get!(ProviderCalendarEventSchema, event.id)
      assert reloaded.ical_sequence == 1

      assert [_one] =
               all_enqueued(
                 worker: EmailWorker,
                 args: %{"action" => "send_event_update_notification"}
               )
    end

    # The worker is the debounce. A second edit announced after the first
    # announcement's email went out (more than the debounce apart, within
    # minutes) is a change of its own and must reach the attendees.
    test "a second change announced after the first email went out is sent too", %{
      event: event
    } do
      {:ok, event} = event |> Changeset.change(summary: "first change") |> Repo.update()
      assert :ok = perform_job(Worker, update_args(event))

      {1, _rows} =
        Repo.update_all(
          from(j in Oban.Job, where: j.worker == "Tymeslot.Workers.EmailWorker"),
          set: [state: "completed", completed_at: DateTime.utc_now()]
        )

      {:ok, event} = event |> Changeset.change(summary: "second change") |> Repo.update()
      assert :ok = perform_job(Worker, update_args(event))

      jobs =
        Repo.all(
          from(j in Oban.Job,
            where: j.worker == "Tymeslot.Workers.EmailWorker",
            order_by: j.id
          )
        )

      assert Enum.map(jobs, & &1.args["before_title"]) == ["original", "first change"]
      assert Enum.map(jobs, & &1.state) == ["completed", "available"]
    end

    # The baseline is the record of what attendees were told. An enqueue that
    # fails must leave it where it was, so the retry still sees the change.
    test "a failed enqueue leaves the baseline, and the retry announces the change", %{
      event: event,
      baseline_state: baseline_state
    } do
      {:ok, event} = event |> Changeset.change(summary: "changed") |> Repo.update()

      # Rolled back with the test's sandbox transaction.
      Repo.query!("""
      ALTER TABLE oban_jobs ADD CONSTRAINT test_refuse_event_update
      CHECK (args->>'action' <> 'send_event_update_notification')
      """)

      assert_raise Ecto.ConstraintError, fn -> perform_job(Worker, update_args(event)) end

      assert Repo.get!(ProviderCalendarEventSchema, event.id).last_notified_state ==
               baseline_state

      Repo.query!("ALTER TABLE oban_jobs DROP CONSTRAINT test_refuse_event_update")

      assert :ok = perform_job(Worker, update_args(event))

      assert [%Oban.Job{args: %{"before_title" => "original"}}] =
               all_enqueued(worker: EmailWorker)

      assert Repo.get!(ProviderCalendarEventSchema, event.id).last_notified_state["title"] ==
               "changed"
    end

    test "no-ops when diff is empty (user reverted edits)", %{event: event} do
      args = %{
        "event_id" => event.id,
        "kind" => "provider_calendar_event",
        "action" => "update"
      }

      assert :ok = perform_job(Worker, args)

      reloaded = Repo.get!(ProviderCalendarEventSchema, event.id)
      assert reloaded.ical_sequence == 0
      assert reloaded.last_notified_state == event.last_notified_state
    end
  end

  # Deletes are no longer enqueued here; these are the id-only jobs already in
  # the queue when that changed.
  describe "perform/1 for a legacy delete job" do
    test "sends nothing once the event's row is gone", %{event: event} do
      Repo.delete!(event)

      assert :ok = perform_job(Worker, legacy_delete_args(event))
      assert all_enqueued(worker: EmailWorker) == []
    end

    # The row survives only a delete that did not happen (failed, or queued
    # for a retry), so the event is still in the calendar.
    test "sends nothing and leaves the row alone while the event still exists", %{event: event} do
      {:ok, event} =
        event
        |> Changeset.change(summary: "about to delete")
        |> Repo.update()

      assert :ok = perform_job(Worker, legacy_delete_args(event))

      assert all_enqueued(worker: EmailWorker) == []
      reloaded = Repo.get!(ProviderCalendarEventSchema, event.id)
      assert reloaded.ical_sequence == 0
      assert reloaded.last_notified_state == event.last_notified_state
    end
  end

  describe "perform/1 with missing event" do
    test "returns :ok and does not crash" do
      args = %{
        "event_id" => 99_999_999,
        "kind" => "provider_calendar_event",
        "action" => "update"
      }

      assert :ok = perform_job(Worker, args)
    end
  end

  describe "perform/1 for an event notified before" do
    test "does not flag the dispatch as a first notification" do
      event = event_with_attendees([{"a@x.com", "accepted"}])

      assert :ok = perform_job(Worker, update_args(event))

      assert [job] = notification_jobs()
      assert job.args["first_notification"] == false
      assert job.args["before_title"] == "before"
    end

    test "passes an all-day baseline's dates, and notices the event moved days" do
      baseline =
        LastNotifiedState.serialise(
          %{title: "Offsite", start_date: ~D[2026-10-05], end_date: ~D[2026-10-08]},
          [%{email: "a@x.com"}]
        )

      event =
        insert(:provider_calendar_event,
          summary: "Offsite",
          location: "",
          description: "",
          all_day: true,
          start_date: ~D[2026-10-12],
          end_date: ~D[2026-10-15],
          start_at: nil,
          end_at: nil,
          attendees: [%{"email" => "a@x.com"}],
          last_notified_state: baseline
        )

      assert :ok = perform_job(Worker, update_args(event))

      assert [job] = notification_jobs()

      assert {job.args["before_start_date"], job.args["before_end_date"]} ==
               {"2026-10-05", "2026-10-08"}

      reloaded = Repo.get!(ProviderCalendarEventSchema, event.id)
      assert reloaded.last_notified_state["start_date"] == "2026-10-12"
    end
  end

  describe "perform/1 excludes attendees who have declined" do
    test "notifies the active attendees but skips the one who declined" do
      event =
        event_with_attendees([{"active@x.com", "needs_action"}, {"declined@x.com", "declined"}])

      assert :ok = perform_job(Worker, update_args(event))

      emails = notification_recipient_emails()
      assert "active@x.com" in emails
      refute "declined@x.com" in emails
    end

    test "enqueues no notification when every attendee has declined (but still re-bases)" do
      event = event_with_attendees([{"declined@x.com", "declined"}])

      assert :ok = perform_job(Worker, update_args(event))

      assert notification_recipient_emails() == []
      # The edit is real, so the sequence/baseline still advances — we simply
      # have no one to email.
      assert Repo.get!(ProviderCalendarEventSchema, event.id).ical_sequence == 1
    end
  end

  describe "perform/1 excludes the user whose integration owns the event" do
    test "notifies the guests but not the owner who made the edit" do
      # Google and Outlook list the organiser as an attendee of events created
      # in their own UI, so without the filter the person editing the event in
      # the grid is emailed about their own edit, with an ICS attached.
      owner = insert(:user, email: "owner@x.com")
      integration = insert(:calendar_integration, user: owner)

      event =
        event_with_attendees(
          [{"owner@x.com", "accepted"}, {"guest@x.com", "needs_action"}],
          calendar_integration: integration
        )

      assert :ok = perform_job(Worker, update_args(event))

      emails = notification_recipient_emails()
      assert "guest@x.com" in emails
      refute "owner@x.com" in emails
    end

    test "matches an owner whose stored address is not lower-cased" do
      # `ChangeDetector` lower-cases every attendee address on its way into the
      # summary, so the only side of the comparison that can still carry case
      # is the address stored on the user.
      owner = insert(:user, email: "Owner@X.com")
      integration = insert(:calendar_integration, user: owner)

      event =
        event_with_attendees(
          [{"owner@x.com", "accepted"}, {"guest@x.com", "needs_action"}],
          calendar_integration: integration
        )

      assert :ok = perform_job(Worker, update_args(event))

      assert notification_recipient_emails() == ["guest@x.com"]
    end

    test "still notifies an attendee who merely shares the event, not the integration" do
      # The filter is the integration owner's address, never the event's
      # `organizer` field: a user can be an attendee of someone else's event
      # that syncs into their grid, and the real organiser must still hear.
      owner = insert(:user, email: "owner@x.com")
      integration = insert(:calendar_integration, user: owner)

      event =
        event_with_attendees(
          [{"real-organiser@x.com", "accepted"}, {"owner@x.com", "accepted"}],
          calendar_integration: integration
        )

      assert :ok = perform_job(Worker, update_args(event))

      assert notification_recipient_emails() == ["real-organiser@x.com"]
    end
  end

  describe "perform/1 for an event that has never been notified" do
    test "notifies everyone currently on the event, not nobody" do
      # Nothing seeds `last_notified_state`, so every event in production
      # reaches its first notification with `%{}` here. Read as "no attendee
      # has ever been told anything", the whole list classifies as *added*,
      # `retained` comes out empty, and the `:update` mail goes to no one.
      event = event_with_empty_baseline(["a@x.com", "b@x.com"])

      assert :ok = perform_job(Worker, update_args(event))

      assert Enum.sort(notification_recipient_emails()) == ["a@x.com", "b@x.com"]
    end

    test "records the baseline it dispatched against, so the next edit diffs properly" do
      event = event_with_empty_baseline(["a@x.com"])

      assert :ok = perform_job(Worker, update_args(event))

      reloaded = Repo.get!(ProviderCalendarEventSchema, event.id)
      assert reloaded.last_notified_state["title"] == "first edit"
      assert reloaded.last_notified_state["attendees"] == ["a@x.com"]
      assert reloaded.ical_sequence == 1
    end

    test "flags the dispatch as a first notification, since nothing before is known" do
      event = event_with_empty_baseline(["a@x.com"])

      assert :ok = perform_job(Worker, update_args(event))

      assert [job] = notification_jobs()
      assert job.args["first_notification"] == true
    end

    test "an attendee who has declined is still skipped" do
      event = event_with_empty_baseline(["going@x.com"])

      {:ok, event} =
        event
        |> Changeset.change(
          attendees: [
            %{"email" => "going@x.com"},
            %{"email" => "declined@x.com", "response_status" => "declined"}
          ]
        )
        |> Repo.update()

      assert :ok = perform_job(Worker, update_args(event))

      emails = notification_recipient_emails()
      assert "going@x.com" in emails
      refute "declined@x.com" in emails
    end

    test "a baseline left by the pre-column backfill restores its attendee objects" do
      # Migration 20260415154744 copied the `attendees` jsonb column across
      # verbatim, so rows that predate the column hold attendee *objects*
      # where `serialise/2` writes plain email strings.
      event = event_with_empty_baseline(["a@x.com"])

      {:ok, event} =
        event
        |> Changeset.change(
          last_notified_state: %{
            "title" => "before the backfill",
            "starts_at" => nil,
            "ends_at" => nil,
            "location" => nil,
            "description" => nil,
            "video_link" => nil,
            "attendees" => [%{"email" => "a@x.com", "response_status" => "accepted"}]
          }
        )
        |> Repo.update()

      assert :ok = perform_job(Worker, update_args(event))

      assert notification_recipient_emails() == ["a@x.com"]
    end
  end

  # A provider event with attendees and no notification baseline at all — the
  # state every event is created and synced in.
  defp event_with_empty_baseline(emails) do
    insert(:provider_calendar_event,
      summary: "first edit",
      location: "",
      description: "",
      start_at: ~U[2026-04-01 10:00:00.000000Z],
      end_at: ~U[2026-04-01 11:00:00.000000Z],
      attendees: Enum.map(emails, &%{"email" => &1}),
      ical_sequence: 0,
      last_notified_state: %{}
    )
  end

  # Inserts a provider event whose title differs from its notified baseline (so
  # the diff is non-empty) and whose attendees carry the given response statuses.
  defp event_with_attendees(attendees, overrides \\ []) do
    starts_at = ~U[2026-02-01 10:00:00.000000Z]
    ends_at = ~U[2026-02-01 11:00:00.000000Z]

    baseline =
      LastNotifiedState.serialise(
        %{
          title: "before",
          starts_at: starts_at,
          ends_at: ends_at,
          location: "",
          description: "",
          video_link: nil
        },
        Enum.map(attendees, fn {email, _status} -> %{email: email} end)
      )

    insert(
      :provider_calendar_event,
      Keyword.merge(
        [
          summary: "after",
          location: "",
          description: "",
          start_at: starts_at,
          end_at: ends_at,
          attendees:
            Enum.map(attendees, fn {email, status} ->
              %{"email" => email, "response_status" => status}
            end),
          ical_sequence: 0,
          last_notified_state: baseline
        ],
        overrides
      )
    )
  end

  # The update as "Tell guests" asks for it, having charged the guests on
  # the event to its owner's sending budget.
  defp update_args(event) do
    if stored = Repo.reload(event), do: invited_guests!(stored)
    %{"event_id" => event.id, "kind" => "provider_calendar_event", "action" => "update"}
  end

  defp notification_recipient_emails do
    Enum.flat_map(notification_jobs(), &(&1.args["attendee_emails"] || []))
  end

  defp notification_jobs do
    [worker: Tymeslot.Workers.EmailWorker]
    |> all_enqueued()
    |> Enum.filter(&(&1.args["action"] == "send_event_update_notification"))
  end

  defp legacy_delete_args(event),
    do: %{"event_id" => event.id, "kind" => "provider_calendar_event", "action" => "delete"}
end
