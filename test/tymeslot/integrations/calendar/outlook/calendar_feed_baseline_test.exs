defmodule Tymeslot.Integrations.Calendar.Outlook.CalendarFeedBaselineTest do
  @moduledoc """
  A calendar's first read takes what its events show as the starting point
  of the bookings linked to them, so neither that read nor any later one,
  delta or bootstrap, acts on a difference that arose while nothing read
  the calendar; a change made after the first read is reconciled as usual.

  Only the HTTP client is stubbed, with Graph as this account sees it
  (`Tymeslot.Test.OutlookCalendarFeeds`).
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration
  @moduletag sync: :mox_global

  import Mox
  import Tymeslot.Test.OutlookCalendarFeeds

  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI, as: OutlookCalendarAPI
  alias Tymeslot.Integrations.Calendar.Outlook.SyncCycle
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Workers.EmailWorker

  # The circuit breaker runs the reads in its own process.
  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub_with(OutlookCalendarAPIMock, OutlookCalendarAPI)
    :ok
  end

  describe "bookings that had drifted in a shared calendar before its first read" do
    # Booked for 11:00 and moved to 15:00 in Pat's calendar; booked until
    # 14:00 and shortened to 13:30 there. Both before anything read it.
    defp drifted,
      do: [
        event("pat-1", "Moved", "2030-06-04T15:00:00", "2030-06-04T16:00:00"),
        event("pat-2", "Shortened", "2030-06-04T13:00:00", "2030-06-04T13:30:00")
      ]

    setup do
      graph(%{{:start, "pat-cal"} => page(drifted(), "pat-1")})
      integration = outlook(calendar_list: List.delete_at(calendar_list(), 1))

      moved = booking(integration, "pat-1", ~U[2030-06-04 11:00:00Z], ~U[2030-06-04 12:00:00Z])

      shortened =
        booking(integration, "pat-2", ~U[2030-06-04 13:00:00Z], ~U[2030-06-04 14:00:00Z])

      assert :ok = SyncCycle.run(integration)
      assert grid(integration) == %{"Moved" => "pat-cal", "Shortened" => "pat-cal"}

      %{integration: reload(integration), moved: moved, shortened: shortened}
    end

    test "are left alone by the calendar's weekly re-read", %{integration: integration} = ctx do
      week_ago = DateTime.utc_now(:second) |> DateTime.add(-8, :day) |> DateTime.to_iso8601()
      put_feed(integration, "pat-cal", %{"bootstrapped_at" => week_ago})

      graph(%{
        {:link, "pat-1"} => page([], "pat-1"),
        {:start, "pat-cal"} => page(drifted(), "pat-2")
      })

      assert :ok = SyncCycle.run(reload(integration))

      assert feed(integration, "pat-cal")["delta_link"] =~ "$deltatoken=pat-2"
      assert_untouched(ctx)
    end

    test "are left alone when a link Graph stopped honouring is replaced",
         %{integration: integration} = ctx do
      put_feed(integration, "pat-cal", %{"delta_link" => nil})
      graph(%{{:start, "pat-cal"} => page(drifted(), "pat-2")})

      assert :ok = SyncCycle.run(reload(integration))

      assert feed(integration, "pat-cal")["delta_link"] =~ "$deltatoken=pat-2"
      assert_untouched(ctx)
    end

    test "are reconciled for a change made after the first read", %{
      integration: integration,
      moved: moved,
      shortened: shortened
    } do
      graph(%{
        {:link, "pat-1"} =>
          page(
            [
              event("pat-1", "Moved", "2030-06-04T17:00:00", "2030-06-04T18:00:00"),
              event("pat-2", "Shortened", "2030-06-04T13:00:00", "2030-06-04T13:45:00")
            ],
            "pat-2"
          )
      })

      assert :ok = SyncCycle.run(integration)

      assert {:ok, %{calendar_sync_status: :externally_modified}} =
               MeetingQueries.get_meeting(moved.id)

      assert {:ok, %{end_time: ~U[2030-06-04 13:45:00Z]}} =
               MeetingQueries.get_meeting(shortened.id)
    end

    test "forget the accepted start once the calendar is back in step", %{
      integration: integration,
      moved: moved
    } do
      assert {:ok, %{accepted_calendar_start_time: ~U[2030-06-04 15:00:00Z]}} =
               MeetingQueries.get_meeting(moved.id)

      graph(%{
        {:link, "pat-1"} =>
          page([event("pat-1", "Moved", "2030-06-04T11:00:00", "2030-06-04T12:00:00")], "pat-2")
      })

      assert :ok = SyncCycle.run(integration)

      assert {:ok, %{accepted_calendar_start_time: nil, calendar_sync_status: nil}} =
               MeetingQueries.get_meeting(moved.id)
    end

    defp assert_untouched(%{moved: moved, shortened: shortened}) do
      assert {:ok, %{calendar_sync_status: nil, start_time: ~U[2030-06-04 11:00:00Z]}} =
               MeetingQueries.get_meeting(moved.id)

      assert {:ok, %{calendar_sync_status: nil, end_time: ~U[2030-06-04 14:00:00Z]}} =
               MeetingQueries.get_meeting(shortened.id)

      refute_enqueued(worker: EmailWorker)
    end
  end
end
