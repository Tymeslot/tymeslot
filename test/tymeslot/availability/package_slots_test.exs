defmodule Tymeslot.Availability.PackageSlotsTest do
  @moduledoc """
  What a package offers: its first date alone, standing for all of them,
  and nothing at all while any one of them cannot be booked. The booking
  calendar, the public listing and the type's next date agree on it.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :availability
  @moduletag :bookings

  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Availability.SessionSlots
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.FixedDates
  alias Tymeslot.Repo
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks

  @query [:tymeslot, :repo, :query]

  setup do
    TestMocks.setup_calendar_mocks()

    user = insert(:user)
    insert(:profile, user: user, timezone: "Etc/UTC")
    package = fixed_date_type(user, series_mode: :package)

    [first, second, third] = for days <- [5, 12, 19], do: plan!(package, at(days))

    %{user: user, package: package, first: first, second: second, third: third}
  end

  defp fixed_date_type(user, attrs) do
    insert(
      :meeting_type,
      Keyword.merge(
        [user: user, duration_minutes: 60, max_participants: 3, fixed_dates: true],
        attrs
      )
    )
  end

  defp at(days),
    do: Date.utc_today() |> Date.add(days) |> DateTime.new!(~T[10:00:00], "Etc/UTC")

  defp plan!(type, starts_at) do
    {:ok, session} = PlannedSessions.add(type, type.user_id, starts_at)
    session
  end

  defp fill!(session), do: insert_list(3, :participant, meeting: session)
  defp change!(session, attrs), do: session |> Changeset.change(attrs) |> Repo.update!()

  # The days offered and their slots, over the next five weeks.
  defp offered(type) do
    today = Date.utc_today()
    until = Date.add(today, 35)

    slots =
      for {date, [_slot | _more] = slots} <-
            SessionSlots.range_slots(type, today, until, "Etc/UTC"),
          do: {date, slots}

    days = for {date, true} <- SessionSlots.days(type, today, until, "Etc/UTC"), do: date

    assert Enum.map(slots, &elem(&1, 0)) == days
    slots
  end

  defp assert_offers_nothing(%{package: package, user: user}) do
    assert offered(package) == []
    assert MeetingTypes.get_public_meeting_types(user.id) == []
    refute FixedDates.open_for_booking?(package)
    assert PlannedSessions.next_open(package) == nil
    assert PlannedSessions.next_open_by_type([package]) == %{package.id => nil}
  end

  describe "a package every date of which can be booked" do
    test "offers its first date alone", ctx do
      date = ctx.first.start_time |> DateTime.to_date() |> Date.to_iso8601()

      assert offered(ctx.package) == [
               {date, [%{time: "10:00 AM", seats_left: 3, capacity: 3}]}
             ]

      assert [%{id: listed}] = MeetingTypes.get_public_meeting_types(ctx.user.id)
      assert listed == ctx.package.id
      assert PlannedSessions.next_open(ctx.package).id == ctx.first.id
      assert %{id: next} = PlannedSessions.next_open_by_type([ctx.package])[ctx.package.id]
      assert next == ctx.first.id
    end

    test "has as many seats left as its fullest date", ctx do
      insert(:participant, meeting: ctx.first)
      insert(:participant, meeting: ctx.third)
      insert(:seat_hold, meeting: ctx.third)

      assert [{_date, [%{seats_left: 1}]}] = offered(ctx.package)
    end
  end

  describe "a package offers nothing" do
    test "once one of its dates is full", ctx do
      fill!(ctx.third)
      assert_offers_nothing(ctx)
    end

    test "once registration for one of its dates has closed", ctx do
      change!(ctx.second, registration_closes_at: DateTime.add(DateTime.utc_now(:second), -60))
      assert_offers_nothing(ctx)
    end

    test "once one of its dates has passed", ctx do
      ended = DateTime.add(DateTime.utc_now(:second), -1, :day)
      change!(ctx.first, start_time: DateTime.add(ended, -1, :hour), end_time: ended)
      assert_offers_nothing(ctx)
    end

    test "with a single date", ctx do
      for session <- [ctx.second, ctx.third],
          do: {:ok, _cancelled} = PlannedSessions.cancel(session, ctx.user.id)

      assert_offers_nothing(ctx)
    end
  end

  describe "beside types whose dates are booked one by one" do
    test "each type is judged by its own rule", ctx do
      single = fixed_date_type(ctx.user, [])
      full = plan!(single, at(6))
      open = plan!(single, at(13))
      fill!(full)
      fill!(ctx.third)

      assert SessionSlots.open_type_ids([ctx.package, single]) == MapSet.new([single.id])

      assert [{_date, [%{seats_left: 3}]}] = offered(single)

      by_type = PlannedSessions.next_open_by_type([ctx.package, single])
      assert by_type[ctx.package.id] == nil
      assert by_type[single.id].id == open.id
    end

    test "are read in as many queries for many types as for one of each", ctx do
      single = fixed_date_type(ctx.user, [])
      plan!(single, at(6))

      more =
        for {mode, hour} <- [{:package, 12}, {nil, 14}, {:package, 16}] do
          type = fixed_date_type(ctx.user, series_mode: mode)
          for days <- [5, 12], do: plan!(type, DateTime.add(at(days), hour - 10, :hour))
          type
        end

      few = [ctx.package, single]
      TelemetryCapture.attach([@query])

      assert MapSet.size(SessionSlots.open_type_ids(few)) == 2
      for_few = queries()

      assert MapSet.size(SessionSlots.open_type_ids(few ++ more)) == 5
      assert queries() == for_few
      assert for_few > 0

      assert map_size(PlannedSessions.next_open_by_type(few)) == 2
      for_few_next = queries()

      assert map_size(PlannedSessions.next_open_by_type(few ++ more)) == 5
      assert queries() == for_few_next
      assert for_few_next > 0
    end
  end

  defp queries(count \\ 0) do
    receive do
      {@query, _ref, _measurements, _metadata} -> queries(count + 1)
    after
      0 -> count
    end
  end
end
