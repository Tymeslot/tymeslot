defmodule Tymeslot.EmailSending.Breakers do
  @moduledoc """
  Independently guards each revision of an owner's SMTP account.

  Accounts on the same relay must not share authentication failures. Registry
  tuples avoid user-derived atoms, and the existing dynamic breaker lifecycle
  expires idle revisions while preserving crash recovery on the running node.
  Recovery timing matches the platform email breaker and existing Oban snoozes.

  None of them alerts the operator: the account is its owner's, and so is
  putting it right.
  """

  alias Tymeslot.EmailSending.Sender
  alias Tymeslot.Infrastructure.{CircuitBreaker, CircuitBreakerSupervisor}

  require Logger

  @registry Tymeslot.Infrastructure.CircuitBreakerRegistry
  @supervisor Tymeslot.Infrastructure.DynamicCircuitBreakerSupervisor

  @doc "The Registry name for a specific owner, settings record, and revision."
  @spec name(Sender.t()) :: GenServer.name()
  def name(%Sender{owner_id: owner_id, settings_id: settings_id, revision: revision}) do
    {:via, Registry, {@registry, {:custom_sender, owner_id, settings_id, revision}}}
  end

  @doc """
  Runs a send through the account's own lazily started circuit breaker.

  Refuses with `{:error, :breaker_unavailable}` only when the breaker itself
  cannot be reached. What `fun` raises comes back as `{:error, exception}`,
  and what it throws or exits with propagates, as for every other breaker.
  """
  @spec call(Sender.t(), (-> CircuitBreaker.result()), keyword()) :: CircuitBreaker.result()
  def call(%Sender{kind: :custom_sender} = sender, fun, opts) when is_function(fun, 0) do
    breaker = name(sender)

    with :ok <- ensure_started(breaker) do
      request(breaker, fun, opts)
    end
  end

  defp request(breaker, fun, opts) do
    CircuitBreaker.call(breaker, fun, opts)
  rescue
    # The registry lookup behind the permission request raises while the
    # registry restarts. `CircuitBreaker.call/3` returns `fun`'s own
    # exceptions, so none of them reaches this clause.
    ArgumentError ->
      Logger.warning("Custom sender circuit breaker unavailable")
      {:error, :breaker_unavailable}
  catch
    # The breaker can expire between lazy startup and the permission request.
    # A retry recreates it; falling back to the platform breaker is unsafe.
    :exit, {_reason, {GenServer, :call, [^breaker, :request_permission, _timeout]}} ->
      Logger.warning("Custom sender circuit breaker terminated")
      {:error, :breaker_unavailable}
  end

  defp ensure_started(breaker) do
    if registered?(breaker) do
      :ok
    else
      case DynamicSupervisor.start_child(
             @supervisor,
             {CircuitBreaker,
              name: breaker,
              config: CircuitBreakerSupervisor.email_breaker_config(),
              labels: [kind: :email, provider: :custom_sender],
              alert_after: :never,
              idle_timeout: CircuitBreaker.default_idle_timeout()}
           ) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
        _unavailable -> {:error, :breaker_unavailable}
      end
    end
  rescue
    # As in `request/3`: the registry lookup raises while it restarts.
    ArgumentError ->
      Logger.warning("Custom sender circuit breaker unavailable")
      {:error, :breaker_unavailable}
  catch
    # The breaker supervisor is restarting or did not answer.
    :exit, _reason ->
      Logger.warning("Custom sender circuit breaker unavailable")
      {:error, :breaker_unavailable}
  end

  defp registered?({:via, Registry, {registry, key}}), do: Registry.lookup(registry, key) != []
end
