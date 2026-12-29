defmodule Tymeslot.Infrastructure.BreakerOutcomeTest do
  use ExUnit.Case, async: true

  @moduletag :infrastructure

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]

  alias Ecto.Changeset
  alias Tymeslot.Infrastructure.BreakerOutcome
  alias Tymeslot.Infrastructure.HTTPClient
  alias Tymeslot.Integrations.Calendar.Google.ApiStatus
  alias Tymeslot.Integrations.Shared.ApiResponse

  describe "classify/1" do
    test "classifies :ok as :success" do
      assert BreakerOutcome.classify(:ok) == :success
    end

    test "classifies {:ok, _} as :success" do
      assert BreakerOutcome.classify({:ok, %{room_id: "abc"}}) == :success
    end

    test "classifies {:provider_error, _} as :failure regardless of reason shape" do
      assert BreakerOutcome.classify({:provider_error, :timeout}) == :failure
      assert BreakerOutcome.classify({:provider_error, "server on fire"}) == :failure
    end

    test "classifies a nested {:error, :circuit_open} as :ignore" do
      assert BreakerOutcome.classify({:error, :circuit_open}) == :ignore
    end

    test "classifies an unrecognised term as :success, matching execute_function/2's normalisation" do
      assert BreakerOutcome.classify(:some_other_value) == :success
      assert BreakerOutcome.classify(%{room_id: "abc"}) == :success
    end

    test "classifies transport reasons as :failure" do
      for reason <- [
            :timeout,
            :network_error,
            :closed,
            :econnrefused,
            :econnreset,
            :ehostunreach,
            :enetunreach,
            :etimedout,
            :nxdomain,
            :closed_by_peer,
            :socket_closed_remotely
          ] do
        assert BreakerOutcome.classify({:error, reason}) == :failure,
               "expected #{inspect(reason)} to classify as :failure"
      end
    end

    test "classifies transport exception structs as :failure" do
      assert BreakerOutcome.classify({:error, %Req.TransportError{reason: :timeout}}) == :failure
      assert BreakerOutcome.classify({:error, %Req.TransportError{reason: :closed}}) == :failure

      assert BreakerOutcome.classify({:error, %Req.HTTPError{protocol: :http1, reason: :closed}}) ==
               :failure
    end

    # Taken through a real socket, so that the error is the one the client
    # returns rather than one this test supposes.
    test "classifies an answer that is not HTTP as :failure" do
      error = get_from_server_answering("this is not HTTP\r\n\r\n", [])

      assert {:error, %Req.HTTPError{reason: :invalid_status_line}} = error
      assert BreakerOutcome.classify(error) == :failure
      assert BreakerOutcome.classify(ApiResponse.handle_tagged(error, label: "Zoom")) == :failure
    end

    # An API key with a line break in it, for one: every request with it fails
    # alike, and none of them says anything about the server.
    test "classifies a request the client refuses to send as :ignore" do
      error = get_from_server_answering("", [{"authorization", "key\nwith a line break"}])

      assert {:error, %Req.HTTPError{reason: {:invalid_header_value, _name, _value}}} = error
      assert BreakerOutcome.classify(error) == :ignore
    end

    test "classifies {:http_error, status, body} by status" do
      for status <- [500, 501, 503, 429, 408] do
        assert BreakerOutcome.classify({:error, {:http_error, status, "body"}}) == :failure,
               "expected status #{status} to classify as :failure"
      end

      for status <- [400, 401, 403, 404] do
        assert BreakerOutcome.classify({:error, {:http_error, status, "body"}}) == :ignore,
               "expected status #{status} to classify as :ignore"
      end
    end

    test "classifies {:http_error, status} (no body) the same as the three-tuple form" do
      assert BreakerOutcome.classify({:error, {:http_error, 500}}) == :failure
      assert BreakerOutcome.classify({:error, {:http_error, 404}}) == :ignore
    end

    test "classifies an Ecto.Changeset error as :ignore" do
      changeset =
        Changeset.add_error(Changeset.change({%{}, %{name: :string}}), :name, "can't be blank")

      assert BreakerOutcome.classify({:error, changeset}) == :ignore
    end

    test "classifies an unrecognised error reason as :ignore" do
      assert BreakerOutcome.classify({:error, :insufficient_scope}) == :ignore
      assert BreakerOutcome.classify({:error, :not_found}) == :ignore
      assert BreakerOutcome.classify({:error, "misconfigured"}) == :ignore
    end

    test "classifies a 3-element {:error, reason, message} tuple by its reason, ignoring the message" do
      assert BreakerOutcome.classify({:error, :network_error, "Network error: timeout"}) ==
               :failure

      assert BreakerOutcome.classify({:error, :rate_limited, "Too many requests"}) == :failure

      assert BreakerOutcome.classify({:error, :unauthorized, "Token expired or invalid"}) ==
               :ignore

      assert BreakerOutcome.classify({:error, :not_found, "Calendar not found"}) == :ignore
      assert BreakerOutcome.classify({:error, :gone, "sync token expired"}) == :ignore
    end

    test "classifies :rate_limited and :service_unavailable as :failure" do
      assert BreakerOutcome.classify({:error, :rate_limited}) == :failure
      assert BreakerOutcome.classify({:error, :service_unavailable}) == :failure
    end

    test "classifies :server_error as :failure, matching the 5xx status form" do
      # The name the calendar clients (`CalDAV.Http`, `Exchange.Client`) give a
      # 5xx once they have classified it, so it has to score the same as the
      # raw status the line below scores.
      assert BreakerOutcome.classify({:error, :server_error}) == :failure
      assert BreakerOutcome.classify({:error, {:http_error, 500, "body"}}) == :failure

      assert BreakerOutcome.classify({:error, :server_error, "The server reported an error"}) ==
               :failure
    end

    # Scored through the calendar clients' own response envelope, so the test
    # follows the reason those clients actually return rather than a copy of it.
    test "counts an undecodable success body as a transient :failure" do
      result =
        ApiResponse.handle({:ok, %Req.Response{status: 200, body: "<html>proxy</html>"}},
          label: "Google Calendar"
        )

      assert {:error, :malformed_response, _message} = result
      assert BreakerOutcome.classify(result) == :failure
      assert BreakerOutcome.transient?(:malformed_response)
    end

    test "ignores a 403 whose body will not decode, as it does any other 4xx refusal" do
      result =
        ApiResponse.handle({:ok, %Req.Response{status: 403, body: "<html>denied</html>"}},
          label: "Google Calendar",
          custom: &ApiStatus.classify/1
        )

      assert {:error, :refused, _message} = result
      assert BreakerOutcome.classify(result) == :ignore
      refute BreakerOutcome.transient?(:refused)
    end
  end

  test "a write whose answer was lost counts as what lost it" do
    assert BreakerOutcome.classify({:error, {:unconfirmed, :service_unavailable}}) == :failure

    assert BreakerOutcome.classify({:error, {:unconfirmed, :precondition_failed}}) ==
             BreakerOutcome.classify({:error, :precondition_failed})
  end

  describe "classify_per_account_limits/1" do
    test "a rate limit in any of its shapes is ignored" do
      for result <- [
            {:error, {:http_error, 429, "Too many requests"}},
            {:error, {:http_error, 429}},
            {:error, :rate_limited, "Rate limited"},
            {:error, {:rate_limited, 30}},
            {:provider_error, {:http_error, 429, "Too many requests"}},
            {:error, :rate_limited, "User Rate Limit Exceeded (userRateLimitExceeded)"},
            {:error, :rate_limited, "Rate Limit Exceeded (rateLimitExceeded)"},
            {:error, :rate_limited, "Calendar usage limits exceeded. (quotaExceeded)"}
          ] do
        assert BreakerOutcome.classify_per_account_limits(result) == :ignore, inspect(result)
      end
    end

    test "a limit on the whole app counts, since it stops every account" do
      for code <- ~w(dailyLimitExceeded dailyLimitExceededUnreg servingLimitExceeded) do
        result = {:error, :rate_limited, "Limit Exceeded (#{code})"}
        assert BreakerOutcome.classify_per_account_limits(result) == :failure, code
      end
    end

    test "everything else is classified as classify/1 would" do
      for result <- [
            {:ok, :room},
            {:error, {:http_error, 503, "Unavailable"}},
            {:error, :timeout},
            {:provider_error, :down},
            {:error, {:http_error, 404, "Not found"}}
          ] do
        assert BreakerOutcome.classify_per_account_limits(result) ==
                 BreakerOutcome.classify(result),
               inspect(result)
      end
    end
  end

  describe "permanent_credential_error?/1" do
    test "recognises atom markers for a rejected or expired grant" do
      assert BreakerOutcome.permanent_credential_error?(:unauthorized)
      assert BreakerOutcome.permanent_credential_error?(:invalid_credentials)
      assert BreakerOutcome.permanent_credential_error?(:token_expired)
    end

    test "recognises string markers as whole-word tokens" do
      assert BreakerOutcome.permanent_credential_error?("invalid_grant")
      assert BreakerOutcome.permanent_credential_error?("OAuth error: invalid_grant detected")
      assert BreakerOutcome.permanent_credential_error?("access_denied by the provider")
      assert BreakerOutcome.permanent_credential_error?("refused: interaction_required")
      assert BreakerOutcome.permanent_credential_error?("refused: consent_required")
    end

    test "does not match a string marker embedded in a longer token" do
      refute BreakerOutcome.permanent_credential_error?("invalid_grant_period_started")
    end

    test "does not treat 'unauthorized origin' as a credential error, unlike the atom form" do
      refute BreakerOutcome.permanent_credential_error?("unauthorized origin")
    end

    test "recognises the marker inside an {:exception, message} tuple" do
      assert BreakerOutcome.permanent_credential_error?({:exception, "invalid_grant"})
      refute BreakerOutcome.permanent_credential_error?({:exception, "some other failure"})
    end

    test "recognises an API key the server refused, but not a server out of reach" do
      assert BreakerOutcome.permanent_credential_error?({:invalid_api_key, "Invalid API key"})
      refute BreakerOutcome.permanent_credential_error?({:unreachable, "Invalid API key"})
    end

    test "returns false for non-UTF-8 binaries instead of raising" do
      refute BreakerOutcome.permanent_credential_error?(<<0xFF, 0xFE>>)
    end

    test "returns false for an unrecognised atom or other term" do
      refute BreakerOutcome.permanent_credential_error?(:some_other_atom)
      refute BreakerOutcome.permanent_credential_error?(%{})
      refute BreakerOutcome.permanent_credential_error?(nil)
    end
  end

  describe "client_rejected?/1" do
    @client_refusals ~w(invalid_client deleted_client disabled_client)

    test "recognises a refusal of the app itself, which is no account owner's to fix" do
      reasons =
        [:oauth_client_rejected, {:exception, "invalid_client"}] ++
          Enum.map(@client_refusals, &"Token refresh failed: #{&1}")

      assert Enum.reject(reasons, &BreakerOutcome.client_rejected?/1) == []
      assert Enum.filter(reasons, &BreakerOutcome.permanent_credential_error?/1) == []
    end

    test "leaves a client refused for one account to that account's owner" do
      reason = "Token refresh failed: unauthorized_client"

      refute BreakerOutcome.client_rejected?(reason)
      assert BreakerOutcome.permanent_credential_error?(reason)
    end

    test "does not take a refused grant, an outage or another term for one" do
      reasons = [
        "Token refresh failed: invalid_grant",
        "Token refresh failed: HTTP 503 (see logs for details)",
        "invalid_client_id",
        :unauthorized,
        nil,
        %{},
        <<0xFF, 0xFE>>
      ]

      assert Enum.filter(reasons, &BreakerOutcome.client_rejected?/1) == []
    end

    test "is no failure of the provider's" do
      assert BreakerOutcome.classify({:error, :oauth_client_rejected}) == :ignore
    end
  end

  describe "oauth_outage?/1" do
    test "recognises the codes a provider reports its own outage with, and no refusal" do
      assert BreakerOutcome.oauth_outage?("Token refresh failed: temporarily_unavailable")
      assert BreakerOutcome.oauth_outage?("Token refresh failed: server_error")
      refute BreakerOutcome.oauth_outage?("Token refresh failed: invalid_grant")
      refute BreakerOutcome.oauth_outage?("Token refresh failed: invalid_client")
    end
  end

  describe "error_tokens/1" do
    test "splits a reason into lowercased whole-word tokens" do
      assert BreakerOutcome.error_tokens("OAuth error: invalid_client detected") ==
               ["oauth", "error", "invalid_client", "detected"]
    end

    test "returns an empty list for a non-UTF-8 binary instead of raising" do
      assert BreakerOutcome.error_tokens(<<0xFF, 0xFE>>) == []
    end
  end

  describe "failure_summary/1" do
    test "names a transport reason" do
      assert BreakerOutcome.failure_summary({:error, :econnrefused}) == "econnrefused"
      assert BreakerOutcome.failure_summary({:error, :timeout, "gave up"}) == "timeout"
    end

    test "names an HTTP status and never the response body" do
      assert BreakerOutcome.failure_summary({:error, {:http_error, 503, "token=abc"}}) ==
               "HTTP 503"

      assert BreakerOutcome.failure_summary({:error, {:http_error, 429}}) == "HTTP 429"
    end

    test "names an exception by module and its atom reason, never its message" do
      error = %Req.TransportError{reason: :nxdomain}

      assert BreakerOutcome.failure_summary({:error, error}) == "Req.TransportError (nxdomain)"
    end

    test "keeps the transport reason a calendar client folded into :network_error" do
      result =
        {:error, :network_error, "Network error: %Req.TransportError{reason: :nxdomain}"}

      assert BreakerOutcome.failure_summary(result) == "network_error (nxdomain)"
    end

    test "copies nothing but a known transport reason out of the message" do
      assert BreakerOutcome.failure_summary(
               {:error, :network_error, "Network error: Bearer sk_live_abc rejected"}
             ) == "network_error"

      assert BreakerOutcome.failure_summary({:error, :timeout, "timeout after 8s"}) == "timeout"
      assert BreakerOutcome.failure_summary({:error, :server_error, "HTTP 503"}) == "server_error"
    end

    test "tags an explicit provider error, but drops free text that may carry credentials" do
      assert BreakerOutcome.failure_summary({:provider_error, :rate_limited}) ==
               "provider error: rate_limited"

      assert BreakerOutcome.failure_summary({:provider_error, "Bearer sk_live_abc failed"}) ==
               "provider error: unclassified"
    end
  end

  defp get_from_server_answering(answer, headers) do
    with_scoped_config(:tymeslot, :req_test_plug, nil)

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listener)
         _request = :gen_tcp.recv(socket, 0)
         :gen_tcp.send(socket, answer)
         :gen_tcp.close(socket)
       end}
    )

    HTTPClient.get("http://127.0.0.1:#{port}/", headers)
  end
end
