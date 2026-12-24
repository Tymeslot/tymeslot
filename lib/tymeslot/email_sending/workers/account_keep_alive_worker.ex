defmodule Tymeslot.EmailSending.Workers.AccountKeepAliveWorker do
  @moduledoc """
  Keeps connected accounts that send little from losing their connection.

  A provider ends a refresh token that goes unused: Microsoft 90 days after it
  was issued, Google after six months (`AccountProvider`'s
  `refresh_token_days`). A token is otherwise refreshed only when an email is
  sent. An owner without a booking for that long would find their account
  disconnected at the next one, with that booking's emails the first to fail.

  The daily sweep enqueues one job for each account not refreshed for
  `@quiet_days`, and that job refreshes it as a send would. Accounts that are
  switched off are included, so that switching them on again keeps working, and
  so are those of an instance that has switched the method off for now; without
  a provider's OAuth client there is nothing to refresh its accounts with, and
  the sweep leaves them out.

  A grant found to be dead is recorded, which takes the account out of the
  sweep. For an account in use it is recorded like a failed send, which tells
  the owner (`DeliveryStatus`) while there is still time before the next
  booking. The owner of one that is switched off is not written to: switching it
  on asks them to connect it again. Nobody hears of an outage: the job retries,
  and the next days' sweeps come back to it.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3

  alias Tymeslot.Clock
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{AccountProvider, Sender, SendingIdentityQueries, Tokens}
  alias Tymeslot.Integrations.Shared.OAuthConfig

  @quiet_days 30
  @sweep_spread_seconds 3600

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"identity_id" => id, "revision" => revision}}) do
    case SendingIdentityQueries.get_revision(id, revision) do
      # Changed since the sweep, by its owner; the next sweep looks again.
      nil -> :ok
      identity -> refresh(identity)
    end
  end

  def perform(%Oban.Job{}) do
    AccountProvider.methods()
    |> Enum.filter(&OAuthConfig.configured?/1)
    |> Enum.each(&sweep/1)
  end

  defp sweep(method) do
    now = Clock.utc_now()
    dead_before = DateTime.add(now, -AccountProvider.module(method).refresh_token_days(), :day)

    method
    |> SendingIdentityQueries.list_quiet_accounts(
      dead_before,
      DateTime.add(now, -@quiet_days, :day)
    )
    |> Enum.each(&enqueue/1)
  end

  defp enqueue({id, revision}) do
    %{"identity_id" => id, "revision" => revision}
    |> new(
      schedule_in: :rand.uniform(@sweep_spread_seconds),
      unique: [
        keys: [:identity_id],
        period: :infinity,
        states: [:available, :scheduled, :executing, :retryable]
      ]
    )
    |> Oban.insert()
  end

  defp refresh(identity) do
    case Tokens.fetch(identity) do
      {:ok, _token} ->
        :ok

      {:error, :reconnect_required} = dead ->
        record_dead_grant(identity, dead)

      # Logged by `Tokens`; only the operator can add the key back.
      {:error, :credentials_unavailable} ->
        :ok

      {:error, :settings_changed} ->
        :ok

      {:error, _outage} = error ->
        error
    end
  end

  defp record_dead_grant(%{enabled: true} = identity, dead),
    do: identity |> Sender.from_settings() |> EmailSending.record_delivery_outcome(dead)

  defp record_dead_grant(%{enabled: false} = identity, _dead),
    do: SendingIdentityQueries.record_dead_grant_while_off(identity, Clock.utc_now())
end
