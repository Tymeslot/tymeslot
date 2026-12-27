defmodule Tymeslot.Meetings.AttendeeNotifications.MembershipWorkerTest do
  @moduledoc """
  The job that holds a change of who attends until an edit saved to sync
  later has reached the calendar: what it does with an event that is gone,
  a change that never syncs, and an email that cannot be scheduled. The
  journey itself is `TymeslotWeb.Dashboard.Calendar.CalendarSurfaceQueuedGuestEmailTest`.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :integration
  @moduletag :notifications
  @moduletag sync: :migrations

  alias Ecto.Changeset
  alias Tymeslot.Meetings.AttendeeNotifications
  alias Tymeslot.Meetings.AttendeeNotifications.MembershipWorker
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Workers.EmailWorker

  setup do
    user = insert(:user)
    integration = insert(:calendar_integration, user: user, provider: "caldav")

    event =
      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider: "caldav",
        attendees: [%{"email" => "new@example.com"}]
      )

    args = %{
      "calendar_integration_id" => integration.id,
      "uid" => event.uid,
      "attendees_before" => [],
      "owner_user_id" => user.id
    }

    {:ok, user: user, event: event, args: args}
  end

  # The guest panel charges a guest as the organiser invites them.
  defp invited(%{user: user, event: event}), do: invited!(user, event, ["new@example.com"])

  test "invites the guests the synced change added", %{args: args} = ctx do
    invited(ctx)

    assert :ok = perform_job(MembershipWorker, args)
    assert [%{"attendee_email" => "new@example.com"}] = invitations()
  end

  # Charging here could only be refused into retries and a discarded job,
  # so nothing is: a guest never charged for the event is left out, and the
  # job completes.
  test "charges nothing, and leaves out a guest never charged for the event", %{
    user: user,
    args: args
  } do
    assert :ok = RateLimiter.consume(:sending_budget_new, user.id, 30)

    assert :ok = perform_job(MembershipWorker, args)
    assert invitations() == []
    assert RateLimiter.remaining(:sending_budget_new, user.id) == 0
  end

  test "cancels for a guest the change removed, who was charged for the event", %{
    user: user,
    event: event,
    args: args
  } do
    invited!(user, event, ["gone@example.com"])
    assert :ok = RateLimiter.consume(:sending_budget_new, user.id, 29)

    args = Map.put(args, "attendees_before", [%{"email" => "gone@example.com"}])
    event |> Changeset.change(attendees: []) |> Repo.update!()

    assert :ok = perform_job(MembershipWorker, args)

    assert [
             %{
               "attendee_email" => "gone@example.com",
               "method" => "cancel",
               "event_removed" => true
             }
           ] =
             [worker: EmailWorker] |> all_enqueued() |> Enum.map(& &1.args)
  end

  test "sends nothing for an event that is gone", %{event: event, args: args} do
    Repo.delete!(event)

    assert :ok = perform_job(MembershipWorker, args)
    assert invitations() == []
  end

  test "keeps waiting while the change has not synced, and gives up after a week", %{
    event: event,
    args: args
  } do
    event |> Changeset.change(sync_state: "locally_modified") |> Repo.update!()

    assert {:snooze, _seconds} = perform_job(MembershipWorker, args)

    week_ago = DateTime.add(DateTime.utc_now(), -7, :day)
    assert :ok = perform_job(MembershipWorker, args, inserted_at: week_ago)
    assert invitations() == []
  end

  test "fails for a retry, scheduling nothing, when an email cannot be scheduled",
       %{args: args} = ctx do
    invited(ctx)
    refuse_email_jobs!()

    assert {:error, _reason} = perform_job(MembershipWorker, args)
    assert invitations() == []
  end

  test "stays held when a later change cannot send its emails along", %{
    user: user,
    event: event,
    args: args
  } do
    invited!(user, event, ["new@example.com"])
    {:ok, held} = args |> MembershipWorker.new() |> Oban.insert()

    now = %{event | attendees: event.attendees ++ [%{"email" => "second@example.com"}]}
    refuse_email_jobs!()

    assert %{added: {:error, _reason}} =
             AttendeeNotifications.membership_changed(event, now, user.id)

    assert [%{id: id, args: ^args}] = all_enqueued(worker: MembershipWorker)
    assert id == held.id
  end

  defp refuse_email_jobs! do
    Repo.query!("""
    CREATE FUNCTION test_refuse_email_job() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'email jobs refused' USING ERRCODE = 'check_violation',
        CONSTRAINT = 'priority_range';
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER test_refuse_email_job BEFORE INSERT ON oban_jobs
    FOR EACH ROW WHEN (NEW.worker = 'Tymeslot.Workers.EmailWorker')
    EXECUTE FUNCTION test_refuse_email_job()
    """)
  end

  defp invitations do
    [worker: EmailWorker]
    |> all_enqueued()
    |> Enum.map(& &1.args)
    |> Enum.filter(&(&1["action"] == "send_calendar_invitation"))
  end
end
