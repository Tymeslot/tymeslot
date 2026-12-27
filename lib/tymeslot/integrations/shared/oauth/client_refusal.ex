defmodule Tymeslot.Integrations.Shared.OAuth.ClientRefusal do
  @moduledoc """
  Tells the operator that a provider refuses this deployment's OAuth app.

  A client secret that expired or was replaced, or an app deleted or disabled
  at the provider, makes the token endpoint refuse every account alike
  (`BreakerOutcome.client_rejected?/1`). No account owner can put that right,
  so none is told; the operator is, through error tracking and the admin alert
  a new error raises. Nothing else has to be done once the app is fixed: the
  accounts' own grants still stand, and the next refresh succeeds.

  `TokenEndpoint` reports here for every caller, so a job that fails on the
  refusal afterwards is not recorded again
  (`Tymeslot.Infrastructure.ErrorTracking.ObanOutcomes`).

  Each provider is one error, whichever account or job met the refusal:
  ErrorTracker groups by source file and line, so the recorded frame is
  synthetic and names the token endpoint's host as its file.
  """

  alias Tymeslot.Infrastructure.BreakerOutcome
  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Integrations.Shared.OAuth.ErrorParser

  @doc """
  Reports the refusal in a token endpoint's error response when it is of the
  app itself, with the caller's ids in `context`. Any other response is left
  to the caller.
  """
  @spec report(String.t(), integer(), term(), keyword()) :: :ok
  def report(token_url, status, body, context) do
    code = ErrorParser.error_code(status, body)

    if BreakerOutcome.client_rejected?(code) do
      host = URI.parse(token_url).host || "unknown host"

      ErrorTracking.report_error(
        :oauth_client_rejected,
        [{__MODULE__, :report, 4, [file: String.to_charlist(host), line: 0]}],
        context ++ [provider_host: host, error_code: code, status: status]
      )
    else
      :ok
    end
  end
end
