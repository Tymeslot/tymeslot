defmodule Tymeslot.EmailSending.DeliveryStatus do
  @moduledoc """
  Fixed owner-visible SMTP failure categories, without relay replies or secrets.

  A transport acceptance clears an earlier failure. Recipient and local
  capacity refusals say nothing about the owner's account health, and an
  ambiguous timeout must remain a failure even when job policy assumes delivery.

  The first failure of a healthy identity is news its owner must hear: with
  no fallback to the platform sender, their guests now receive nothing.
  `record_failure/3` schedules the owner's notice in the transaction that
  records that transition, at most once per 24 hours per owner.
  """

  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.EmailSending.Sender
  alias Tymeslot.EmailSending.SendingIdentityQueries
  alias Tymeslot.Repo

  @write_deadline_ms 250
  @notice_window_hours 24
  @codes ~w(authentication_failed tls_required dns_failed invalid_destination
            credentials_unavailable invalid_settings not_tested session_timeout
            ambiguous_timeout delivery_failed)
  @ignored [
    :recipient_rejected,
    :rate_limited,
    :circuit_open,
    :connection_unavailable,
    :breaker_unavailable,
    :settings_changed,
    :invalid_sender,
    :feature_disabled,
    :owner_not_found
  ]

  @type outcome :: :healthy | {:failure, String.t()} | :ignore

  @doc "The bounded database budget for recording one SMTP outcome, in milliseconds."
  @spec write_deadline_ms() :: pos_integer()
  def write_deadline_ms, do: @write_deadline_ms

  @doc """
  The repo options for one bounded status write, transaction or statement.

  Status follows SMTP acceptance but precedes the recipient's durable claim.
  Never queue for a pool connection or consume its normal 15-second timeout:
  EmailWorker budgets this extra bound for every recipient, including calendar
  updates whose recipient count can exceed the booking and poll limits. A
  saturated pool raises instead, and the write (with any notice) is skipped.
  """
  @spec repo_options() :: keyword()
  def repo_options do
    [
      queue: false,
      timeout: @write_deadline_ms,
      deadline: System.monotonic_time(:millisecond) + @write_deadline_ms
    ]
  end

  @doc """
  Records `code` against the sender's exact revision. When the identity was
  healthy until now, and the owner has not been told within the last
  24 hours, the failing notice is scheduled in the same transaction: a
  status write that commits without its notice would leave the owner never
  told, since every later failure finds the identity already failing.

  A notice that cannot be inserted rolls the status write back too, so the
  next failure tries again. Raises when the pool is saturated or the bound
  is spent; the caller treats status as best-effort.
  """
  @spec record_failure(Sender.t(), String.t(), DateTime.t()) :: :ok
  def record_failure(%Sender{} = sender, code, now) do
    opts = repo_options()

    Repo.transaction(
      fn ->
        if SendingIdentityQueries.record_failure(sender, code, now, opts) == :failing and
             SendingIdentityQueries.claim_failing_notice(sender, now, @notice_window_hours, opts),
           do: notify_owner(sender, code)
      end,
      opts
    )

    :ok
  end

  defp notify_owner(sender, code) do
    case EmailScheduler.schedule_custom_sender_failing(sender.owner_id, sanitize(code)) do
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
  def outcome({:error, reason}) when reason in @ignored, do: :ignore
  def outcome({:error, {:recipient_rejected, _details}}), do: :ignore

  def outcome({:error, reason}) when is_atom(reason),
    do: {:failure, sanitize(Atom.to_string(reason))}

  def outcome({:error, _unknown}), do: {:failure, "delivery_failed"}
  def outcome(_result), do: :ignore
end
