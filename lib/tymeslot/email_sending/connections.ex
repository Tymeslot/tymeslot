defmodule Tymeslot.EmailSending.Connections do
  @moduledoc """
  Caps each owner's simultaneous sends on the running node: ten over SMTP,
  four through Microsoft and two through Google.

  Booking deliveries and configuration tests share monitored connection slots,
  regardless of configuration revision. Ten slots match the email queue's
  concurrency, so jobs sending over SMTP seldom find none free. Microsoft Graph
  serves at most four requests at a time for one mailbox and refuses the rest.
  Gmail allows an account sixty sends a minute and refuses parallel ones beyond
  a number it does not publish. A group meeting's emails, one job per seat, are
  therefore more than an account's slots can take at once.

  When every slot is full the answer is `{:error, :no_free_slot}`, at once: a
  job that waited here would keep a queue worker from other owners' email.
  It says nothing about the account or its provider, so it is not
  `:rate_limited`, a provider's own refusal, and it touches neither breaker nor
  delivery status. Email jobs come back for a slot shortly
  (`Tymeslot.Workers.TransactionalEmailDelivery`). Holders release slots on
  return or death.

  This is a node-local cap. Restarting the shared lock manager forgets active
  reservations, and multiple nodes have independent caps. It does not claim a
  strict cluster-wide or restart-persistent concurrency guarantee.
  """

  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.Integrations.Shared.Lock

  require Logger

  @limits %{smtp: 10, microsoft: 4, google: 2}

  @type refusal :: :no_free_slot | :connection_unavailable | :invalid_owner

  @doc "The maximum simultaneous sends by `method` for one owner on this node."
  @spec limit(SendingIdentitySchema.method()) :: pos_integer()
  def limit(method \\ :smtp), do: Map.fetch!(@limits, method)

  @doc """
  Runs one bounded send by `method` under the owner's nonblocking connection reservation.

  The caller remains the lock holder and runs `fun` in its own process, keeping
  the delivery pipeline's ambiguity callbacks and claims in their original scope.
  An unavailable lock manager fails closed; no send runs without a reservation.
  Whatever `fun` raises, throws or exits with propagates unchanged, after the
  reservation is released.
  """
  @spec with_owner(pos_integer(), (-> result), SendingIdentitySchema.method()) ::
          result | {:error, refusal()}
        when result: term()
  def with_owner(owner_id, fun, method \\ :smtp)

  def with_owner(owner_id, fun, method)
      when is_integer(owner_id) and owner_id > 0 and is_function(fun, 0) do
    with_slot(owner_id, limit(method), fun)
  catch
    # Only the acquisition request: the lock manager can stop, or fail to
    # answer, between its lookup and the call.
    :exit, {_reason, {GenServer, :call, [Lock, {:acquire, _key}, _timeout]}} ->
      Logger.warning("Custom sender connection reservation unavailable")
      {:error, :connection_unavailable}
  end

  def with_owner(_owner_id, _fun, _method), do: {:error, :invalid_owner}

  defp with_slot(owner_id, slot, fun) when slot > 0 do
    # Tag callback outcomes so a returned error cannot look like a refused
    # acquisition and accidentally run the same SMTP work in another slot.
    case Lock.with_lock(
           {:custom_sender_connection, owner_id, slot},
           fn -> {:smtp_connection_result, fun.()} end,
           mode: :non_blocking
         ) do
      {:smtp_connection_result, result} -> result
      {:error, :refresh_in_progress} -> with_slot(owner_id, slot - 1, fun)
      {:error, :lock_manager_not_started} -> {:error, :connection_unavailable}
    end
  end

  defp with_slot(_owner_id, _slot, _fun), do: {:error, :no_free_slot}
end
