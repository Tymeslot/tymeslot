defmodule Tymeslot.Workers.CalendarEventWorker.OutageWaitTest do
  @moduledoc """
  A change to an event already in a calendar waits hours for a calendar that is
  down, without outlasting the time its owner has to make the change by hand.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :calendar

  import Mox

  alias Tymeslot.Workers.CalendarEventWorker

  setup :verify_on_exit!

  for {action, status} <- [{"update", :confirmed}, {"delete", :cancelled}] do
    describe "an #{action} the calendar cannot take" do
      setup do
        meeting = booked(minutes: 3 * 24 * 60, status: unquote(status))
        %{args: %{"action" => unquote(action), "meeting_id" => meeting.id}}
      end

      test "waits a minute, then twice as long each time, up to an hour", %{args: args} do
        fail_writes(:server_error)

        waits = for waited <- 0..10, do: run(args, waited)

        assert waits ==
                 for(
                   seconds <- [60, 120, 240, 480, 960, 1920, 3600, 3600, 3600, 3600, 3600],
                   do: {:snooze, seconds}
                 )
      end

      test "gives up waiting after the last of them", %{args: args} do
        fail_writes(:server_error)

        assert {:error, "Calendar server did not recover" <> _rest} = run(args, 11)
      end

      for reason <- [
            :network_error,
            :timeout,
            :service_unavailable,
            :token_refresh_refused,
            :circuit_open,
            :rate_limited
          ] do
        test "waits out #{reason} too, for longer the longer it lasts", %{args: args} do
          fail_writes(unquote(reason))

          assert {:snooze, 1920} = run(args, 5)
        end
      end

      test "waits as long as the calendar asked, if that is longer", %{args: args} do
        fail_writes({:rate_limited, 500})

        assert {:snooze, 500} = run(args, 0)
      end

      test "is retried, not waited for, when the calendar answered no", %{args: args} do
        fail_writes(:forbidden)

        assert {:error, :forbidden} = run(args, 0)
      end
    end
  end

  test "a wait that would last past the start of the meeting is not begun" do
    meeting = booked(minutes: 10)
    args = %{"action" => "update", "meeting_id" => meeting.id}

    fail_writes(:server_error)
    assert {:snooze, 480} = run(args, 3)
    assert {:error, :server_error} = run(args, 4)

    fail_writes(:circuit_open)
    assert {:error, "Calendar server did not recover" <> _rest} = run(args, 4)
  end

  test "neither is one for a meeting under way" do
    meeting = booked(minutes: -5)

    fail_writes(:server_error)

    assert {:error, :server_error} =
             run(%{"action" => "update", "meeting_id" => meeting.id}, 0)
  end

  # Nobody can be told in time any more, and the calendar is still put right.
  test "a meeting that is over waits in full" do
    meeting = booked(minutes: -24 * 60, status: :cancelled)

    fail_writes(:server_error)

    assert {:snooze, 3600} = run(%{"action" => "delete", "meeting_id" => meeting.id}, 8)
  end

  test "a new booking keeps its own retries" do
    meeting = booked(minutes: 24 * 60)

    fail_writes(:server_error)

    assert {:error, :server_error} =
             run(%{"action" => "create", "meeting_id" => meeting.id}, 0)
  end

  defp booked(attrs) do
    {minutes, attrs} = Keyword.pop!(attrs, :minutes)
    start_time = DateTime.add(DateTime.utc_now(:second), minutes, :minute)

    insert(
      :meeting,
      [
        calendar_integration_id: insert(:calendar_integration, provider: "google").id,
        start_time: start_time,
        end_time: DateTime.add(start_time, 30, :minute)
      ] ++ attrs
    )
  end

  defp fail_writes(reason) do
    stub(Tymeslot.CalendarMock, :create_event, fn _data, _ctx -> {:error, reason} end)
    stub(Tymeslot.CalendarMock, :update_event, fn _id, _data, _ctx -> {:error, reason} end)
    stub(Tymeslot.CalendarMock, :delete_event, fn _id, _ctx, _opts -> {:error, reason} end)
  end

  defp run(args, waited),
    do: perform_job(CalendarEventWorker, args, meta: %{"snoozed" => waited})
end
