defmodule Tymeslot.Integrations.Shared.FailureLevelTest do
  use ExUnit.Case, async: true

  @moduletag :integrations

  alias Tymeslot.Integrations.Shared.FailureLevel

  # Each as a provider client reports it.
  @expected [
    # Outages, and the breaker that follows one.
    :timeout,
    :network_error,
    :server_error,
    :service_unavailable,
    :server_unresponsive,
    :circuit_open,
    {:rate_limited, 30},
    {:http_error, 503, "busy"},
    %Req.TransportError{reason: :nxdomain},
    # Things that are not there.
    :not_found,
    :gone,
    :sync_token_expired,
    :delta_link_expired,
    {:http_error, 404, ""},
    {:http_error, 410},
    # What the owner entered.
    :endpoint_not_found,
    :unauthorized,
    :forbidden,
    :private_address,
    :tls_error,
    :malformed_xml,
    {:unexpected_status, 302},
    {:unexpected_status, 418},
    {:invalid_api_key, "Invalid API key"},
    "Token refresh failed: invalid_grant",
    # This deployment's own OAuth app refused, reported once by the refresh.
    :oauth_client_rejected,
    "Token refresh failed: invalid_client",
    # Answers that cannot be used.
    :response_too_large,
    :unreadable_calendar_data,
    # A write whose answer was lost to one of them.
    {:unconfirmed, :service_unavailable}
  ]

  @unanticipated [
    :boom,
    :refused,
    {:unconfirmed, :boom},
    nil,
    "Something broke",
    {:soap_fault, "ErrorInternal"},
    {:http_error, 400, "Bad Request"},
    {:unexpected_status, 204},
    %RuntimeError{message: "timeout"}
  ]

  test "a failure nobody has to act on is a warning" do
    assert Enum.reject(@expected, &(FailureLevel.of(&1) == :warning)) == []
  end

  test "a reason nobody anticipated is an error" do
    assert Enum.reject(@unanticipated, &(FailureLevel.of(&1) == :error)) == []
  end

  test "an error tuple takes the level of its reason, whatever its message says" do
    assert FailureLevel.of({:error, :timeout}) == :warning
    assert FailureLevel.of({:error, :not_found, "Event not found"}) == :warning
    assert FailureLevel.of({:error, :boom}) == :error
    assert FailureLevel.of({:error, :boom, "timeout"}) == :error
  end
end
