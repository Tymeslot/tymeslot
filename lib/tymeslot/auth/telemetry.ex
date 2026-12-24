defmodule Tymeslot.Auth.Telemetry do
  @moduledoc """
  Telemetry events emitted by the accounts domain: sign-ups, sign-ins and
  their failures, password and email changes, account deletion and the
  admin's user management.

  Every event is emitted once per user or system action, after its outcome is
  known, with `%{count: 1}` and only bounded tags. A tag whose value comes
  from a caller passes an allowlist first, so a value nobody planned for
  becomes `:other` rather than a series of its own. No event carries an id,
  an address or an error message.
  """

  alias Tymeslot.Auth.AccountDeletion.Policy

  @type signup_method :: :password | :oauth | :invitation
  @type login_method :: :password | :oauth
  @type provider :: :github | :google | :oauth | :none
  @type login_failure :: :user_not_found | :invalid_password | :oauth_user | :email_not_verified
  @type oauth_result :: :success | :failure
  @type password_reset_stage :: :requested | :token_invalid | :completed
  @type email_change_stage :: :requested | :verified | :cancelled
  @type deletion_stage :: :requested | :restored | :completed
  @type deletion_trigger ::
          :user | :grace_elapsed | :abandoned_signup | :operator | :invitation_revoked
  @type admin_action ::
          :invite | :resend_invitation | :revoke_invitation | :promote | :demote | :delete_user

  @oauth_reasons ~w(none invalid_state oauth_error general_error session_failed registration_disabled
                    email_already_taken invitation_pending email_not_verified invalid_token
                    token_expired provider_disabled rate_limited identity_in_use
                    invalid_link not_holder access_denied incomplete_callback)a

  @doc """
  Emits `[:tymeslot, :auth, :signed_up]` for an account that has just been
  created, by `method`. `provider` is the account's sign-in provider as the
  user row stores it (`"github"`, `"google"`, `"oauth"`, or `"email"` and
  `nil` for a password), reported as `:none` when it is not a social one.
  """
  @spec signed_up(signup_method(), String.t() | nil) :: :ok
  def signed_up(method, provider) when method in [:password, :oauth, :invitation] do
    execute([:signed_up], %{method: method, provider: provider_tag(provider)})
  end

  @doc """
  Emits `[:tymeslot, :auth, :invitation_accepted]` for an invitee who has
  chosen how they sign in, by `method`.
  """
  @spec invitation_accepted(login_method()) :: :ok
  def invitation_accepted(method) when method in [:password, :oauth] do
    execute([:invitation_accepted], %{method: method})
  end

  @doc """
  Emits `[:tymeslot, :auth, :login_completed]` for a session that has just
  been started. A password login has no provider (`:none`).
  """
  @spec login_completed(login_method(), atom() | String.t() | nil) :: :ok
  def login_completed(method, provider \\ nil) when method in [:password, :oauth] do
    execute([:login_completed], %{method: method, provider: provider_tag(provider)})
  end

  @doc "Emits `[:tymeslot, :auth, :login_failed]` for a refused password sign-in."
  @spec login_failed(login_failure()) :: :ok
  def login_failed(reason)
      when reason in [:user_not_found, :invalid_password, :oauth_user, :email_not_verified] do
    execute([:login_failed], %{reason: reason})
  end

  @doc """
  Emits `[:tymeslot, :auth, :lockout]` for a failed sign-in that crosses, or
  follows, the failed-login throttle of one account and address.
  """
  @spec lockout() :: :ok
  def lockout, do: execute([:lockout], %{})

  @doc """
  Emits `[:tymeslot, :auth, :oauth_completed]` for a social sign-in callback,
  `:success` when the provider's answer was accepted and `:failure` when it
  was refused. `reason` is `:none` or the refusal's class, `:access_denied`
  for a sign-in declined at the provider; anything outside the known classes
  is `:other`.
  """
  @spec oauth_completed(atom() | String.t() | nil, oauth_result(), atom()) :: :ok
  def oauth_completed(provider, result, reason) when result in [:success, :failure] do
    execute([:oauth_completed], %{
      provider: provider_tag(provider),
      result: result,
      reason: if(reason in @oauth_reasons, do: reason, else: :other)
    })
  end

  @doc "Emits `[:tymeslot, :auth, :password_reset]` for one stage of a password reset."
  @spec password_reset(password_reset_stage()) :: :ok
  def password_reset(stage) when stage in [:requested, :token_invalid, :completed] do
    execute([:password_reset], %{stage: stage})
  end

  @doc "Emits `[:tymeslot, :auth, :password_changed]` for a password changed from the account settings."
  @spec password_changed() :: :ok
  def password_changed, do: execute([:password_changed], %{})

  @doc "Emits `[:tymeslot, :auth, :email_change]` for one stage of an email change."
  @spec email_change(email_change_stage()) :: :ok
  def email_change(stage) when stage in [:requested, :verified, :cancelled] do
    execute([:email_change], %{stage: stage})
  end

  @doc """
  Emits `[:tymeslot, :auth, :account_deletion]` for one stage of an account
  deletion, started by `trigger`. `reason` is the exit feedback's reason
  (one of `Policy.feedback_reasons/0`), or `nil` for none.
  """
  @spec account_deletion(deletion_stage(), deletion_trigger(), String.t() | nil) :: :ok
  def account_deletion(stage, trigger, reason \\ nil)
      when stage in [:requested, :restored, :completed] and
             trigger in [:user, :grace_elapsed, :abandoned_signup, :operator, :invitation_revoked] do
    execute([:account_deletion], %{
      stage: stage,
      trigger: trigger,
      reason: deletion_reason(reason)
    })
  end

  @doc "Emits `[:tymeslot, :admin, :action]` for a change an admin or operator made to the users."
  @spec admin_action(admin_action()) :: :ok
  def admin_action(action)
      when action in [
             :invite,
             :resend_invitation,
             :revoke_invitation,
             :promote,
             :demote,
             :delete_user
           ] do
    :telemetry.execute([:tymeslot, :admin, :action], %{count: 1}, %{action: action})
  end

  defp execute(event, metadata) do
    :telemetry.execute([:tymeslot, :auth | event], %{count: 1}, metadata)
  end

  # The social providers' slugs are the user row's `provider` values.
  defp provider_tag(provider) when provider in [:github, :google, :oauth], do: provider
  defp provider_tag("github"), do: :github
  defp provider_tag("google"), do: :google
  defp provider_tag("oauth"), do: :oauth
  defp provider_tag(_password_or_none), do: :none

  defp deletion_reason(nil), do: :none

  defp deletion_reason(reason) when is_binary(reason) do
    if reason in Policy.feedback_reasons(), do: reason, else: :other
  end

  defp deletion_reason(_other), do: :other
end
