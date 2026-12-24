defmodule Tymeslot.Workers.CalendarCachePruneLogTest do
  @moduledoc """
  The prune's log names the integrations it deleted old events from. Its
  lines are informational, below the level tests log at, so this module
  lowers the level for the whole node.
  """
  use Tymeslot.DataCase, async: false

  @moduletag :calendar
  @moduletag :workers
  @moduletag sync: :logger

  alias Tymeslot.Integrations.Calendar.Sync
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Workers.CalendarCachePruneWorker

  test "names each integration that lost old events, with how many" do
    now = DateTime.utc_now()
    [busy, quiet] = insert_pair(:calendar_integration, is_active: true)
    expired = Sync.window_past_days() + 90

    for {integration, days_ago} <- [{busy, expired}, {busy, expired + 1}, {quiet, 1}] do
      ends_at = DateTime.add(now, -days_ago, :day)

      insert(:provider_calendar_event,
        calendar_integration: integration,
        start_at: DateTime.add(ends_at, -1, :hour),
        end_at: ends_at
      )
    end

    LogCapture.attach(scope: :test, logger_level: :info)
    assert :ok = CalendarCachePruneWorker.perform(%Oban.Job{})

    named =
      for %{msg: msg, meta: meta} <- LogCapture.drain(),
          LogCapture.message_text(msg) =~ "Old calendar events pruned",
          do: {meta.calendar_integration_id, meta.old_events_pruned}

    assert named == [{busy.id, 2}]
  end
end
