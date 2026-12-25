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
    * `{:guest_emails_failed, count}` — only guests are still to be reached
      (`from_guest_results/3`), or a guest's address may be dead
      (`slow_retries_in_doubt/2`). The worker comes back a few times, minutes
      apart, rather than spending its quick retries on them.

  Any other reason keeps the caller's message and retries exactly as before.

  This module only preserves the reason; deciding what to do with it stays in
  `Tymeslot.Workers.EmailWorker`, so handlers that already return their raw
  delivery reason get the same treatment without passing through here.

  `from_results/3` and `combine/3` apply the same rule to a job that sends to
  several recipients, each claimed or stamped as it goes out.
  """

  require Logger

  alias Tymeslot.Emails.DeliveryFailure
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
  `from_results/3` for the copies of a meeting's guests, or of a poll's
  participants: people somebody else gave the address of.

  A copy `guest_settled?/1` accepts is done with. Whatever else failed is a
  wait, kept as it is, or `{:guest_emails_failed, count}`, which the worker
  retries slowly and few times. Some providers refuse a dead address with the
  answer an outage gets (`Tymeslot.Emails.DeliveryFailure.recipient_in_doubt?/1`),
  and the first such answer of every run counts towards the circuit breaker
  every other email shares: tried again within its window, one dead guest would
  open it.
  """
  @spec from_guest_results(String.t(), keyword(), [term()]) ::
          :ok | {:error, wait() | {:guest_emails_failed, pos_integer()}}
  def from_guest_results(label, metadata, results) do
    failures = Enum.reject(results, &guest_settled?/1)

    case from_results(label, metadata, failures) do
      :ok -> :ok
      {:error, reason} when is_wait(reason) -> {:error, reason}
      {:error, _reason} -> {:error, {:guest_emails_failed, length(failures)}}
    end
  end

  @doc """
  `outcome`, a job's to people somebody else gave the address of, with its
  retries slowed as those of `{:guest_emails_failed, count}` when any of the
  copies' `results` may mean a dead address
  (`Tymeslot.Emails.DeliveryFailure.recipient_in_doubt?/1`): tried again
  within seconds, such an address would open the circuit breaker by itself.
  Any other failure, and a wait, retries as `outcome` says.
  """
  @spec slow_retries_in_doubt(outcome, [term()]) :: outcome | {:error, term()}
        when outcome: term()
  def slow_retries_in_doubt({:error, reason}, results) when not is_wait(reason) do
    if Enum.any?(results, &recipient_in_doubt?/1),
      do: {:error, {:guest_emails_failed, Enum.count(results, &(not settled?(&1)))}},
      else: {:error, reason}
  end

  def slow_retries_in_doubt(outcome, _results), do: outcome

  defp recipient_in_doubt?({:error, reason}), do: DeliveryFailure.recipient_in_doubt?(reason)
  defp recipient_in_doubt?(_result), do: false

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
  """
  @spec settled?(term()) :: boolean()
  def settled?({:error, {:recipient_rejected, _reason}}), do: true
  def settled?(result), do: succeeded?(result)

  @doc """
  Whether a guest's copy is done with: `settled?/1`, or refused over the
  recipient in any way the provider tells apart from trouble of its own
  (`Tymeslot.Emails.DeliveryFailure.recipient_refusal?/1`, or the
  `:recipient_refused` it is reduced to for an owner's own sender).

  Such an address is seldom any better later. The booker's and the host's
  copies are tried again all the same; a guest's must not keep a job going
  whose every other copy is out. A mailbox the provider only puts off for now
  is a wait, not a refusal.
  """
  @spec guest_settled?(term()) :: boolean()
  def guest_settled?({:error, :recipient_refused}), do: true

  def guest_settled?({:error, reason} = result),
    do: settled?(result) or DeliveryFailure.recipient_refusal?(reason)

  def guest_settled?(result), do: succeeded?(result)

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

  `{:guest_emails_failed, count}` is returned when guests are all that is
  left to reach, rejected addresses aside.
  """
  @spec first_actionable([term()]) :: term() | nil
  def first_actionable(results) do
    Enum.find(@waits, &({:error, &1} in results)) || terminal_rejection(results) ||
      guests_outstanding(results)
  end

  defp guests_outstanding(results) do
    {guests, others} =
      results
      |> Enum.reject(&settled?/1)
      |> Enum.split_with(&match?({:error, {:guest_emails_failed, _count}}, &1))

    if guests != [] and others == [],
      do: {:guest_emails_failed, Enum.sum_by(guests, fn {:error, {_kind, count}} -> count end)}
  end

  defp terminal_rejection(results) do
    failures = Enum.reject(results, &match?({:ok, _result}, &1))

    if failures != [] and Enum.all?(failures, &match?({:error, {:recipient_rejected, _}}, &1)) do
      Enum.find_value(failures, fn {:error, rejection} -> rejection end)
    end
  end
end
