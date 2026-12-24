defmodule TymeslotWeb.Telemetry.IntegrationMetricsTest do
  use ExUnit.Case, async: true

  @moduletag :integrations
  @moduletag :unit

  alias TymeslotWeb.Telemetry.IntegrationMetrics

  defp metric(name), do: Enum.find(IntegrationMetrics.metrics(), &(&1.name == name))

  describe "the outbound request metrics" do
    for name <- [
          [:tymeslot, :http, :request, :count],
          [:tymeslot, :http, :request, :duration]
        ] do
      test "#{inspect(name)} groups responses by status class" do
        tags = metric(unquote(name)).tag_values

        assert %{status_class: "2xx"} = tags.(%{method: :get, status_code: 204})
        assert %{status_class: "4xx"} = tags.(%{method: :get, status_code: 404})
        assert %{status_class: "5xx"} = tags.(%{method: :get, status_code: 503})
      end

      test "#{inspect(name)} reports a request that got no answer as an error" do
        assert %{status_class: "error"} =
                 metric(unquote(name)).tag_values.(%{method: :post, status_code: 0})
      end
    end
  end
end
