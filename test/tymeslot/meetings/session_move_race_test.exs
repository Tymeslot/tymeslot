defmodule Tymeslot.Meetings.SessionMoveRaceTest do
  @moduledoc """
  A second move of a planned session committing while the jobs of the first
  one start, on real connections staged by `Tymeslot.Test.RaceConductor` (see
  its moduledoc for why the module is synchronous and why `on_exit` deletes
  what it committed).

  The second move finds the first one's jobs still waiting and queues none of
  its own, so those jobs are the only ones to tell of it: each has to wait for
  its commit and send the time it set.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :integration
  @moduletag sync: :sandbox

  import Ecto.Query, only: [from: 2]
  import Mox
  import Tymeslot.Factory
  import Tymeslot.Test.RaceConductor, only: [unboxed: 1]

  alias Ecto.Adapters.SQL.Sandbox
  alias Ecto.Changeset
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Jobs.DeliveryClaims.DeliveryClaimSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes.LocationOption
  alias Tymeslot.Repo
  alias Tymeslot.Test.RaceConductor
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.VideoSyncWorker

  # The last query of the second move, made once everything it writes is
  # written and before any of it commits.
  @moved "SELECT 'moved'"

  setup :verify_on_exit!

  setup do
    # The email job works in a task of its own, which would otherwise read on the
    # sandbox's connection and hold its lock on the meeting until the test ends.
    Sandbox.mode(Repo, :auto)
    TestMocks.setup_email_mocks()
    TestMocks.setup_calendar_mocks()
    RaceConductor.attach_parking()

    last_job_id = unboxed(fn -> Repo.aggregate(Oban.Job, :max, :id) || 0 end)

    ctx =
      unboxed(fn ->
        user = insert(:user)
        insert(:profile, user: user, timezone: "Etc/UTC")
        zoom = insert(:zoom_video_integration, user: user)

        type =
          insert(:meeting_type,
            user: user,
            max_participants: 3,
            fixed_dates: true,
            locations: [
              %LocationOption{id: "online", kind: :custom, label: "Online", position: 0}
            ]
          )

        {:ok, session} = PlannedSessions.add(type, user.id, at(5))

        session =
          session
          |> Changeset.change(video_integration_id: zoom.id, video_room_id: "111")
          |> Repo.update!()

        insert(:participant, meeting: session, name: "Ada Lovelace", email: "ada@example.com")
        {:ok, moved} = PlannedSessions.move(session, user.id, at(6), nil)
        %{user: user, session: moved, last_job_id: last_job_id}
      end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(c in DeliveryClaimSchema, where: c.oban_job_id > ^last_job_id))
        Repo.delete_all(from(j in Oban.Job, where: j.id > ^last_job_id))
        Repo.delete_all(from(m in MeetingSchema, where: m.organizer_user_id == ^ctx.user.id))
        Repo.delete_all(from(u in UserSchema, where: u.id == ^ctx.user.id))
      end)
    end)

    ctx
  end

  test "the participant's email names the time of the second", ctx do
    test_pid = self()

    expect(Tymeslot.EmailServiceMock, :send_reschedule_email_to_attendee, fn _email, details ->
      send(test_pid, {:sent, details.start_time})
      {:ok, "sent"}
    end)

    assert run_during_second_move(ctx, EmailWorker, "send_seat_session_moved") == :ok
    assert_received {:sent, sent}
    assert DateTime.compare(sent, at(7)) == :eq
  end

  test "the host's calendar event is written at the time of the second", ctx do
    test_pid = self()

    expect(Tymeslot.CalendarMock, :update_event, fn _uid, event, _context ->
      send(test_pid, {:sent, event.start_time})
      :ok
    end)

    assert run_during_second_move(ctx, CalendarEventWorker, "update") == :ok
    assert_received {:sent, sent}
    assert DateTime.compare(sent, at(7)) == :eq
  end

  test "the video room is set to the time of the second", ctx do
    test_pid = self()
    stub(Tymeslot.ZoomOAuthHelperMock, :validate_token, fn _config -> {:ok, :valid} end)

    expect(Tymeslot.HTTPClientMock, :request, fn :patch, _url, body, _headers, _opts ->
      send(test_pid, {:sent, Jason.decode!(body)["start_time"]})
      {:ok, %Req.Response{status: 204, body: ""}}
    end)

    assert run_during_second_move(ctx, VideoSyncWorker, "update") == :ok
    assert_received {:sent, sent}
    assert {:ok, sent, 0} = DateTime.from_iso8601(sent)
    assert DateTime.compare(sent, at(7)) == :eq
  end

  # Runs the first move's job of `worker` while the second move is written but
  # not committed, and checks that the second queued no job of its own.
  defp run_during_second_move(ctx, worker, action) do
    [job] = jobs(ctx, worker, action)

    {moved, result} =
      RaceConductor.overlapping(
        fn ->
          Repo.transaction(fn ->
            {:ok, moved} = PlannedSessions.move(ctx.session, ctx.user.id, at(7), nil)
            Repo.query!(@moved)
            moved
          end)
        end,
        &(&1.query == @moved),
        fn ->
          perform_job(%{job | state: "executing", attempt: 1, attempted_at: DateTime.utc_now()})
        end
      )

    assert {:ok, %MeetingSchema{}} = moved
    assert Enum.map(jobs(ctx, worker, action), & &1.id) == [job.id]
    result
  end

  defp jobs(ctx, worker, action) do
    unboxed(fn ->
      Repo.all(
        from(j in Oban.Job,
          where: j.id > ^ctx.last_job_id and j.worker == ^inspect(worker),
          where: fragment("?->>'action' = ?", j.args, ^action)
        )
      )
    end)
  end

  defp at(days),
    do: Date.utc_today() |> Date.add(days) |> DateTime.new!(~T[18:00:00], "Etc/UTC")
end
