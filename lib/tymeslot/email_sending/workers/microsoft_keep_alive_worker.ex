defmodule Tymeslot.EmailSending.Workers.MicrosoftKeepAliveWorker do
  @moduledoc """
  Keeps connected Microsoft accounts that send little from losing their
  connection.

  Microsoft ends a refresh token 90 days after it was issued and replaces it
  on every use, and a token is otherwise refreshed only when an email is sent.
  An owner without a booking for three months would find their account
  disconnected at the next one, with that booking's emails the first to fail.

  The daily sweep enqueues one job for each account not refreshed for
  `@quiet_days`, and that job refreshes it as a send would. Accounts that are
  switched off are included, so that switching them on again keeps working, and
  so are those of an instance that has switched the method off for now; without
  the OAuth client there is nothing to refresh with, and the sweep does nothing.

  A grant found to be dead is recorded like a failed send, which tells the
  owner (`DeliveryStatus`) while there is still time before the next booking,
  and takes the account out of the sweep. Nobody hears of an outage: the job
  retries, and the next days' sweeps come back to it.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3

  alias Tymeslot.Clock
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.Microsoft.Tokens
  alias Tymeslot.EmailSending.{Sender, SendingIdentityQueries}
  alias Tymeslot.Integrations.Shared.MicrosoftConfig

  @quiet_days 30
  @refresh_token_days 90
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
    if MicrosoftConfig.configured?() do
      now = Clock.utc_now()

      now
      |> DateTime.add(-@refresh_token_days, :day)
      |> SendingIdentityQueries.list_quiet_accounts(DateTime.add(now, -@quiet_days, :day))
      |> Enum.each(&enqueue/1)
    end

    :ok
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
        identity |> Sender.from_settings() |> EmailSending.record_delivery_outcome(dead)

      # Logged by `Tokens`; only the operator can add the key back.
      {:error, :credentials_unavailable} ->
        :ok

      {:error, :settings_changed} ->
        :ok

      {:error, _outage} = error ->
        error
    end
  end
end
