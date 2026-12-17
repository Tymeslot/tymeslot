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

    test "the count carries the status class and nothing that identifies the request" do
      assert metric([:tymeslot, :http, :request, :count]).tags == [:status_class]
    end
  end

  describe "the provider operation counters" do
    for operation <- ~w(calendar_get_events_range calendar_create_event calendar_update_event
                        calendar_delete_event calendar_fetch_event calendar_find_moved_event)a do
      test "count #{operation} by provider and status" do
        assert %{tags: [:provider, :status]} =
                 metric([:tymeslot, :calendar, unquote(operation), :count])
      end
    end

    for operation <- ~w(create_room create_join_url update_room delete_room)a do
      test "count the video #{operation} by provider and status" do
        assert %{tags: [:provider, :status]} =
                 metric([:tymeslot, :video, unquote(operation), :count])
      end
    end
  end

  test "circuit breaker transitions are grouped by kind and provider, never by name" do
    assert %{tags: [:kind, :provider, :old_state, :new_state]} =
             metric([:tymeslot, :circuit_breaker, :state_change, :count])
  end
end
