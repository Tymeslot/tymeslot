defmodule Tymeslot.Integrations.Shared.FailureLevel do
  @moduledoc """
  The level a failed calendar call is logged at.

  A calendar call fails for many reasons nobody has to act on: the
  server is down, the event is gone, the owner mistyped an address or changed
  a password. Those are `:warning`. `:error` is kept for a reason nobody
  anticipated, which is what someone reading the log has to look at, so a
  reason this module does not know is an `:error`.

  Calendar reads, syncs and event writes take their level from here, as does
  the breaker they share with video calls, so one outage reads the same at
  every layer it passes. The lines a video provider writes itself do not:
  their reasons are often plain text, which says too little to be judged
  here. A layer whose caller logs the same failure stays silent instead
  (`quiet: true` in
  `Tymeslot.Integrations.Shared.ProviderBreakers.with_breaker/4`).

  Four groups are expected:

    * whatever `BreakerOutcome.transient?/1` calls an outage (timeouts,
      transport failures, 5xx, 408, 429), and an open breaker's refusal;
    * an answer that the thing asked for is not there, a sync cursor included;
    * a refusal of what the owner entered: the credentials, or an address
      where no calendar server answers;
    * a refusal of this deployment's OAuth app, which the token endpoint's
      client has already reported (`Shared.OAuth.ClientRefusal`).

  A Google or Microsoft 400 (`:refused`) is not among them. Their address and
  API are fixed, so a request they decline is Tymeslot's own mistake, while a
  self-hosted server's unmodelled 3xx or 4xx is its configuration.
  """

  alias Tymeslot.Infrastructure.BreakerOutcome

  @type level :: :warning | :error

  @missing [
    :not_found,
    :meeting_not_found,
    :gone,
    :event_absence_unproven,
    :sync_token_expired,
    :delta_link_expired
  ]

  @rejected_setup [
    :endpoint_not_found,
    :forbidden,
    :invalid_response,
    :malformed_xml,
    :method_not_allowed,
    :private_address,
    :tls_error
  ]

  # The server answered, with data that cannot be used. The sync keeps what it
  # has cached and asks again next cycle.
  @unusable_answers [:response_too_large, :unreadable_calendar_data]

  @expected [:circuit_open, :server_unresponsive] ++
              @missing ++ @rejected_setup ++ @unusable_answers

  @doc """
  The level for a failure, given as the reason or as the error tuple holding
  it (`{:error, reason}` or `{:error, reason, message}`).
  """
  @spec of(term()) :: level()
  def of({:error, reason}), do: of(reason)
  def of({:error, reason, _message}), do: of(reason)
  def of(reason), do: if(expected?(reason), do: :warning, else: :error)

  defp expected?(reason) when reason in @expected, do: true
  # A write that may have been made: it is as expected as what lost its answer.
  defp expected?({:unconfirmed, reason}), do: expected?(reason)
  # A calendar declining a booking's write for good (`Calendar.PermanentRefusal`).
  defp expected?({:refused, reason}), do: expected?(reason)
  defp expected?({:http_error, status, _body}) when status in [404, 410], do: true
  defp expected?({:http_error, status}) when status in [404, 410], do: true
  defp expected?({:unexpected_status, status}) when status in 300..499, do: true

  defp expected?(reason),
    do:
      BreakerOutcome.transient?(reason) or BreakerOutcome.permanent_credential_error?(reason) or
        BreakerOutcome.client_rejected?(reason)
end
