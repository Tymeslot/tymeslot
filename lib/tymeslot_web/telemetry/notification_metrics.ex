defmodule TymeslotWeb.Telemetry.NotificationMetrics do
  @moduledoc """
  Email delivery, and the notifications sent to hosts' automation channels.
  """

  import Telemetry.Metrics, except: [counter: 1, counter: 2]
  import TymeslotWeb.Telemetry, only: [counter: 2]

  alias TymeslotWeb.Telemetry, as: Dashboard

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Dashboard.tab(
      [
        summary("swoosh.deliver.stop.duration",
          unit: {:native, :millisecond},
          description: "Time the mail provider took to accept an email"
        ),
        counter("swoosh.deliver.stop.count",
          tags: [:result],
          tag_values: &delivery_result/1,
          description: "Emails handed to the mail provider, by outcome"
        ),
        counter("swoosh.deliver.exception.count",
          description: "Email deliveries that raised before the mail provider answered"
        ),
        counter("tymeslot.email.job.count",
          tags: [:action, :result],
          description:
            "Runs of the jobs that send email, by kind of email and whether it was delivered, " <>
              "discarded, snoozed or will be retried"
        ),
        counter("tymeslot.automation.delivery.count",
          tags: [:channel, :event_type, :result],
          description:
            "Notifications sent to webhooks, Slack and Telegram, by meeting event and outcome"
        ),
        counter("tymeslot.automation.channel_changed.count",
          tags: [:channel, :change, :reason],
          description:
            "Automation channels connected, disabled or deleted, and why a channel was disabled"
        )
      ],
      "notifications"
    )
  end

  defp delivery_result(%{error: _error}), do: %{result: :error}
  defp delivery_result(_metadata), do: %{result: :ok}
end
