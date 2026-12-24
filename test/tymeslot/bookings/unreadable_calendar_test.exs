defmodule Tymeslot.Bookings.UnreadableCalendarTest do
  @moduledoc """
  A booking or a move is refused while the host's calendars cannot be read,
  however the read fails, and goes through once they can be.

  A server that hangs is the case that needs the deadline: nothing ever
  answers, so only `CalendarCheck` giving up ends the wait, and confirming
  then would book over whatever the host has added since the page rendered.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Bookings.Create
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.CalendarMock
  alias Tymeslot.Integrations.HealthCheck.AvailabilityRefusalSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.TestMocks

  @timezone "Etc/UTC"

  setup do
    TestMocks.setup_all_mocks()

    %{user: user} = create_always_bookable_profile(timezone: @timezone)
    meeting_type = insert(:meeting_type, user: user, duration_minutes: 15)
    date = Date.add(Date.utc_today(), 5)
    start_time = DateTime.new!(date, ~T[14:00:00], @timezone)

    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        meeting_type_id: meeting_type.id,
        start_time: start_time,
        end_time: DateTime.add(start_time, 15, :minute),
        duration: 15
      )

    %{user: user, meeting_type: meeting_type, date: date, meeting: meeting}
  end

  for {failure, name} <- [
        hang: "hangs",
        raise: "crashes the fetch",
        timeout: "times out",
        task_died: "loses its fetch task",
        network_error: "cannot be reached"
      ] do
    describe "a calendar that #{name}" do
      setup do
        fail_calendar(unquote(failure))
      end

      @tag :capture_log
      test "refuses a new booking until it can be read", ctx do
        assert {:error, :availability_unverifiable} = book(ctx)
        assert Repo.aggregate(MeetingSchema, :count) == 1
        assert refusals() == 1

        TestMocks.stub_no_calendar_events()

        assert {:ok, booked} = book(ctx)
        assert DateTime.compare(booked.start_time, ten_o_clock(ctx)) == :eq
      end

      @tag :capture_log
      test "leaves a rescheduled booking where it is until it can be read", ctx do
        assert {:error, :availability_unverifiable} = reschedule(ctx)

        assert DateTime.compare(
                 Repo.get!(MeetingSchema, ctx.meeting.id).start_time,
                 ctx.meeting.start_time
               ) == :eq

        assert refusals() == 1

        TestMocks.stub_no_calendar_events()

        assert {:ok, moved} = reschedule(ctx)
        assert DateTime.compare(moved.start_time, ten_o_clock(ctx)) == :eq
      end
    end
  end

  defp fail_calendar(:hang) do
    with_scoped_config(:tymeslot, :calendar_check_timeout_ms, 50)

    stub_fetch(fn ->
      receive do
        :never_sent -> {:ok, []}
      end
    end)
  end

  defp fail_calendar(:raise), do: stub_fetch(fn -> raise "adapter bug" end)
  defp fail_calendar(reason), do: stub_fetch(fn -> {:error, reason} end)

  defp stub_fetch(answer) do
    stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end -> answer.() end)
    :ok
  end

  defp refusals, do: Repo.aggregate(AvailabilityRefusalSchema, :sum, :refusals)

  defp ten_o_clock(%{date: date}), do: DateTime.new!(date, ~T[10:00:00], @timezone)

  defp book(%{user: user, meeting_type: meeting_type, date: date}) do
    Create.execute(
      %{
        date: date,
        time: "10:00",
        duration: "15min",
        user_timezone: @timezone,
        organizer_user_id: user.id,
        meeting_type_id: meeting_type.id
      },
      %{"name" => "Ada Attendee", "email" => "ada@example.com", "message" => ""}
    )
  end

  defp reschedule(%{user: user, meeting: meeting, date: date}) do
    Reschedule.execute(
      meeting.uid,
      %{
        date: Date.to_iso8601(date),
        time: "10:00 AM",
        duration: "15min",
        user_timezone: @timezone
      },
      user.id
    )
  end
end
