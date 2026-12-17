defmodule Tymeslot.Migrations.BackfillSendingBudgetRecipientsTest do
  @moduledoc """
  Value-correctness regression for
  `20261211070224_backfill_sending_budget_recipients`, which records the
  guests of the events already cached, and of the membership jobs still
  waiting, as charged, so that notices asked for before the sending budget
  existed are not dropped when they go out after it does.

  Driven from `priv` with `MigrationRunner.replay!/2`, since `down/0` is a
  no-op and `up/0` is safe to re-apply. The migration writes no DDL, so its
  rows stay in the test's sandbox transaction.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :database
  @moduletag :notifications
  @moduletag :security
  @moduletag :migrations
  @moduletag sync: :migrations

  import Tymeslot.Factory

  alias Tymeslot.AccountLimits.SendingBudget
  alias Tymeslot.Meetings.AttendeeNotifications.LastNotifiedState
  alias Tymeslot.Meetings.AttendeeNotifications.MembershipWorker
  alias Tymeslot.Meetings.AttendeeNotifications.Worker
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Test.MigrationRunner
  alias Tymeslot.Workers.EmailWorker

  @version 20_261_211_070_224

  setup do
    user = insert(:user)
    integration = insert(:calendar_integration, user: user, provider: "caldav")
    %{user: user, integration: integration}
  end

  test "records each cached event's guests for its owner, as SendingBudget hashes them", %{
    user: user,
    integration: integration
  } do
    event =
      insert(:provider_calendar_event,
        calendar_integration: integration,
        attendees: [
          %{"email" => "  Ada@Example.COM "},
          %{"email" => "ben@example.com", "response_status" => "declined"},
          %{"email" => ""},
          %{"name" => "No address"},
          %{"email" => 42}
        ]
      )

    other = insert(:provider_calendar_event, calendar_integration: integration, attendees: [])

    MigrationRunner.replay!(@version)

    assert SendingBudget.charged(user.id, ["ada@example.com", "ben@example.com"], event.uid) ==
             ["ada@example.com", "ben@example.com"]

    assert SendingBudget.charged(user.id, ["ada@example.com"], other.uid) == []
    assert RateLimiter.remaining(:sending_budget_new, user.id) == 30
  end

  test "records the guests a waiting membership job had before its change", %{
    user: user,
    integration: integration
  } do
    event = insert(:provider_calendar_event, calendar_integration: integration, attendees: [])
    insert_membership_job(integration.id, event.uid, user.id, ["Gone@example.com"])

    gone_user = insert(:user)
    insert_membership_job(integration.id, event.uid, gone_user.id, ["left@example.com"])
    # excellent_migrations:safety-assured-for-next-line operation_delete
    Repo.delete!(gone_user)

    Repo.query!("INSERT INTO oban_jobs (state, queue, worker, args) VALUES ($1, $2, $3, $4)", [
      "scheduled",
      "emails",
      "Tymeslot.Meetings.AttendeeNotifications.MembershipWorker",
      %{"uid" => event.uid, "owner_user_id" => "not an id"}
    ])

    MigrationRunner.replay!(@version)

    assert SendingBudget.charged(user.id, ["gone@example.com"], event.uid) == ["gone@example.com"]
    assert Repo.aggregate("sending_budget_recipients", :count) == 1
  end

  # A Tell asked for before the deploy charged nobody, since there was no
  # budget yet. Once migrated, its update still reaches the guests.
  test "lets an update asked for before it reach the event's guests", %{
    integration: integration
  } do
    baseline =
      LastNotifiedState.serialise(
        %{
          title: "Standup",
          starts_at: ~U[2026-12-20 10:00:00.000000Z],
          ends_at: ~U[2026-12-20 11:00:00.000000Z],
          location: "",
          description: "",
          video_link: nil
        },
        [%{email: "ada@example.com"}]
      )

    event =
      insert(:provider_calendar_event,
        calendar_integration: integration,
        summary: "Standup, moved",
        location: "",
        description: "",
        start_at: ~U[2026-12-20 10:00:00.000000Z],
        end_at: ~U[2026-12-20 11:00:00.000000Z],
        attendees: [%{"email" => "ada@example.com"}],
        last_notified_state: baseline
      )

    MigrationRunner.replay!(@version)

    assert :ok =
             perform_job(Worker, %{
               "event_id" => event.id,
               "kind" => "provider_calendar_event",
               "action" => "update"
             })

    assert [job] = all_enqueued(worker: EmailWorker)
    assert job.args["attendee_emails"] == ["ada@example.com"]
  end

  test "lets a removal asked for before it reach the guest removed", %{
    user: user,
    integration: integration
  } do
    event = insert(:provider_calendar_event, calendar_integration: integration, attendees: [])
    insert_membership_job(integration.id, event.uid, user.id, ["gone@example.com"])
    assert :ok = RateLimiter.consume(:sending_budget_new, user.id, 30)

    MigrationRunner.replay!(@version)

    assert :ok =
             perform_job(MembershipWorker, %{
               "calendar_integration_id" => integration.id,
               "uid" => event.uid,
               "attendees_before" => [%{"email" => "gone@example.com"}],
               "owner_user_id" => user.id
             })

    assert [%{"attendee_email" => "gone@example.com", "method" => "cancel"}] =
             [worker: EmailWorker] |> all_enqueued() |> Enum.map(& &1.args)
  end

  defp insert_membership_job(integration_id, uid, user_id, before) do
    Repo.query!("INSERT INTO oban_jobs (state, queue, worker, args) VALUES ($1, $2, $3, $4)", [
      "scheduled",
      "emails",
      "Tymeslot.Meetings.AttendeeNotifications.MembershipWorker",
      %{
        "calendar_integration_id" => integration_id,
        "uid" => uid,
        "attendees_before" => Enum.map(before, &%{"email" => &1}),
        "owner_user_id" => user_id
      }
    ])
  end
end
