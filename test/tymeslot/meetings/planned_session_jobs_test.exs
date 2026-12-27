defmodule Tymeslot.Meetings.PlannedSessionJobsTest do
  @moduledoc """
  Planning a session stores it with the jobs it owes (its calendar event, its
  reminders, the participant list for when registration closes) or not at all.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :integration

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Repo
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  setup do
    TestMocks.setup_calendar_mocks()

    user = insert(:user, name: "Host")
    insert(:profile, user: user, timezone: "Etc/UTC")

    type =
      insert(:meeting_type,
        user: user,
        max_participants: 5,
        fixed_dates: true,
        reminder_config: [%{value: 1, unit: "days"}]
      )

    starts_at = Date.utc_today() |> Date.add(5) |> DateTime.new!(~T[10:00:00], "Etc/UTC")
    %{type: type, starts_at: starts_at}
  end

  for {job, action} <- [
        {"calendar event", "create"},
        {"reminder", "send_reminder_emails"},
        {"participant list", "send_registration_closed"}
      ] do
    test "a session whose #{job} cannot be queued is not planned", ctx do
      assert {:error, :unavailable} =
               JobRefusal.with_refused_inserts(
                 JobRefusal.action(unquote(action)),
                 :unavailable,
                 fn -> PlannedSessions.add(ctx.type, ctx.type.user_id, ctx.starts_at) end
               )

      assert Repo.all(MeetingSchema) == []
      assert all_enqueued() == []

      assert {:ok, _session} = PlannedSessions.add(ctx.type, ctx.type.user_id, ctx.starts_at)

      assert [%{args: %{"action" => "create"}}] = all_enqueued(worker: CalendarEventWorker)

      assert Enum.sort(Enum.map(all_enqueued(worker: EmailWorker), & &1.args["action"])) ==
               ["send_registration_closed", "send_reminder_emails"]
    end
  end
end
