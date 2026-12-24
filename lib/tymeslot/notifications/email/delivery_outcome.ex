defmodule Tymeslot.Notifications.Email.DeliveryOutcome do
  @moduledoc """
  Translates a `Tymeslot.Emails.Delivery` failure reason into the job outcome
  `Tymeslot.Workers.EmailWorker` acts on.

  Handlers replace a delivery failure with a message describing which email
  failed, which is what an operator wants to read. That flattening also erased
  reasons the worker must treat differently from an ordinary retry:

    * `:circuit_open` — the provider's breaker is open, so every attempt made
      inside the recovery window fails instantly. The worker snoozes past the
      window rather than spending attempts on a provider it knows is unavailable.
    * `:oauth_client_rejected` — the provider refuses this deployment's own
      OAuth app, for every account sending through it, until the operator fixes
      the app. The worker snoozes for a day and more.
    * `:rate_limited` — the provider refused the message for now. The worker
      snoozes with its bounded rate-limit policy.
    * `:no_free_slot` — the owner already has as many sends under way as their
      account takes at once (`Tymeslot.EmailSending.Connections`). The worker
      comes back shortly.
    * `{:recipient_rejected, _}` — the address is permanently undeliverable, so
      no number of retries can succeed. The worker discards.

  Any other reason keeps the caller's message and retries exactly as before.

  This module only preserves the reason; deciding what to do with it stays in
  `Tymeslot.Workers.EmailWorker`, so handlers that already return their raw
  delivery reason get the same treatment without passing through here.

  `from_results/3` and `combine/3` apply the same rule to a job that sends to
  several recipients, each claimed or stamped as it goes out.
  """

  require Logger

  alias Tymeslot.Infrastructure.Logging.LogFormat

  # In order of precedence when the copies of one job meet several.
  @waits [:circuit_open, :oauth_client_rejected, :rate_limited, :no_free_slot]

  @typedoc "A failure the job waits out by snoozing, spending no attempt."
  @type wait :: :circuit_open | :oauth_client_rejected | :rate_limited | :no_free_slot

  @doc "Whether `reason` is a `t:wait/0`."
  defguard is_wait(reason) when reason in @waits

  @spec from_error(term(), String.t()) :: {:error, term()}
  def from_error(reason, _message) when is_wait(reason), do: {:error, reason}

  def from_error({:recipient_rejected, _reason} = rejection, _message),
    do: {:error, rejection}

  def from_error(_reason, message), do: {:error, message}

  @doc """
  The level to log a failed delivery at: an error, except that a wait for a
  sending slot is how a large meeting's emails go out, each job meeting it
  several times.
  """
  @spec log_level(term()) :: :error | :debug
  def log_level(:no_free_slot), do: :debug
  def log_level({:error, reason}), do: log_level(reason)
  def log_level(_reason), do: :error

  @doc """
  The job outcome for a send to several recipients whose deliveries are each
  recorded as they succeed (a sent stamp or a `DeliveryClaims` claim), so a
  retry repeats only what has not gone out.

  `:ok` once every result is a success (`{:ok, _}`, or the bare `:ok` a claim
  already taken by an earlier run returns). Otherwise the job retries:
  `{:error, _}` with the actionable reason `first_actionable/1` finds (an open
  circuit snoozes; a permanent rejection with nothing else outstanding
  discards), or a message naming the email.
  """
  @spec from_results(String.t(), keyword(), [term()]) :: :ok | {:error, term()}
  def from_results(label, metadata, results) do
    case Enum.reject(results, &succeeded?/1) do
      [] ->
        :ok

      failures ->
        level = if Enum.all?(failures, &(log_level(&1) == :debug)), do: :debug, else: :warning

        Logger.log(
          level,
          "Some emails failed and will be retried",
          metadata ++ [label: label, failures: Enum.map(failures, &LogFormat.reason/1)]
        )

        {:error, first_actionable(failures) || "Failed to send #{label} emails"}
    end
  end

  @doc """
  One outcome for a job's several legs (the participants' copies, the
  guests', a request's two emails), each already a job outcome in its own
  right, so it runs every leg before deciding.

  `:ok` when every leg succeeded; a single failing leg's outcome as it is;
  several through `from_results/3`, where a failure a retry can fix
  outweighs a rejected address, so one suppressed recipient never stops
  another's retry.
  """
  @spec combine(String.t(), keyword(), [term()]) ::
          :ok | {:error, term()} | {:discard, String.t()}
  def combine(label, metadata, legs) do
    case Enum.reject(legs, &succeeded?/1) do
      [] -> :ok
      [failure] -> failure
      _failures -> from_results(label, metadata, legs)
    end
  end

  @doc "Whether one copy went out, in this run of the job or an earlier one."
  @spec succeeded?(term()) :: boolean()
  def succeeded?(:ok), do: true
  def succeeded?({:ok, _result}), do: true
  def succeeded?(_result), do: false

  @doc """
  Whether no retry can change one copy's result: it went out (or an earlier
  run of the job sent it), or the provider refuses the address outright.

  For a copy that must not decide the fate of the whole job: a dead address
  among a meeting's guests would otherwise keep a job whose every other copy
  is out retrying, or discard it.
  """
  @spec settled?(term()) :: boolean()
  def settled?({:error, {:recipient_rejected, _reason}}), do: true
  def settled?(result), do: succeeded?(result)

  @doc """
  The list form of the same contract, for a handler that sends to more than
  one recipient per job and must combine their results into one outcome.

  Returns the bare reason (not wrapped in `{:error, _}`, matching
  `from_error/2`'s per-result inputs) so callers compose it the way they
  already do for their other branches, or `nil` when nothing here overrides
  an ordinary retry.

  `:circuit_open` always wins: the provider is down for every recipient, so
  the worker snoozes past the outage regardless of what else is in the list.
  The other waits (a refused OAuth app, a rate limit, a sending slot, in that
  order) come before ordinary errors and recipient rejection, so that neither can consume every delivery attempt
  immediately.
  A permanent rejection is only returned when *every* result that isn't a
  success is a rejection — i.e. no recipient in the list still needs a
  retryable attempt. A rejection mixed with a genuinely retryable failure
  must not surface here, or the caller's retry-worthy recipient gets
  discarded along with the dead one.
  """
  @spec first_actionable([term()]) :: term() | nil
  def first_actionable(results) do
    Enum.find(@waits, &({:error, &1} in results)) || terminal_rejection(results)
  end

  defp terminal_rejection(results) do
    failures = Enum.reject(results, &match?({:ok, _result}, &1))

    if failures != [] and Enum.all?(failures, &match?({:error, {:recipient_rejected, _}}, &1)) do
      Enum.find_value(failures, fn {:error, rejection} -> rejection end)
    end
  end
end
