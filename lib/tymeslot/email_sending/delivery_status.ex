defmodule Tymeslot.EmailSending.DeliveryStatus do
  @moduledoc """
  Fixed owner-visible failure categories, without provider replies or secrets.

  A transport acceptance clears an earlier failure. Recipient and local
  capacity refusals say nothing about the owner's account health, and an
  ambiguous timeout must remain a failure even when job policy assumes delivery.
  So must an account's own sending limit, which can outlast a job's retries,
  though the job waits for it as for any other rate limit.
  A refused access token is neither: the next attempt refreshes it, and tells
  whether the account still works. A provider refusing this deployment's OAuth
  app reads to the owner as a provider they cannot send through for now: the
  operator has to fix it, but the owner can switch to the platform sender.

  The first failure of a healthy identity is news its owner must hear: with
  no fallback to the platform sender, their guests now receive nothing. That
  transition records a notice as owed, and `record_failure/3` sends an owed
  notice once no other was sent in the last 24 hours, and only while the
  owner's email leaves through the identity (`Access.sending_as?/2`). With the
  method or the feature switched off, or not in the owner's plan, the platform
  sends it and nothing is being lost. A notice held back by either is deferred,
  not dropped: the next recorded failure once both allow it sends it, unless a
  success has settled the debt first.
  """

  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.EmailSending.Access
  alias Tymeslot.EmailSending.Sender
  alias Tymeslot.EmailSending.SendingIdentityQueries
  alias Tymeslot.Repo

  @notice_window_hours 24
  @codes ~w(authentication_failed tls_required dns_failed invalid_destination
            credentials_unavailable invalid_settings not_tested session_timeout
            ambiguous_timeout delivery_failed reconnect_required provider_unavailable
            sending_limit_reached)
  @ignored [
    :recipient_rejected,
    :recipient_refused,
    :rate_limited,
    :no_free_slot,
    :circuit_open,
    :connection_unavailable,
    :breaker_unavailable,
    :settings_changed,
    :invalid_sender,
    :feature_disabled,
    :method_unavailable,
    :owner_not_found
  ]

  @type outcome :: :healthy | {:failure, String.t()} | :token_rejected | :ignore

  @doc "The bounded database budget for recording one outcome, in milliseconds."
  @spec write_deadline_ms() :: pos_integer()
  defdelegate write_deadline_ms(), to: SendingIdentityQueries

  @doc "Every fixed status code a failure can be recorded under."
  @spec codes() :: [String.t()]
  def codes, do: @codes

  @doc """
  Records `code` against the sender's exact revision and, when a notice is
  owed, none went out in the last 24 hours and the owner's email leaves through
  this identity, schedules it.

  The debt is written with the status itself, so a crash before the notice
  is scheduled leaves it owed for the next failure. The claim and the job
  insert share one transaction: a job that cannot be inserted leaves the debt
  unclaimed. An identity already failing, with nothing owed, costs one
  statement and no transaction. Raises when the pool is saturated or the
  bound is spent; the caller treats status as best-effort.
  """
  @spec record_failure(Sender.t(), String.t(), DateTime.t()) :: :ok
  def record_failure(%Sender{} = sender, code, now) do
    code = sanitize(code)

    case SendingIdentityQueries.record_failure(sender, code, now) do
      {:recorded, true, notified_at} ->
        if window_passed?(notified_at, now) and
             Access.sending_as?(sender.owner_id, sender.method),
           do: send_owed_notice(sender, code, now)

      _nothing_owed ->
        :ok
    end

    :ok
  end

  defp window_passed?(nil, _now), do: true

  defp window_passed?(notified_at, now),
    do: DateTime.compare(notified_at, notice_cutoff(now)) != :gt

  defp notice_cutoff(now), do: DateTime.add(now, -@notice_window_hours, :hour)

  defp send_owed_notice(sender, code, now) do
    SendingIdentityQueries.with_status_write(fn ->
      if SendingIdentityQueries.claim_failing_notice(sender, notice_cutoff(now), now),
        do: notify_owner(sender, code)
    end)
  end

  defp notify_owner(sender, code) do
    case EmailScheduler.schedule_custom_sender_failing(sender.owner_id, code) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @doc "Returns only a fixed public status code; unknown stored data becomes generic."
  @spec sanitize(term()) :: String.t() | nil
  def sanitize(nil), do: nil
  def sanitize(code) when code in @codes, do: code
  def sanitize(_code), do: "delivery_failed"

  @doc "Classifies a sanitized transport outcome before the job applies timeout policy."
  @spec outcome(term()) :: outcome()
  def outcome({:ok, :accepted}), do: :healthy
  def outcome({:error, :access_token_rejected}), do: :token_rejected
  def outcome({:error, :oauth_client_rejected}), do: {:failure, "provider_unavailable"}
  def outcome({:error, reason}) when reason in @ignored, do: :ignore
  def outcome({:error, {:recipient_rejected, _details}}), do: :ignore

  def outcome({:error, reason}) when is_atom(reason),
    do: {:failure, sanitize(Atom.to_string(reason))}

  def outcome({:error, _unknown}), do: {:failure, "delivery_failed"}
  def outcome(_result), do: :ignore
end
