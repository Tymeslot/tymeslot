defmodule Tymeslot.MeetingPayments.ConnectAccounts do
  @moduledoc """
  The state of the account a host takes payments on, as its provider reports
  it: read on demand (`refresh_for_user/1`, `resync/2`) or told by a webhook
  (`apply_account_event/2`), and shown to the host as one of
  `t:display_state/0`.

  Connecting an account is each provider's own
  (`Tymeslot.MeetingPayments.Providers.Stripe.Onboarding`), and its removal
  is `Tymeslot.MeetingPayments.ConnectAccountRetirement`.
  """

  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.MeetingPayments.ConnectAccountSchema
  alias Tymeslot.MeetingPayments.Currency
  alias Tymeslot.MeetingPayments.Provider.Account
  alias Tymeslot.MeetingPayments.ProviderKey
  alias Tymeslot.MeetingPayments.Providers
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Workers.SendConnectAccountRestricted

  # How long after a report whose order is unknown the account is read again.
  # The read is stamped to the second, so it has to fall in a later one than
  # the report's to count as newer.
  @reread_delay_seconds 2

  # How long the restriction email waits when the report's order is unknown:
  # well past that second read, after which the email is not sent if the
  # restriction turned out to be the older state.
  @unordered_email_delay_seconds 60

  @typedoc "Where an account is in its connection's lifecycle (`display_state/1`)."
  @type display_state ::
          :not_connected
          | :incomplete
          | :pending_review
          | :ready
          | :unsupported_currency
          | :restricted
          | :deleted

  @doc """
  Reads the host's account from its provider now and records what it says.

  For a host who has just finished a step in the provider's own dashboard,
  where no return link brings them back, so that the payments page can show
  the result without waiting for a webhook. Rate limited per host, since each
  check is an API call. A host with no account yet has nothing to check
  (`{:error, :not_found}`).
  """
  @spec refresh_for_user(integer()) ::
          :ok
          | {:error, :not_found}
          | {:error, :rate_limited, String.t()}
          | {:error, term()}
  def refresh_for_user(user_id) do
    with :ok <- RateLimiter.check(:connect_status_check, user_id) do
      case ConnectAccountQueries.live_for_user(user_id) do
        %{provider: provider, provider_account_id: account_id} when is_binary(account_id) ->
          resync(provider, account_id)

        _none_or_placeholder ->
          {:error, :not_found}
      end
    end
  end

  @doc """
  Fetches the account `account_id` from `provider` and reconciles the local
  row against it with `apply_account_event/2`.
  """
  @spec resync(ProviderKey.t(), String.t()) :: :ok | {:error, term()}
  def resync(provider, account_id) do
    # Taken before the fetch, so an event emitted while it is in flight is not
    # passed over as older than a snapshot that may not include it.
    read_at = DateTime.utc_now(:second)

    with {:ok, account} <- Providers.module_for(provider).fetch_account(account_id),
         do: apply_account_event(account, read_at)
  end

  @doc """
  Reconciles a local `connect_accounts` row against the `account` its
  provider reports.

  `event_at` is when that report was emitted, compared with the last one
  applied (`last_account_event_at`). For a webhook it is when the provider
  sent the event, never when the account was created, which is the same in
  every event. A direct fetch (`resync/2`) stamps the time it was made, since
  it reflects the provider's current truth.

  A newer report is applied and an older one is not. One of the same second is
  applied too: providers stamp events to the second, so it may hold the newer
  state. Neither time says for certain which of the two is current, so in both
  of those cases the account is read again shortly afterwards.

  Decided and written on the row locked in one transaction, with the jobs the
  report calls for: a job that cannot be queued rolls the report back, for its
  sender to deliver again.
  """
  @spec apply_account_event(Account.t(), DateTime.t()) :: :ok | {:error, term()}
  def apply_account_event(%Account{} = account, %DateTime{} = event_at) do
    result =
      Repo.transaction(fn ->
        local = ConnectAccountQueries.lock_by_provider_account(account.provider, account.id)

        with {:error, reason} <- apply_to_locked(local, account, event_at),
             do: Repo.rollback(reason)
      end)

    with {:ok, :ok} <- result, do: :ok
  end

  defp apply_to_locked(nil, _account, _event_at), do: :ok

  defp apply_to_locked(%ConnectAccountSchema{} = local, account, event_at) do
    case compare_to_last(event_at, local.last_account_event_at) do
      :gt ->
        record(local, account, event_at)

      :eq ->
        with :ok <-
               record(local, account, event_at, schedule_in: @unordered_email_delay_seconds),
             do: read_again(local)

      :lt ->
        read_again(local)
    end
  end

  defp compare_to_last(_event_at, nil), do: :gt
  defp compare_to_last(event_at, last), do: DateTime.compare(event_at, last)

  defp record(local, account, event_at, email_opts \\ []) do
    with {:ok, updated} <-
           ConnectAccountQueries.update(local, %{
             charges_enabled: account.charges_enabled,
             payouts_enabled: account.payouts_enabled,
             details_submitted: account.details_submitted,
             disabled_reason: account.disabled_reason,
             last_synced_at: DateTime.utc_now(:second),
             last_account_event_at: event_at
           }) do
      maybe_notify_restriction(updated, local.disabled_reason, email_opts)
    end
  end

  defp read_again(%ConnectAccountSchema{provider_account_id: account_id} = local) do
    with {:ok, _job} <-
           Providers.module_for(local).schedule_resync(account_id, @reread_delay_seconds),
         do: :ok
  end

  # Fire the restriction email only when the disabled_reason transitions into
  # a different value — nil → non-nil, or between two different non-nil
  # values. Repeated events for the same restriction state stay silent.
  #
  # `details_submitted: true` gates the whole thing: an account still mid-
  # onboarding carries a `disabled_reason` as a matter of course, and
  # alarming the host that they are "restricted" before they have even finished
  # signing up is a false alarm. A genuine restriction only applies once the provider
  # has something to act on, i.e. after details were submitted.
  defp maybe_notify_restriction(
         %ConnectAccountSchema{
           user_id: user_id,
           disabled_reason: new_reason,
           details_submitted: true
         } = account,
         previous_reason,
         email_opts
       )
       when is_integer(user_id) and is_binary(new_reason) and new_reason != "" and
              new_reason != previous_reason do
    job =
      SendConnectAccountRestricted.new(
        %{
          connect_account_id: account.id,
          user_id: user_id,
          stripe_account_id: account.provider_account_id,
          disabled_reason: new_reason,
          previous_disabled_reason: previous_reason,
          dashboard_url: Providers.module_for(account).dashboard_url()
        },
        email_opts
      )

    with {:ok, _job} <- Oban.insert(job), do: :ok
  end

  defp maybe_notify_restriction(_updated, _previous, _email_opts), do: :ok

  @doc """
  Maps a host's account (or `nil`) to its onboarding display state.

  This is the single source of truth for "where is this account in its
  connection's lifecycle?" — consumed both by the payments status banner
  (`TymeslotWeb.Dashboard.PaymentsSettings.StatusCard`) and the integrations
  hub summary. `nil` (no account) reads as `:not_connected`.

  Two submitted states are distinct on purpose: `:incomplete` is onboarding
  that was never submitted (a brand-new Stripe account already carries a
  `disabled_reason`, so it must not be read until `details_submitted` is
  true), while `:pending_review` is a submitted account the provider is still
  reviewing.

  An account that is otherwise ready but carries a currency payments cannot
  charge at all (`Currency.support/1` is `:unsupported`) reads as
  `:unsupported_currency`, since it takes no payments until its host picks a
  supported one.
  """
  @spec display_state(map() | nil) :: display_state()
  def display_state(nil), do: :not_connected
  def display_state(%{deleted_at: dt}) when is_struct(dt, DateTime), do: :deleted
  def display_state(%{details_submitted: true} = account), do: submitted_state(account)
  def display_state(_account), do: :incomplete

  defp submitted_state(%{disabled_reason: reason}) when is_binary(reason), do: :restricted

  defp submitted_state(%{charges_enabled: true, payouts_enabled: true} = account) do
    if Currency.support(Map.get(account, :default_currency)) == :unsupported,
      do: :unsupported_currency,
      else: :ready
  end

  defp submitted_state(_account), do: :pending_review
end
