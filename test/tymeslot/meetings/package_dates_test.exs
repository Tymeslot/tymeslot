defmodule Tymeslot.Meetings.PackageDatesTest do
  @moduledoc """
  The dates of a package: while anyone is booked on one of them the host
  can neither add nor cancel a date, nor change whether the type is a
  package, but can still move a date. What does not go through the host's
  own cancellation (the type deleted, the event deleted elsewhere) is
  untouched, and so is a type whose dates are booked one by one.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :integration

  import Mox
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Ecto.UUID
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Bookings.CancelSeat
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.PackageDates
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.LocationOption
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    TestMocks.setup_calendar_mocks()

    user = insert(:user, name: "Host")
    insert(:profile, user: user, timezone: "Etc/UTC")

    package = fixed_date_type(user, series_mode: :package)
    first = plan!(package, at(5))
    second = plan!(package, at(12))

    %{user: user, package: package, first: first, second: second}
  end

  defp fixed_date_type(user, attrs) do
    insert(
      :meeting_type,
      Keyword.merge(
        [
          user: user,
          duration_minutes: 60,
          max_participants: 3,
          fixed_dates: true,
          locations: [%LocationOption{id: "online", kind: :custom, label: "Online", position: 0}]
        ],
        attrs
      )
    )
  end

  defp at(days, time \\ ~T[10:00:00]),
    do: Date.utc_today() |> Date.add(days) |> DateTime.new!(time, "Etc/UTC")

  defp plan!(type, starts_at) do
    {:ok, session} = PlannedSessions.add(type, type.user_id, starts_at)
    session
  end

  defp status(session), do: Repo.reload!(session).status

  defp times!(session, starts_at, ends_at) do
    session |> Changeset.change(start_time: starts_at, end_time: ends_at) |> Repo.update!()
  end

  defp ago(minutes), do: DateTime.add(DateTime.utc_now(:second), -minutes, :minute)

  describe "put_counts/1" do
    test "counts every date of a package, and leaves other types alone", ctx do
      other = fixed_date_type(ctx.user, name: "One by one")
      plan!(other, at(8))
      times!(ctx.first, at(-2), at(-2, ~T[11:00:00]))

      assert [package, same] = PackageDates.put_counts([ctx.package, other])
      assert package.package_dates_count == 2
      assert same == other
    end
  end

  describe "a package somebody is booked on" do
    test "takes no new date and loses none, but a date can still move", ctx do
      seat = insert(:participant, meeting: ctx.second)

      assert PlannedSessions.add(ctx.package, ctx.user.id, at(19)) == {:error, :package_booked}
      assert PlannedSessions.cancel(ctx.first, ctx.user.id) == {:error, :package_booked}
      assert PlannedSessions.cancel(ctx.second, ctx.user.id) == {:error, :package_booked}

      assert Enum.map(PackageDates.sessions(ctx.package), & &1.id) == [
               ctx.first.id,
               ctx.second.id
             ]

      assert {:ok, moved} = PlannedSessions.move(ctx.second, ctx.user.id, at(13), nil)
      assert moved.start_time == at(13)
      assert Repo.reload!(seat).cancelled_at == nil
    end

    test "is open to changes again once the seat is given up", ctx do
      seat = insert(:participant, meeting: ctx.second)
      assert PlannedSessions.add(ctx.package, ctx.user.id, at(19)) == {:error, :package_booked}

      assert {:ok, _cancelled} = CancelSeat.execute(seat.management_token)

      assert {:ok, _third} = PlannedSessions.add(ctx.package, ctx.user.id, at(19))
      assert {:ok, %{status: :cancelled}} = PlannedSessions.cancel(ctx.first, ctx.user.id)
    end

    test "is refused on every path of the host's cancellation, and nobody is told", ctx do
      insert(:participant, meeting: ctx.second)
      jobs = Repo.aggregate(Oban.Job, :count)

      for action <- [:none, :refund_seats] do
        assert Meetings.cancel_meeting_with_refund(ctx.first, ctx.user.id, action) ==
                 {:error, :package_booked}
      end

      assert status(ctx.first) == :confirmed
      assert Repo.aggregate(Oban.Job, :count) == jobs
    end
  end

  describe "a package with only a payment still open" do
    test "is locked until the hold is released", ctx do
      hold = insert(:seat_hold, meeting: ctx.second)

      assert PlannedSessions.add(ctx.package, ctx.user.id, at(19)) == {:error, :package_booked}
      assert PlannedSessions.cancel(ctx.first, ctx.user.id) == {:error, :package_booked}
      assert {:ok, _moved} = PlannedSessions.move(ctx.first, ctx.user.id, at(6), nil)
      assert PlannedSessions.cancel(ctx.first, ctx.user.id) == {:error, :package_booked}

      assert {:ok, %{status: :released}} = SeatHolds.release(hold, :expired)

      assert {:ok, _third} = PlannedSessions.add(ctx.package, ctx.user.id, at(19))
      assert {:ok, %{status: :cancelled}} = PlannedSessions.cancel(ctx.first, ctx.user.id)
    end
  end

  describe "lock/2" do
    test "tells people booked from someone who has not finished booking", ctx do
      assert PackageDates.lock(ctx.package) == nil

      insert(:seat_hold, meeting: ctx.second)
      assert PackageDates.lock(ctx.package) == :held

      insert(:participant, meeting: ctx.first)
      assert PackageDates.lock(ctx.package) == :booked
    end

    test "takes no account of a date that has ended", ctx do
      times!(ctx.first, ago(120), ago(60))
      insert(:participant, meeting: ctx.first)
      insert(:seat_hold, meeting: ctx.first)

      assert PackageDates.lock(ctx.package) == nil
    end
  end

  describe "put_locks/2" do
    test "marks the dates of each package with its own lock, and nothing else", ctx do
      held = fixed_date_type(ctx.user, name: "Held", series_mode: :package)
      held_date = plan!(held, at(8))
      insert(:seat_hold, meeting: held_date)

      singly = fixed_date_type(ctx.user, name: "One by one")
      single_date = plan!(singly, at(9))
      insert(:participant, meeting: single_date)

      free = fixed_date_type(ctx.user, name: "Free", series_mode: :package)
      free_date = plan!(free, at(10))
      solo = insert(:meeting, organizer_user: ctx.user)

      insert(:participant, meeting: ctx.second)

      locks =
        [ctx.first, ctx.second, held_date, single_date, free_date, solo]
        |> PackageDates.put_locks()
        |> Enum.map(& &1.package_lock)

      assert locks == [:booked, :booked, :held, nil, nil, nil]
    end
  end

  describe "a package nobody is booked on" do
    test "stops taking dates once one has started, but its dates can be cancelled", ctx do
      times!(ctx.first, ago(30), DateTime.add(ago(30), 60, :minute))

      assert PlannedSessions.add(ctx.package, ctx.user.id, at(19)) == {:error, :package_started}
      assert {:ok, %{status: :cancelled}} = PlannedSessions.cancel(ctx.second, ctx.user.id)
    end

    test "is not held by a seat on a date that has ended", ctx do
      times!(ctx.first, ago(120), ago(60))
      insert(:participant, meeting: ctx.first)

      refute PackageDates.booked?(ctx.package, DateTime.utc_now())
      assert {:ok, %{status: :cancelled}} = PlannedSessions.cancel(ctx.second, ctx.user.id)
    end

    test "is held by a seat on a date still running", ctx do
      times!(ctx.first, ago(30), DateTime.add(ago(30), 60, :minute))
      insert(:participant, meeting: ctx.first)

      assert PackageDates.booked?(ctx.package, DateTime.utc_now())
      assert PlannedSessions.cancel(ctx.second, ctx.user.id) == {:error, :package_booked}
    end

    test "takes 26 dates and no more", ctx do
      for day <- 20..43 do
        insert(:group_meeting,
          organizer_user_id: ctx.user.id,
          meeting_type_id: ctx.package.id,
          planned: true,
          start_time: at(day),
          end_time: at(day, ~T[11:00:00])
        )
      end

      assert length(PackageDates.sessions(ctx.package)) == 26
      assert PlannedSessions.add(ctx.package, ctx.user.id, at(50)) == {:error, :too_many_dates}

      assert {:ok, _cancelled} = PlannedSessions.cancel(ctx.first, ctx.user.id)
      assert {:ok, _added} = PlannedSessions.add(ctx.package, ctx.user.id, at(50))
    end
  end

  describe "a type whose dates are booked one by one" do
    test "keeps taking and losing dates whoever is booked, and once one has started", ctx do
      type = fixed_date_type(ctx.user, [])
      first = plan!(type, at(6))
      second = plan!(type, at(13))
      insert(:participant, meeting: first)
      insert(:seat_hold, meeting: second)
      times!(first, ago(30), DateTime.add(ago(30), 60, :minute))

      assert PackageDates.booked?(type, DateTime.utc_now())
      assert {:ok, _third} = PlannedSessions.add(type, ctx.user.id, at(20))
      assert {:ok, %{status: :cancelled}} = PlannedSessions.cancel(second, ctx.user.id)
    end
  end

  describe "what does not ask the lock" do
    setup ctx do
      %{seat: insert(:participant, meeting: ctx.first)}
    end

    test "deleting the type cancels its dates, booked or not", ctx do
      assert {:ok, _deleted} = MeetingTypes.delete_meeting_type(ctx.package)

      assert status(ctx.first) == :cancelled
      assert status(ctx.second) == :cancelled
    end

    test "an event deleted in the host's own calendar app cancels its date", ctx do
      assert {:ok, %{status: :cancelled}} = Cancel.execute_external(ctx.second)
    end

    test "a date whose type is gone is free", ctx do
      orphan = ctx.second |> Changeset.change(meeting_type_id: nil) |> Repo.update!()

      assert {:ok, %{status: :cancelled}} = PlannedSessions.cancel(orphan, ctx.user.id)
    end
  end

  describe "how a type's dates are booked" do
    @refusal "People are booked on these dates, so how they are booked cannot be changed."

    test "cannot change while someone is booked, in either direction", ctx do
      single = fixed_date_type(ctx.user, [])
      insert(:participant, meeting: plan!(single, at(6)))
      insert(:seat_hold, meeting: ctx.second)

      assert {:error, changeset} =
               MeetingTypes.update_meeting_type(ctx.package, %{series_mode: nil})

      assert errors_on(changeset).series_mode == [@refusal]

      assert {:error, changeset} =
               MeetingTypes.update_meeting_type(single, %{series_mode: :package})

      assert errors_on(changeset).series_mode == [@refusal]

      assert Repo.reload!(ctx.package).series_mode == :package
      assert Repo.reload!(single).series_mode == nil
    end

    # Another tab still holds the type as it was before it became a package.
    test "is judged by the type as stored, not as the form last read it", ctx do
      stale = %{ctx.package | series_mode: nil}
      insert(:participant, meeting: ctx.first)

      changes = [
        %{series_mode: :flexible, series_min_occurrences: 2, series_max_occurrences: 5},
        %{fixed_dates: false},
        %{max_participants: 1}
      ]

      # Nothing is upcoming but the first date, now running, so only the
      # people on it stand in the way.
      {:ok, _cancelled} = PlannedSessions.cancel(ctx.second, ctx.user.id, withdraw: true)
      times!(ctx.first, ago(10), DateTime.add(ago(10), 60, :minute))

      for change <- changes do
        assert {:error, changeset} = MeetingTypes.update_meeting_type(stale, change)
        assert errors_on(changeset).series_mode == [@refusal]
      end

      assert %{series_mode: :package, fixed_dates: true, max_participants: 3} =
               Repo.reload!(ctx.package)
    end

    test "can be saved from a stale form that leaves the package as it is", ctx do
      stale = %{ctx.package | series_mode: nil}
      insert(:participant, meeting: ctx.first)

      assert {:ok, _type} = MeetingTypes.update_meeting_type(stale, %{series_mode: :package})
      assert {:ok, _type} = MeetingTypes.update_meeting_type(stale, %{max_participants: 6})
      assert Repo.reload!(ctx.package).series_mode == :package
    end

    test "can change while nobody is, and other settings always", ctx do
      assert {:ok, %{series_mode: nil} = single} =
               MeetingTypes.update_meeting_type(ctx.package, %{series_mode: nil})

      assert {:ok, %{series_mode: :package} = package} =
               MeetingTypes.update_meeting_type(single, %{series_mode: :package})

      insert(:participant, meeting: ctx.first)

      assert {:ok, %{name: "Renamed"}} =
               MeetingTypes.update_meeting_type(package, %{name: "Renamed"})
    end
  end

  describe "open?/3" do
    defp open_with(ctx, seats_left, sessions \\ nil) do
      sessions = sessions || PackageDates.sessions(ctx.package)
      left = sessions |> Enum.map(& &1.id) |> Enum.zip(seats_left) |> Map.new()
      PackageDates.open?(sessions, left, DateTime.utc_now())
    end

    test "needs at least two dates, each open for sign-up with a seat left", ctx do
      assert open_with(ctx, [3, 1])
      refute open_with(ctx, [3, 0])
      refute open_with(ctx, [3], [ctx.first])
      refute open_with(ctx, [], [])

      closed = %{ctx.second | registration_closes_at: ago(1)}
      refute open_with(ctx, [3, 3], [ctx.first, closed])
      refute open_with(ctx, [3, 3], [%{ctx.first | start_time: ago(1)}, ctx.second])
    end

    test "takes no more than 26 dates", ctx do
      sessions = for _date <- 1..27, do: %{ctx.first | id: UUID.generate()}

      assert open_with(ctx, List.duplicate(1, 26), Enum.take(sessions, 26))
      refute open_with(ctx, List.duplicate(1, 27), sessions)
    end
  end
end
