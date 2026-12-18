defmodule Tymeslot.MeetingPayments.Providers.Stripe.Onboarding do
  @moduledoc """
  Connects a host's Stripe account, through Stripe Connect OAuth.

  A host connects an account they already have. A `connect_accounts` row
  carries a single-use nonce for the attempt, which is claimed before the
  authorisation code is exchanged: Stripe revokes a connection whose code is
  consumed twice, so nothing may exchange a code without winning that claim
  first.

  Connecting decides where every paid booking's money goes, so starting it
  needs a recent sign-in (`Tymeslot.Auth.RecentAuth`). The callback has no
  check of its own: it only completes an attempt that passed this one.
  """

  require Logger

  alias Tymeslot.Auth
  alias Tymeslot.Features
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Stripe.ConnectOAuth, as: StripeOAuthClient
  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.MeetingPayments.ConnectAccounts
  alias Tymeslot.MeetingPayments.ConnectAccountSchema
  alias Tymeslot.MeetingPayments.Currency
  alias Tymeslot.MeetingPayments.Provider.Account
  alias Tymeslot.MeetingPayments.Providers.Stripe
  alias Tymeslot.MeetingPayments.Providers.Stripe.OAuth
  alias Tymeslot.MeetingPayments.Telemetry
  alias Tymeslot.MeetingPayments.Workers.DeauthorizeConnectAccount
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles

  @type account :: ConnectAccountSchema.t()

  # Seconds: long enough for a host whose connection could not be saved to
  # retry. A later disconnect or a refusal moves the job (see
  # `DeauthorizeConnectAccount.schedule/2`); a connection that is kept leaves
  # it to find a live row and do nothing.
  @revocation_delay 3600

  @doc """
  Starts connecting a Stripe account for `user`, returning the Stripe URL to
  send them to.

  Enforces the feature gate itself, so a forged request cannot start a
  connection whatever the caller checked: the error is the
  `Tymeslot.Features.check_access/2` reason (`:feature_disabled`,
  `:insufficient_plan`, …). `{:error, :stripe_required}` from that check
  counts as allowed, since establishing the account is what this flow is for.

  A row with no account yet, or a legacy account the host never finished, can
  start. Any other live row is `{:error, :already_connected}`. Without a
  Connect client ID the result is `{:error, :oauth_not_configured}`.

  `opts[:session_token]` is the acting browser's session token; without a
  recent sign-in the result is `{:error, :reauthentication_required}` and
  nothing is written.
  """
  @spec start_onboarding(user :: %{id: integer()}, opts :: keyword()) ::
          {:ok, %{url: String.t(), account: account()}}
          | {:error,
             :oauth_not_configured
             | :reauthentication_required
             | :already_connected
             | term()}
  def start_onboarding(user, opts) do
    user |> begin_onboarding(opts) |> Telemetry.connect_result(:started)
  end

  defp begin_onboarding(user, opts) do
    with :ok <- Features.meeting_payments_access(user.id),
         :ok <- check_oauth_configured(),
         :ok <- Auth.require_recent_authentication(user.id, opts[:session_token]),
         {:ok, placeholder} <- ensure_placeholder(user.id),
         :ok <- check_startable(placeholder),
         nonce = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false),
         {:ok, account} <- ConnectAccountQueries.set_oauth_nonce(placeholder, nonce) do
      {:ok, %{url: OAuth.authorize_url(user.id, nonce), account: account}}
    end
  end

  @doc """
  Completes a connection when Stripe sends the host back with a `code`.

  The nonce in `state` is claimed before the code is exchanged, so a replayed
  or concurrent callback never reaches Stripe. When the account cannot be read
  afterwards, or names no currency, nothing is saved and the result is
  `{:error, :oauth_failed}`: the host retries with a fresh code.

  Once the exchange has named an account no other host holds, its revocation
  is scheduled an hour ahead, before anything else can fail: whatever stops
  the connection from being saved, Tymeslot does not keep access to an
  account it has no row for. A connection that is saved leaves that job to
  find a live row and do nothing.

  An account in a currency meeting payments do not support is refused and
  queued for revocation, which leaves alone any account with a live row. An
  account another host holds is refused and left connected, as it is theirs.
  """
  @spec complete_oauth_callback(user :: %{id: integer()}, code :: String.t(), state :: String.t()) ::
          {:ok, account()}
          | {:error,
             :invalid_state
             | :expired_state
             | :user_mismatch
             | :state_already_used
             | :invalid_grant
             | :oauth_failed
             | :account_already_linked
             | :unsupported_currency
             | term()}
  def complete_oauth_callback(user, code, state) do
    user |> connect_from_callback(code, state) |> Telemetry.connect_result(:connected)
  end

  defp connect_from_callback(user, code, state) do
    # Stamped before the exchange: a revocation landing between the exchange
    # and the save is then dated after the stamp, and not ignored as older.
    connected_at = DateTime.utc_now(:second)

    with :ok <- Features.meeting_payments_access(user.id),
         {:ok, nonce} <- verify_state_for(user.id, state),
         :ok <- claim_nonce(user.id, nonce),
         {:ok, %{stripe_user_id: stripe_account_id}} <- StripeOAuthClient.exchange_code(code),
         :ok <- check_not_linked_elsewhere(stripe_account_id, user.id),
         :ok <- enqueue_revocation(stripe_account_id, @revocation_delay) do
      record_connection(user.id, stripe_account_id, connected_at)
    end
  end

  @doc """
  Ends the attempt `state` belongs to, when Stripe sends the host back with
  an error instead of a `code`. Its nonce is spent, so the authorisation page
  left open in another tab can no longer complete a connection the host was
  told is cancelled. A state that is not the user's, or no longer good, ends
  nothing.
  """
  @spec cancel_oauth(user :: %{id: integer()}, state :: String.t()) :: :ok
  def cancel_oauth(user, state) do
    with {:ok, nonce} <- verify_state_for(user.id, state),
         :ok <- claim_nonce(user.id, nonce) do
      Telemetry.connect(:refused, :cancelled)
    end

    :ok
  end

  defp check_oauth_configured do
    if OAuth.configured?(), do: :ok, else: {:error, :oauth_not_configured}
  end

  defp check_startable(%ConnectAccountSchema{provider_account_id: nil}), do: :ok

  defp check_startable(%ConnectAccountSchema{oauth_connected_at: nil, details_submitted: false}),
    do: :ok

  defp check_startable(%ConnectAccountSchema{}), do: {:error, :already_connected}

  defp verify_state_for(user_id, state) do
    case OAuth.verify_state(state) do
      {:ok, %{user_id: ^user_id, nonce: nonce}} -> {:ok, nonce}
      {:ok, _other_user} -> {:error, :user_mismatch}
      {:error, _reason} = error -> error
    end
  end

  defp claim_nonce(user_id, nonce) do
    case ConnectAccountQueries.claim_oauth_nonce(user_id, nonce) do
      :ok -> :ok
      :error -> {:error, :state_already_used}
    end
  end

  # Runs after the exchange on purpose: Stripe names the account only there.
  defp check_not_linked_elsewhere(stripe_account_id, user_id) do
    case ConnectAccountQueries.by_provider_account(:stripe, stripe_account_id) do
      nil -> :ok
      %ConnectAccountSchema{user_id: ^user_id} -> :ok
      %ConnectAccountSchema{} -> {:error, :account_already_linked}
    end
  end

  # A read that fails, or names no currency, cannot produce a row that is safe
  # to take payments on, so nothing is saved. The code is spent, and the
  # revocation scheduled after the exchange stands.
  defp record_connection(user_id, stripe_account_id, connected_at) do
    read_at = DateTime.utc_now(:second)

    case Stripe.fetch_account(stripe_account_id) do
      {:ok, %Account{default_currency: currency} = snapshot} when is_binary(currency) ->
        if Currency.allowed?(currency) do
          connect_with_snapshot(user_id, stripe_account_id, snapshot, read_at, connected_at)
        else
          enqueue_revocation(stripe_account_id, 0)
          {:error, :unsupported_currency}
        end

      _unusable ->
        {:error, :oauth_failed}
    end
  end

  # A failed insert is logged and not fatal: the callback carries on, as a
  # connection it saves needs no revocation.
  defp enqueue_revocation(stripe_account_id, delay_seconds) do
    case DeauthorizeConnectAccount.schedule(stripe_account_id, delay_seconds) do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning("Failed to enqueue the revocation of a Stripe connection",
          stripe_account_id: stripe_account_id,
          reason: LogFormat.reason(reason)
        )
    end
  end

  defp connect_with_snapshot(user_id, stripe_account_id, snapshot, read_at, connected_at) do
    with {:ok, account} <- save_connection(user_id, stripe_account_id, snapshot, connected_at),
         :ok <- ConnectAccounts.apply_account_event(snapshot, read_at) do
      {:ok, ConnectAccountQueries.get(account.id) || account}
    end
  end

  # Reuses the host's live row, which is how a stuck legacy account gets
  # replaced. The row is fetched afresh because a disconnect may have removed
  # it during the exchange, and the code is spent either way.
  defp save_connection(user_id, stripe_account_id, snapshot, connected_at) do
    with {:ok, row} <- ensure_placeholder(user_id) do
      row
      |> ConnectAccountQueries.update(%{
        provider: :stripe,
        provider_account_id: stripe_account_id,
        status: :active,
        oauth_connected_at: connected_at,
        oauth_nonce: nil,
        country: snapshot.country,
        default_currency: connection_currency(user_id, snapshot.default_currency),
        charges_enabled: false,
        payouts_enabled: false,
        details_submitted: false,
        disabled_reason: nil,
        last_account_event_at: nil
      })
      |> classify_link_conflict()
    end
  end

  # Stored prices carry no currency, and a disconnect keeps them, so a host
  # with prices stays in the currency they were set in whatever the new
  # account's default is: 50.00 must not silently turn from euros into pounds.
  defp connection_currency(user_id, stripe_default) do
    last_currency = Profiles.last_charge_currency(user_id)

    if Currency.allowed?(last_currency) and MeetingTypes.has_priced_meeting_types?(user_id),
      do: last_currency,
      else: stripe_default
  end

  defp classify_link_conflict({:error, %Ecto.Changeset{} = changeset} = error) do
    if unique_violation?(changeset, :provider_account_id),
      do: {:error, :account_already_linked},
      else: error
  end

  defp classify_link_conflict(result), do: result

  @spec ensure_placeholder(integer()) :: {:ok, account()} | {:error, Ecto.Changeset.t()}
  defp ensure_placeholder(user_id) do
    case ConnectAccountQueries.live_for_user(user_id) do
      nil -> insert_or_fetch_placeholder(user_id)
      %ConnectAccountSchema{} = account -> {:ok, account}
    end
  end

  # On concurrent requests the unique index on (user_id) WHERE deleted_at IS
  # NULL means only one insert wins. The loser gets a unique-constraint error;
  # we re-fetch to return the winner's row instead of propagating the error.
  defp insert_or_fetch_placeholder(user_id) do
    case ConnectAccountQueries.insert_placeholder(user_id) do
      {:ok, _account} = ok ->
        ok

      {:error, changeset} = error ->
        if unique_violation?(changeset, :user_id),
          do: {:ok, ConnectAccountQueries.live_for_user(user_id)},
          else: error
    end
  end

  defp unique_violation?(%Ecto.Changeset{errors: errors}, field) do
    case errors[field] do
      {_message, opts} -> opts[:constraint] == :unique
      nil -> false
    end
  end
end
