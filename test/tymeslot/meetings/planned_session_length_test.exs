defmodule Tymeslot.Meetings.PlannedSessionLengthTest do
  @moduledoc """
  A planned session of a length of its own, rather than its meeting type's:
  planning it, and what moves or books onto it.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :bookings
  @moduletag :integration

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.Bookings.RescheduleSeat
  alias Tymeslot.BookingSeries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  setup do
    TestMocks.setup_calendar_mocks()

    user = insert(:user, name: "Host")
    insert(:profile, user: user, timezone: "Etc/UTC")

    type =
      insert(:meeting_type,
        user: user,
        duration_minutes: 90,
        max_participants: 5,
        fixed_dates: true
      )

    %{user: user, type: type}
  end

  defp at(days, time),
    do: Date.utc_today() |> Date.add(days) |> DateTime.new!(time, "Etc/UTC")

  defp plan!(type, starts_at, opts \\ []) do
    {:ok, session} = PlannedSessions.add(type, type.user_id, starts_at, opts)
    session
  end

  test "a session planned with its own length ends then", ctx do
    starts_at = at(5, ~T[10:00:00])
    session = plan!(ctx.type, starts_at, duration_minutes: 240)

    assert Repo.reload!(session).end_time == DateTime.add(starts_at, 240, :minute)
    assert Repo.reload!(session).duration == 240
  end

  test "a session planned without one lasts as long as its type", ctx do
    starts_at = at(5, ~T[10:00:00])
    session = plan!(ctx.type, starts_at)

    assert Repo.reload!(session).end_time == DateTime.add(starts_at, 90, :minute)
    assert Repo.reload!(session).duration == 90
  end

  test "takes the lengths a meeting type takes, and refuses any other", ctx do
    for minutes <- [0, 4, 47, 1445, -30, "60"] do
      assert {minutes, {:error, :invalid_duration}} ==
               {minutes,
                PlannedSessions.add(ctx.type, ctx.user.id, at(5, ~T[10:00:00]),
                  duration_minutes: minutes
                )}
    end

    assert Repo.all(MeetingSchema) == []

    assert plan!(ctx.type, at(5, ~T[10:00:00]), duration_minutes: 5).duration == 5
    assert plan!(ctx.type, at(7, ~T[10:00:00]), duration_minutes: 1440).duration == 1440
  end

  test "the type's own length is taken, even one saved off the usual step", ctx do
    type =
      insert(:meeting_type,
        user: ctx.user,
        duration_minutes: 47,
        max_participants: 5,
        fixed_dates: true
      )

    assert plan!(type, at(5, ~T[10:00:00]), duration_minutes: 47).duration == 47
  end

  test "the whole of its length is kept free of the host's other bookings", ctx do
    plan!(ctx.type, at(5, ~T[13:00:00]))

    assert {:error, :time_conflict} =
             PlannedSessions.add(ctx.type, ctx.user.id, at(5, ~T[10:00:00]),
               duration_minutes: 240
             )

    assert {:ok, _session} = PlannedSessions.add(ctx.type, ctx.user.id, at(5, ~T[10:00:00]))
  end

  test "moving the session keeps its length", ctx do
    session = plan!(ctx.type, at(5, ~T[10:00:00]), duration_minutes: 240)

    assert {:ok, moved} = PlannedSessions.move(session, ctx.user.id, at(6, ~T[09:00:00]), nil)
    assert moved.end_time == at(6, ~T[13:00:00])
  end

  test "a seat moved onto a session of another length takes that session's times", ctx do
    first = plan!(ctx.type, at(5, ~T[10:00:00]))
    longer = plan!(ctx.type, at(6, ~T[10:00:00]), duration_minutes: 240)
    seat = insert(:participant, meeting: first)

    assert {:ok, %{meeting: joined}} =
             RescheduleSeat.execute(
               seat.management_token,
               %{
                 date: Date.to_iso8601(DateTime.to_date(longer.start_time)),
                 time: "10:00",
                 duration: "90min",
                 user_timezone: "Etc/UTC"
               },
               ctx.user.id
             )

    assert joined.id == longer.id
    assert joined.end_time == at(6, ~T[14:00:00])
  end

  test "a series lists each session with its own end", ctx do
    type =
      insert(:meeting_type,
        user: ctx.user,
        duration_minutes: 90,
        max_participants: 5,
        fixed_dates: true,
        series_mode: :flexible,
        series_min_occurrences: 2,
        series_max_occurrences: 4
      )

    starts = [at(5, ~T[10:00:00]), at(6, ~T[10:00:00])]
    plan!(type, hd(starts))
    plan!(type, List.last(starts), duration_minutes: 240)

    assert {:ok, occurrences} = BookingSeries.preview(type, starts)
    assert Enum.map(occurrences, & &1.status) == [:available, :available]
    assert Enum.map(occurrences, & &1.end) == [at(5, ~T[11:30:00]), at(6, ~T[14:00:00])]
  end

  describe "a series picked from dates close together" do
    setup ctx do
      %{
        series:
          insert(:meeting_type,
            user: ctx.user,
            duration_minutes: 90,
            max_participants: 5,
            fixed_dates: true,
            series_mode: :flexible,
            series_min_occurrences: 2,
            series_max_occurrences: 4
          )
      }
    end

    test "takes dates shorter than the type that do not overlap", %{series: type} do
      starts = [at(5, ~T[10:00:00]), at(5, ~T[11:00:00])]
      for start <- starts, do: plan!(type, start, duration_minutes: 30)

      assert {:ok, occurrences} = BookingSeries.preview(type, starts)
      assert Enum.map(occurrences, & &1.status) == [:available, :available]
      assert Enum.map(occurrences, & &1.end) == [at(5, ~T[10:30:00]), at(5, ~T[11:30:00])]
    end

    test "refuses a date that is longer than the type and runs into the next", %{series: type} do
      plan!(type, at(5, ~T[10:00:00]), duration_minutes: 240)

      assert BookingSeries.preview(type, [at(5, ~T[10:00:00]), at(5, ~T[12:00:00])]) ==
               {:error, :overlapping_starts}
    end
  end
end
