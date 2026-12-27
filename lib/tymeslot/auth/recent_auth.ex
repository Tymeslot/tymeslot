defmodule Tymeslot.Auth.RecentAuth do
  @moduledoc """
  Recent authentication for changes that could send a user's mail,
  bookings, credentials or money somewhere else: saving or switching on a custom
  sender, connecting a calendar or video account or changing where an
  existing one points, adding a webhook, Slack or Telegram destination for
  booking notifications or changing where one points, and connecting the
  Stripe account that paid bookings pay out to.

  Such a change is allowed only while the browser making it signed in, or
  confirmed who it is, within the last `:recent_auth_window_minutes`
  (15 by default). A stolen session cookie or an unattended browser is then
  not enough on its own to redirect a host's booking emails, calendar or
  payments.

  The proof is the acting browser's session token. The web layer reads it
  from the signed session cookie on the server and hands it to the context,
  which loads that session's row and its `authenticated_at` here; nothing
  the browser sends, and no flag on a struct, can stand in for it. The
  guarded context functions take it as the `:session_token` option and
  refuse with `{:error, :reauthentication_required}` when it is missing,
  belongs to another user, has expired, or authenticated too long ago.

  Signing in starts the window (`Tymeslot.Auth.Session.create_session/2`);
  nothing that only keeps a session alive moves it. Once it has lapsed the
  user confirms who they are again, by the route `confirmation_method/1`
  names:

    * an account with a password re-enters it (`confirm_password/4`), which
      restarts the window for this session. Attempts are rate-limited per
      account (`:identity_confirmation`).
    * an account with no password (signed up through Google, GitHub or SSO),
      or one whose password this deployment no longer signs in with
      (`password_auth_enabled` off) that has a provider linked, signs in
      again through that provider. That creates a new session, and so a
      fresh window.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Auth.OAuth.Providers
  alias Tymeslot.Auth.{PasswordUpgrade, UserSchema, UserSessionQueries, Validation}
  alias Tymeslot.Clock
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Security.{RateLimiter, SecurityLogger}

  @default_window_minutes 15

  @type session_token :: String.t() | nil
  @type provider_link :: %{slug: String.t(), name: String.t()}
  @type confirmation_method :: :password | {:providers, [provider_link()]} | :unavailable

  @doc """
  How long a sign-in or confirmation counts as recent, in minutes:
  `config :tymeslot, :recent_auth_window_minutes`, #{@default_window_minutes} by default.
  """
  @spec window_minutes() :: pos_integer()
  def window_minutes do
    case AppEnv.get_env(:tymeslot, :recent_auth_window_minutes, @default_window_minutes) do
      minutes when is_integer(minutes) and minutes > 0 -> minutes
      _invalid -> @default_window_minutes
    end
  end

  @doc """
  `:ok` when `session_token` names a live session of `user_id` that
  authenticated within the window, else `{:error, :reauthentication_required}`.
  """
  @spec require_recent(pos_integer() | nil, session_token()) ::
          :ok | {:error, :reauthentication_required}
  def require_recent(user_id, session_token) do
    if recent?(user_id, session_token), do: :ok, else: {:error, :reauthentication_required}
  end

  @doc "Whether `require_recent/2` would allow a change now."
  @spec recent?(pos_integer() | nil, session_token()) :: boolean()
  def recent?(user_id, session_token)
      when is_integer(user_id) and is_binary(session_token) and session_token != "" do
    case UserSessionQueries.get_live_session_for_user(session_token, user_id) do
      %{authenticated_at: %DateTime{} = at} ->
        DateTime.diff(Clock.utc_now(), at, :second) < window_minutes() * 60

      _missing_or_never ->
        false
    end
  end

  def recent?(_user_id, _session_token), do: false

  @doc """
  How `user` confirms who they are once the window has lapsed: `:password`,
  `{:providers, providers}` naming (`%{slug: _, name: _}`, in button order)
  the enabled sign-in providers linked to the account, or `:unavailable`
  when it has neither (an operator switched its provider off). Only the
  operator can help such an account: an account created through a provider
  is refused both a password sign-in (`Tymeslot.Auth.Authentication`) and a
  password reset (`Tymeslot.Auth.PasswordReset`).

  The password is the way while this deployment signs in with passwords.
  With `password_auth_enabled` off, a linked provider is, as it is the way
  the account signs in; the password stays the way only for an account with
  no provider linked, which has nothing else.
  """
  @spec confirmation_method(UserSchema.t()) :: confirmation_method()
  def confirmation_method(%UserSchema{password_hash: hash} = user) do
    case {is_binary(hash), Config.password_auth_enabled?(), Providers.linked(user)} do
      {true, true, _linked} -> :password
      {true, false, []} -> :password
      {false, _enabled, []} -> :unavailable
      {_has_password, _enabled, providers} -> {:providers, Enum.map(providers, &provider_link/1)}
    end
  end

  defp provider_link(provider),
    do: %{slug: Providers.fetch!(provider).slug, name: Providers.name(provider)}

  @doc """
  Confirms `user`'s identity for the session `session_token` with their
  current password and restarts its window.

  Refused with `{:error, :password_auth_disabled}` for an account with a
  password when `confirmation_method/1` names another way. Every attempt is charged to the
  account's `:identity_confirmation` limit before the password is checked. `opts` carries the client (`:ip`,
  `:user_agent`) for the audit entry a wrong password writes.
  """
  @spec confirm_password(UserSchema.t(), session_token(), term(), keyword()) ::
          :ok
          | {:error,
             :missing_password
             | :invalid_password
             | :password_auth_disabled
             | :session_expired
             | {:rate_limited, String.t()}}
  def confirm_password(%UserSchema{id: user_id} = user, session_token, password, opts \\ []) do
    with :ok <- accepts_password(user),
         :ok <- Validation.validate_current_password_input(password),
         :ok <- charge(user_id),
         :ok <- check_password(user, password, opts) do
      restart_window(user_id, session_token)
    end
  end

  # An account with no password fails the password check itself.
  defp accepts_password(%UserSchema{password_hash: hash} = user) when is_binary(hash) do
    if confirmation_method(user) == :password,
      do: :ok,
      else: {:error, :password_auth_disabled}
  end

  defp accepts_password(_passwordless), do: :ok

  defp charge(user_id) do
    case RateLimiter.check(:identity_confirmation, user_id) do
      :ok -> :ok
      {:error, :rate_limited, message} -> {:error, {:rate_limited, message}}
    end
  end

  defp check_password(user, password, opts) do
    case Validation.check_current_password(user, password) do
      :ok ->
        PasswordUpgrade.upgrade(user, password)

      {:error, reason} = error ->
        SecurityLogger.log_security_event(
          "identity_confirmation_failed",
          %{
            user_id: user.id,
            reason: reason,
            ip_address: opts[:ip],
            user_agent: opts[:user_agent]
          },
          :warning
        )

        error
    end
  end

  defp restart_window(user_id, session_token) when is_binary(session_token) do
    case UserSessionQueries.mark_authenticated(session_token, user_id, Clock.utc_now()) do
      1 -> :ok
      0 -> {:error, :session_expired}
    end
  end

  defp restart_window(_user_id, _session_token), do: {:error, :session_expired}
end
