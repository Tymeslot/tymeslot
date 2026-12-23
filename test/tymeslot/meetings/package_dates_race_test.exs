defmodule Tymeslot.Meetings.PackageDatesRaceTest do
  @moduledoc """
  A booking of a package committing while the host changes its dates, on
  real connections staged by `Tymeslot.Test.RaceConductor` (see its
  moduledoc for why the module is synchronous and why `on_exit` deletes
  what it committed).

  The booking holds the organiser's schedule lock with its seat taken but
  not committed. The host's change waits for that lock, then finds the seat.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :bookings
  @moduletag :integration
  @moduletag sync: :sandbox

  import Ecto.Query, only: [from: 2]
  import Tymeslot.Factory
  import Tymeslot.Test.RaceConductor, only: [unboxed: 1]

  alias Ecto.Changeset
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Meetings.MeetingConflictQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.LocationOption
  alias Tymeslot.Repo
  alias Tymeslot.Test.RaceConductor
  alias Tymeslot.TestMocks

  setup do
    TestMocks.setup_email_mocks()
    TestMocks.setup_calendar_mocks()

    last_job_id = unboxed(fn -> Repo.aggregate(Oban.Job, :max, :id) || 0 end)

    ctx =
      unboxed(fn ->
        user = insert(:user)
        insert(:profile, user: user, timezone: "Etc/UTC")

        type =
          insert(:meeting_type,
            user: user,
            max_participants: 3,
            fixed_dates: true,
            series_mode: :package,
            locations: [
              %LocationOption{id: "online", kind: :custom, label: "Online", position: 0}
            ]
          )

        {:ok, first} = PlannedSessions.add(type, user.id, at(5))
        {:ok, second} = PlannedSessions.add(type, user.id, at(12))
        %{user: user, type: type, first: first, second: second}
      end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(j in Oban.Job, where: j.id > ^last_job_id))
        Repo.delete_all(from(m in MeetingSchema, where: m.organizer_user_id == ^ctx.user.id))
        Repo.delete_all(from(u in UserSchema, where: u.id == ^ctx.user.id))
      end)
    end)

    ctx
  end

  test "a date added meanwhile is refused", ctx do
    assert during_booking(ctx, fn -> PlannedSessions.add(ctx.type, ctx.user.id, at(19)) end) ==
             {:error, :package_booked}

    assert planned_count(ctx) == 2
  end

  test "a date cancelled meanwhile is refused", ctx do
    assert during_booking(ctx, fn -> PlannedSessions.cancel(ctx.first, ctx.user.id) end) ==
             {:error, :package_booked}

    assert planned_count(ctx) == 2
  end

  test "a type made bookable date by date meanwhile is refused", ctx do
    assert {:error, %Changeset{errors: [series_mode: _refusal]}} =
             during_booking(ctx, fn ->
               MeetingTypes.update_meeting_type(ctx.type, %{series_mode: nil})
             end)
  end

  # The other way round: a date is being added while the type leaves fixed
  # dates, and would be left on a type that no longer shows it.
  test "a type taken off fixed dates while a date is added is refused", ctx do
    unboxed(fn ->
      for session <- [ctx.first, ctx.second],
          do: {:ok, _cancelled} = PlannedSessions.cancel(session, ctx.user.id)
    end)

    assert {:error, %Changeset{errors: [fixed_dates: _refusal]}} =
             while_locked(
               ctx,
               fn -> insert(:group_meeting, planned_attrs(ctx)) end,
               fn ->
                 MeetingTypes.update_meeting_type(ctx.type, %{
                   series_mode: nil,
                   fixed_dates: false
                 })
               end
             )
  end

  test "a date added from a page opened before the type left fixed dates is refused", ctx do
    unboxed(fn ->
      ctx.type |> Changeset.change(%{series_mode: nil, fixed_dates: false}) |> Repo.update!()
    end)

    assert unboxed(fn -> PlannedSessions.add(ctx.type, ctx.user.id, at(19)) end) ==
             {:error, :not_fixed_dates}
  end

  defp planned_attrs(ctx) do
    [
      organizer_user_id: ctx.user.id,
      meeting_type_id: ctx.type.id,
      start_time: at(19),
      end_time: DateTime.add(at(19), 30, :minute),
      capacity: 3,
      planned: true,
      status: :confirmed
    ]
  end

  defp at(days),
    do: Date.utc_today() |> Date.add(days) |> DateTime.new!(~T[10:00:00], "Etc/UTC")

  # Runs `change` while a booking has its seat on the second date but has
  # not committed, and returns the change's result once it has.
  defp during_booking(ctx, change),
    do: while_locked(ctx, fn -> insert(:participant, meeting: ctx.second) end, change)

  # Runs `change` while `write` is done under the schedule lock but not yet
  # committed.
  defp while_locked(ctx, write, change) do
    park = RaceConductor.park_here(self())

    booking =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            :ok = MeetingConflictQueries.lock_organizer_schedule(ctx.user.id)
            write.()
            park.(nil)
          end)
        end)
      end)

    assert_receive {:parked, booker}, 10_000

    waiter = Task.async(fn -> unboxed(change) end)
    assert RaceConductor.await_finished_or_blocked(waiter) == :blocked

    send(booker, :release)
    assert {:ok, _committed} = Task.await(booking, 30_000)
    Task.await(waiter, 30_000)
  end

  defp planned_count(ctx),
    do: unboxed(fn -> length(PlannedSessions.list(ctx.type)) end)
end
