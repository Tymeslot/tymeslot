defmodule Tymeslot.Workers.CalendarQueueOrderTest do
  @moduledoc """
  What a busy `calendar_events` queue runs first: a booking's own writes,
  then a sync somebody asked for, then the syncs that run on their own.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Ecto.Query, only: [from: 2]
  import Tymeslot.Factory

  alias Tymeslot.Bookings.CalendarJobs
  alias Tymeslot.Integrations.Calendar.CalendarEventScheduler
  alias Tymeslot.Integrations.Calendar.SyncSchedule
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.FallbackSyncSweepWorker
  alias Tymeslot.Workers.SyncOutlookCalendarWorker

  @moduletag :workers
  @moduletag :calendar

  @providers ~w(google outlook ics_url exchange caldav)

  setup do
    integrations =
      for provider <- @providers,
          do: insert(:calendar_integration, provider: provider, is_active: true)

    assert :ok = perform_job(FallbackSyncSweepWorker, %{})
    assert length(waiting()) == length(@providers)

    %{integrations: integrations}
  end

  test "a booking's writes go before every sync that was already waiting" do
    [created, updated, replaced, deleted] = insert_list(4, :meeting)

    {:ok, _job} = CalendarEventScheduler.schedule_calendar_deletion(deleted.id)
    {:ok, _job} = CalendarEventScheduler.schedule_calendar_replacement(replaced.id, "event-1")
    {:ok, _scheduled} = CalendarJobs.schedule_job(updated, "update")
    {:ok, _scheduled} = CalendarJobs.schedule_job(created, "create")

    first = Enum.take(waiting(), 4)
    assert Enum.all?(first, &(&1.worker == inspect(CalendarEventWorker)))
    assert Enum.map(first, & &1.args["action"]) == ~w(create delete replace update)
  end

  test "a sync the host asks for goes before the ones that run on their own", ctx do
    {:ok, _job} = CalendarJobs.schedule_job(insert(:meeting), "update")

    for integration <- ctx.integrations do
      {:ok, _job} = SyncSchedule.request_sync(integration)
      [booking, requested | _on_their_own] = waiting()

      assert booking.worker == inspect(CalendarEventWorker)
      assert requested.args["calendar_integration_id"] == integration.id

      Repo.delete_all(from(j in Oban.Job, where: j.id == ^requested.id))
    end
  end

  test "a change Outlook reports waits with the syncs that run on their own" do
    {:ok, _job} =
      Oban.insert(SyncOutlookCalendarWorker.new(%{"calendar_integration_id" => 1}))

    {:ok, _job} = CalendarJobs.schedule_job(insert(:meeting), "update")

    assert hd(waiting()).worker == inspect(CalendarEventWorker)
  end

  # In the order Oban takes them, once all of them are due.
  defp waiting do
    [queue: :calendar_events]
    |> all_enqueued()
    |> Enum.sort_by(&{&1.priority, &1.id})
  end
end
