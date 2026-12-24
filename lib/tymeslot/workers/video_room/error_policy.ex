defmodule Tymeslot.Workers.VideoRoom.ErrorPolicy do
  @moduledoc """
  Classifying video room creation failures and deciding what Oban should do
  with them.

  Two questions, deliberately kept apart from the worker that asks them:

  `categorize/1` normalises whatever the video provider or the meetings context
  handed back into a small, closed set of reasons. Provider errors arrive in
  several shapes (bare atoms, tagged tuples, HTTP statuses), and every caller
  reading those shapes for itself is how a new provider quietly stops being
  retried.

  `to_result/2` turns a reason into an Oban verdict. The distinction that
  matters is *whose* problem it is: a rate limit or an outage will pass on its
  own and is worth snoozing, whereas bad credentials or a missing meeting will
  fail identically on every attempt and should be discarded rather than
  consuming the queue for ten tries.

  Every snoozing verdict is bounded by how many times the job has run, snoozes
  included, so callers pass `Tymeslot.Workers.SnoozePolicy.executions/1` rather
  than `job.attempt`. A rate limit or an outage that outlasts its snoozes falls
  back to the job's ordinary retries, which end it.
  """

  require Logger

  alias Tymeslot.Integrations.Video.CircuitBreaker, as: VideoCircuitBreaker
  alias Tymeslot.Integrations.Video.ProviderConfig
  alias Tymeslot.Workers.SnoozePolicy

  @typedoc "A normalised failure reason."
  @type reason :: atom() | String.t() | term()

  @typedoc "The Oban `perform/1` return value for a failed attempt."
  @type result :: {:error, term()} | {:snooze, pos_integer()} | {:discard, String.t()}

  # Rate-limit snoozes grow with each execution but never exceed five minutes;
  # beyond that the recovery policy is the better instrument.
  @max_rate_limit_snooze_seconds 300
  @rate_limit_snooze_step_seconds 60

  # A provider outage is worth waiting out at a fixed, unhurried interval.
  @service_unavailable_snooze_seconds 120

  # The execution at which a rate limit or an outage stops being snoozed: after
  # about half an hour of throttling, or twenty minutes of an outage.
  @max_wait_snoozes 10

  # A breaker stuck open forever (a decommissioned self-host, a revoked
  # tenant) must not snooze the job forever with it. Ten cycles is generous
  # relative to every caller's own `max_attempts` (5 or 10) while still
  # guaranteeing the loop ends.
  @max_circuit_open_snoozes 10

  # Extra seconds added on top of the breaker's recovery window when
  # snoozing, picked at random per job — same jitter `EmailWorker` and
  # `TransactionalEmailDelivery` add to their own `:circuit_open` snooze, so a
  # queue full of jobs snoozed during the same outage doesn't all wake in the
  # same second and stampede the breaker's half-open probe slots.
  @circuit_open_jitter_seconds 30

  # Failures that will repeat identically on every attempt, and the reason
  # recorded against the discarded job.
  @terminal %{
    unauthorized: "Authentication failed",
    insufficient_scope: "Video integration lacks a required permission",
    meeting_not_found: "Meeting not found",
    meeting_released: "Meeting cancelled or expired",
    invalid_configuration: "Invalid configuration",
    video_integration_missing: "Video integration missing",
    video_integration_inactive: "Video integration inactive",
    video_integration_needs_reauth: "Video integration needs reconnecting",
    video_meeting_not_enabled: "Account cannot host video meetings",
    # Graph refused a Teams meeting on an event in a calendar another person
    # shares with the account: an answer about that calendar, which another
    # attempt on the same event does not change.
    teams_not_available_in_shared_calendar:
      "Teams cannot be added to an event in a shared calendar"
  }

  # The terminal failures that are an expected end of the job rather than a
  # fault: the meeting is gone or off, or only the user can give it a video room. An
  # integration already flagged for reconnecting is one of these: its owner
  # was told when the provider first refused it, which is the failure
  # reported (`:unauthorized`, `:insufficient_scope`); every booking after
  # that is refused here.
  @expected_terminal [
    :meeting_not_found,
    :meeting_released,
    :video_integration_missing,
    :video_integration_inactive,
    :video_integration_needs_reauth,
    :video_meeting_not_enabled,
    :teams_not_available_in_shared_calendar
  ]
  @expected_discard_reasons @terminal |> Map.take(@expected_terminal) |> Map.values()

  @doc """
  Normalises a raw failure into `{:error, reason}` with a known reason where one
  is recognised, passing anything else through untouched for a plain retry.
  """
  @spec categorize(term()) :: {:error, reason()}
  def categorize({:unauthorized, _details}), do: {:error, :unauthorized}
  def categorize(:unauthorized), do: {:error, :unauthorized}

  def categorize({:configuration_error, _details}), do: {:error, :invalid_configuration}
  def categorize(:configuration_error), do: {:error, :invalid_configuration}

  # The providers that report statuses through `ApiResponse.handle_tagged/2`
  # (Zoom, Teams, Google Meet) report a 429 as a status like any other, so it
  # is recognised here rather than in each of them.
  def categorize({:http_error, 429}), do: {:error, :rate_limited}
  def categorize({:http_error, 429, _message}), do: {:error, :rate_limited}

  def categorize({:http_error, status}) when status in 500..599,
    do: {:error, :service_unavailable}

  def categorize({:http_error, status, _message}) when status in 500..599,
    do: {:error, :service_unavailable}

  def categorize(:rate_limited), do: {:error, :rate_limited}
  def categorize(:not_found), do: {:error, :meeting_not_found}
  def categorize(:video_integration_missing), do: {:error, :video_integration_missing}
  def categorize(:video_integration_inactive), do: {:error, :video_integration_inactive}

  def categorize(:video_integration_needs_reauth),
    do: {:error, :video_integration_needs_reauth}

  # The provider reached the account and the account cannot host a meeting:
  # a licence or tenant setting the organiser has to change, so no number of
  # attempts will produce a link.
  def categorize(:video_meeting_not_enabled), do: {:error, :video_meeting_not_enabled}

  def categorize(other), do: {:error, other}

  @doc """
  Whether this reason is one no number of retries will fix.

  Callers check this before spending the job's remaining attempts, and use
  `discard_reason/1` for the message recorded against the discarded job.
  """
  @spec terminal?(reason()) :: boolean()
  def terminal?(reason) when is_atom(reason), do: Map.has_key?(@terminal, reason)
  def terminal?(_other), do: false

  @doc """
  The reason recorded against a job discarded for a terminal failure.
  """
  @spec discard_reason(reason()) :: String.t()
  def discard_reason(reason), do: Map.fetch!(@terminal, reason)

  @doc """
  Whether a `discard_reason/1` is an expected end of the job (the meeting is
  gone or off, or only the user can fix it) rather than a fault. Workers declare
  these through `Tymeslot.Infrastructure.ExpectedJobOutcome`.
  """
  @spec expected_discard?(term()) :: boolean()
  def expected_discard?(reason), do: reason in @expected_discard_reasons

  @doc """
  Turns a categorised failure into the value Oban should receive.
  """
  @spec to_result(reason(), pos_integer()) :: result()
  def to_result(:rate_limited, executions) do
    wait_out(
      :rate_limited,
      executions,
      min(@max_rate_limit_snooze_seconds, @rate_limit_snooze_step_seconds * executions)
    )
  end

  def to_result(:service_unavailable, executions),
    do: wait_out(:service_unavailable, executions, @service_unavailable_snooze_seconds)

  # The provider's circuit breaker is open, so every attempt made before it
  # recovers fails instantly. Snoozing past the recovery window costs no
  # attempt and waits the breaker out, rather than burning the job's limited
  # retries on a call known to be refused. Bounded via `SnoozePolicy` so a
  # breaker that never closes again does not snooze the job forever.
  def to_result(:circuit_open, executions) do
    circuit_open_result(executions, VideoCircuitBreaker.max_recovery_seconds())
  end

  def to_result(reason, _executions) when is_atom(reason) do
    if terminal?(reason) do
      Logger.error("Discarding video room job", reason: reason)
      {:discard, discard_reason(reason)}
    else
      {:error, reason}
    end
  end

  # Anything unrecognised retries on the job's normal schedule.
  def to_result(reason, _executions), do: {:error, reason}

  @doc """
  Same as `to_result/2`, but for `:circuit_open` resolves the snooze against
  `provider`'s own recovery window rather than the cross-provider worst case.

  `provider` is whatever the caller has on hand for the record in play (an
  atom or the string persisted on a meeting/integration row); anything that
  does not parse to a known provider falls back to `to_result/2`'s
  cross-provider window. Every other reason behaves exactly like `to_result/2`.
  """
  @spec to_result(reason(), pos_integer(), atom() | String.t()) :: result()
  def to_result(:circuit_open, executions, provider) do
    case ProviderConfig.parse_known(provider) do
      {:ok, provider_atom} when provider_atom != :none ->
        recovery_seconds =
          div(VideoCircuitBreaker.get_config(provider_atom).recovery_timeout, 1000)

        circuit_open_result(executions, recovery_seconds)

      _unknown ->
        to_result(:circuit_open, executions)
    end
  end

  def to_result(reason, executions, _provider), do: to_result(reason, executions)

  defp wait_out(reason, executions, seconds) do
    case SnoozePolicy.snooze_or_exhaust(executions,
           max_snoozes: @max_wait_snoozes,
           base_seconds: seconds
         ) do
      {:snooze, seconds} ->
        Logger.warning("Video provider cannot serve the call yet, snoozing",
          reason: reason,
          snooze_seconds: seconds
        )

        {:snooze, seconds}

      :exhausted ->
        {:error, reason}
    end
  end

  defp circuit_open_result(executions, recovery_seconds) do
    case SnoozePolicy.snooze_or_exhaust(executions,
           max_snoozes: @max_circuit_open_snoozes,
           base_seconds: recovery_seconds,
           jitter_seconds: @circuit_open_jitter_seconds
         ) do
      {:snooze, snooze_seconds} ->
        Logger.warning("Video circuit breaker open, snoozing past the recovery window",
          snooze_seconds: snooze_seconds
        )

        {:snooze, snooze_seconds}

      :exhausted ->
        Logger.error("Video circuit breaker still open after repeated snoozes, discarding")
        {:discard, "Video provider unavailable — circuit breaker still open"}
    end
  end
end
