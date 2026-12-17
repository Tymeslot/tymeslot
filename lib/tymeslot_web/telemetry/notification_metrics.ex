defmodule TymeslotWeb.Telemetry.NotificationMetrics do
  @moduledoc """
  Email delivery, and the notifications sent to hosts' automation channels.
  """

  import Telemetry.Metrics

  alias TymeslotWeb.Telemetry

  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    Telemetry.tab(
      [
        summary("swoosh.deliver.stop.duration", unit: {:native, :millisecond}),
        counter("swoosh.deliver.stop.count",
          tags: [:result],
          tag_values: &delivery_result/1,
          description: "Emails handed to the mail provider, by outcome"
        ),
        counter("swoosh.deliver.exception.count")
      ],
      "notifications"
    )
  end

  defp delivery_result(%{error: _error}), do: %{result: :error}
  defp delivery_result(_metadata), do: %{result: :ok}
end
