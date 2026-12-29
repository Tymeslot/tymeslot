defmodule Tymeslot.Meetings.CalendarWriteTimingTest do
  @moduledoc """
  Which time a calendar write that has waited carries, judged from the event as
  it is read before the write. The journeys on each provider are in
  `Tymeslot.Bookings.HostMoveDuringOutageTest`.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :meetings
  @moduletag :calendar

  import Mox
  import Tymeslot.WorkerTestHelpers, only: [booked_event: 1, booked_event: 2]

  alias Ecto.Changeset
  alias Tymeslot.Meetings.CalendarWriteTiming

  setup :verify_on_exit!

  setup do
    integration = insert(:calendar_integration, provider: "google")
    # Midday, so that it is the same day in the host's timezone as in UTC.
    start_time = DateTime.new!(Date.add(Date.utc_today(), 3), ~T[12:00:00])
    end_time = DateTime.add(start_time, 30, :minute)

    # In step with its calendar.
    meeting =
      insert(:meeting,
        organizer_user_id: integration.user_id,
        calendar_integration_id: integration.id,
        provider_event_id: "event-1",
        start_time: start_time,
        end_time: end_time,
        seen_calendar_end_time: end_time
      )

    %{meeting: meeting}
  end

  test "a write that has not waited is made without a read", %{meeting: meeting} do
    event_data = event_data(meeting)
    assert {:ok, ^event_data, :booked} = CalendarWriteTiming.settle(meeting, event_data, false)
  end

  describe "a write that waited" do
    test "carries the booking's time to an event left alone", %{meeting: meeting} do
      assert judged(meeting, booked_event(meeting)) == :booked
      assert meeting |> move(5) |> judged(booked_event(meeting)) == :booked
    end

    test "leaves a start the host alone has changed", %{meeting: meeting} do
      earlier = booked_event(meeting, start_at: DateTime.add(meeting.start_time, -15, :minute))

      assert {:kept, start_time, end_time} = judged(meeting, earlier)
      assert start_time == earlier.start_at
      assert end_time == meeting.end_time
    end

    test "overrules such a start for a new time of the booking", %{meeting: meeting} do
      earlier = booked_event(meeting, start_at: DateTime.add(meeting.start_time, -15, :minute))
      assert meeting |> move(5) |> judged(earlier) == :overruled
    end

    test "has nothing to overrule where the host chose the same new time", %{meeting: meeting} do
      moved = move(meeting, 5)
      assert judged(moved, booked_event(moved)) == :booked
    end

    test "leaves an event the host made all-day", %{meeting: meeting} do
      day = meeting.start_time |> DateTime.to_date() |> Date.add(2)
      all_day = all_day_event(meeting, day)

      assert judged(meeting, all_day) == {:kept, day, Date.add(day, 1)}
      assert meeting |> move(5) |> judged(all_day) == :overruled
    end

    # Accepted at the first read of its calendar: no news, and no move since.
    test "takes an accepted start for where the event was", %{meeting: meeting} do
      accepted = DateTime.add(meeting.start_time, 2, :hour)

      event =
        booked_event(meeting, start_at: accepted, end_at: DateTime.add(accepted, 30, :minute))

      meeting =
        put(meeting,
          accepted_calendar_start_time: accepted,
          seen_calendar_end_time: event.end_at
        )

      assert judged(meeting, event) == :booked

      assert {:kept, _start_time, _end_time} =
               judged(meeting, at(meeting, DateTime.add(accepted, 1, :hour)))
    end

    test "takes an accepted length for the event's own", %{meeting: meeting} do
      longer = DateTime.add(meeting.end_time, 30, :minute)
      meeting = put(meeting, seen_calendar_end_time: longer)

      assert judged(meeting, booked_event(meeting, end_at: longer)) == :booked
    end

    test "is made as it is when nothing says where the event was", %{meeting: meeting} do
      meeting = put(meeting, seen_calendar_end_time: nil)
      assert judged(meeting, at(meeting, DateTime.add(meeting.start_time, 1, :hour))) == :booked
    end

    test "judges a series the host made of the event by the series", %{meeting: meeting} do
      later = DateTime.add(meeting.start_time, 7, :day)

      occurrence =
        booked_event(meeting,
          start_at: later,
          end_at: DateTime.add(later, 30, :minute),
          recurrence_id: DateTime.to_iso8601(later)
        )

      series = booked_event(meeting, recurrence_rule: "FREQ=WEEKLY")

      assert judged(meeting, [occurrence, series]) == :booked
      assert judged(meeting, [occurrence]) == :booked
    end

    for reason <- [:circuit_open, :rate_limited, {:rate_limited, 30}, :server_error, :timeout] do
      test "waits on when the read meets #{inspect(reason)}", %{meeting: meeting} do
        answer({:error, unquote(Macro.escape(reason))})

        assert {:error, unquote(Macro.escape(reason))} =
                 CalendarWriteTiming.settle(meeting, event_data(meeting), true)
      end
    end

    # The write settles a missing event, and is refused in its own words.
    for reason <- [:not_found, :unauthorized, :forbidden, :unsupported] do
      test "is made unread when the read is answered #{reason}", %{meeting: meeting} do
        answer({:error, unquote(reason)})
        event_data = event_data(meeting)

        assert {:ok, ^event_data, :booked} = CalendarWriteTiming.settle(meeting, event_data, true)
      end
    end
  end

  describe "a written booking" do
    test "is what its calendar shows from then on", %{meeting: meeting} do
      moved = put(move(meeting, 5), accepted_calendar_start_time: meeting.start_time)

      assert :ok = CalendarWriteTiming.written(moved, event_data(moved), :booked)

      written = Repo.reload!(moved)
      assert written.seen_calendar_end_time == moved.end_time
      assert written.accepted_calendar_start_time == nil

      # So a second new time is told from a move by the host.
      assert written |> move(5) |> judged(booked_event(moved)) == :booked
    end

    test "does not take back an end a sync has recorded meanwhile", %{meeting: meeting} do
      longer = DateTime.add(meeting.end_time, 15, :minute)
      put(meeting, end_time: longer, seen_calendar_end_time: longer)

      assert :ok =
               CalendarWriteTiming.written(move(meeting, 5), event_data(meeting), :booked)

      assert Repo.reload!(meeting).seen_calendar_end_time == longer
    end

    test "given a new time during the write is not flagged for the host's", %{meeting: meeting} do
      event = at(meeting, DateTime.add(meeting.start_time, 1, :hour))
      move(meeting, 5)

      assert :ok = CalendarWriteTiming.written(meeting, event_data(meeting), {:kept, event})
      assert Repo.reload!(meeting).calendar_sync_status == nil
    end

    test "all-day on its own day is left at that, as a sync leaves it", %{meeting: meeting} do
      event = all_day_event(meeting, DateTime.to_date(meeting.start_time))

      assert :ok = CalendarWriteTiming.written(meeting, event_data(meeting), {:kept, event})
      assert Repo.reload!(meeting).calendar_sync_status == nil
    end
  end

  defp judged(meeting, events) do
    answer({:ok, List.wrap(events)})
    event_data = event_data(meeting)

    case CalendarWriteTiming.settle(meeting, event_data, true) do
      {:ok, written, {:kept, _event}} ->
        {:kept, written.start_time, written.end_time}

      {:ok, written, outcome} ->
        assert written == event_data
        outcome
    end
  end

  defp answer(answer),
    do: stub(Tymeslot.CalendarMock, :fetch_event, fn _ref, _meeting -> answer end)

  defp event_data(meeting),
    do: %{start_time: meeting.start_time, end_time: meeting.end_time, summary: "Intro"}

  defp at(meeting, start_at),
    do: booked_event(meeting, start_at: start_at, end_at: DateTime.add(start_at, 30, :minute))

  defp all_day_event(meeting, day) do
    booked_event(meeting,
      all_day: true,
      start_at: nil,
      end_at: nil,
      start_date: day,
      end_date: Date.add(day, 1)
    )
  end

  # As a reschedule does, which clears an accepted start with it.
  defp move(meeting, hours) do
    put(meeting,
      start_time: DateTime.add(meeting.start_time, hours, :hour),
      end_time: DateTime.add(meeting.end_time, hours, :hour),
      accepted_calendar_start_time: nil
    )
  end

  defp put(meeting, changes), do: meeting |> Changeset.change(changes) |> Repo.update!()
end
