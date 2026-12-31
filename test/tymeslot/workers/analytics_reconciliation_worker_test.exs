defmodule Tymeslot.Workers.AnalyticsReconciliationWorkerTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.AdminAlertsCaptureHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  @moduletag :analytics
  @moduletag :database

  alias Oban.Cron.Expression
  alias Tymeslot.Application.ObanCron
  alias Tymeslot.Workers.AnalyticsReconciliationWorker

  # Twelve people booked and nobody was seen looking: the page views are not
  # being recorded.
  test "perform/1 reconciles the week and alerts on what does not add up" do
    capture_scoped_admin_alerts()
    user = insert(:user)
    base = DateTime.utc_now(:second)

    for hour <- 1..12 do
      insert(:meeting,
        organizer_user_id: user.id,
        start_time: DateTime.add(base, hour, :hour),
        end_time: DateTime.add(base, hour * 60 + 30, :minute),
        visitor_hash: "booker-#{hour}"
      )
    end

    assert :ok = perform_job(AnalyticsReconciliationWorker, %{})

    assert_received {:send_alert, :analytics_tracking_anomaly,
                     %{kind: :converting_exceeds_unique}}
  end

  test "perform/1 is a no-op when booking analytics is disabled" do
    with_scoped_config(:tymeslot, :booking_analytics_enabled, false)
    assert :ok = perform_job(AnalyticsReconciliationWorker, %{})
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
