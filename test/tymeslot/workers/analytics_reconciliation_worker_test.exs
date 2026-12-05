defmodule Tymeslot.Workers.AnalyticsReconciliationWorkerTest do
  use Tymeslot.DataCase, async: true

  import Tymeslot.ConfigTestHelpers

  @moduletag :analytics
  @moduletag :database

  alias Oban.Cron.Expression
  alias Tymeslot.Infrastructure.ObanCron
  alias Tymeslot.Workers.AnalyticsReconciliationWorker

  test "perform/1 discards the {:ok, _} result and returns :ok regardless" do
    # The worker intentionally ignores the return value of Reconciliation.run/0
    # (fire-and-forget on the result).  Both the disabled path ({:ok, :disabled})
    # and the enabled path ({:ok, %{...}}) must yield :ok from perform/1.
    # Disabled path
    with_scoped_config(:tymeslot, :booking_analytics_enabled, false)
    assert :ok = AnalyticsReconciliationWorker.perform(%Oban.Job{args: %{}})

    # Enabled path — with an empty DB, reconciliation completes successfully
    with_scoped_config(:tymeslot, :booking_analytics_enabled, true)
    assert :ok = AnalyticsReconciliationWorker.perform(%Oban.Job{args: %{}})
  end

  # The cron service is off in test, so a typo in the schedule string or worker
  # module would otherwise ship silently. Guard it by asserting the worker is
  # in the shared crontab with a schedule Oban can actually parse.
  test "is registered in the shared crontab with a parseable schedule" do
    assert {schedule, AnalyticsReconciliationWorker} =
             List.keyfind(ObanCron.base_crontab(), AnalyticsReconciliationWorker, 1)

    assert {:ok, _expression} = Expression.parse(schedule)
  end
end
