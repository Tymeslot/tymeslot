defmodule Tymeslot.Auth.Authentication do
  @moduledoc """
  Handles user authentication for email/password login.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Auth.ErrorFormatter
  alias Tymeslot.Auth.{PasswordUpgrade, RateLimit, Telemetry}
  alias Tymeslot.Auth.{UserQueries, Validation, Verification}
  alias Tymeslot.Security.{Password, RateLimiter, SecurityLogger, ValidationLog}

  @doc """
  Authenticates a user with the given email and password.

  ## Parameters
    - email: String.t() (user email)
    - password: String.t() (user password)
    - opts: Keyword list; `:ip` and `:user_agent` identify the client for
      the rate limit, the lockout tracker and the audit trail, and `:browser`
      (`Tymeslot.Auth.SignupBrowser`) is the one a verification link sent
      from here will sign in

  ## Returns
    - {:ok, user, flash_info} on success
    - {:error, reason, flash_error} on failure

  A wrong password, an unknown address, an account with no password and an
  unverified account (even with its correct password) all return the same
  generic error, which also points a recent sign-up at their inbox. An
  unverified account whose password was proved is sent a fresh verification
  link, quietly; see `Verification.send_link_after_sign_in/2`.
  """
  @spec authenticate_user(String.t(), String.t(), keyword()) ::
          {:ok, term(), String.t() | nil}
          | {:error, atom(), String.t()}
          | {:error, :invalid_input, map()}
  def authenticate_user(email, password, opts \\ []) do
    # PostgreSQL rejects a null byte in a string, so one left in the address
    # would fail the lookup query instead of the sign-in.
    email = strip_null_bytes(email)

    case Validation.validate_login_input(email, password) do
      :ok ->
        check_rate_limit_and_authenticate(email, password, opts)

      {:error, errors} ->
        log_rejected_input(errors, opts)
        {:error, :invalid_input, errors}
    end
  end

  defp strip_null_bytes(email) when is_binary(email), do: String.replace(email, "\x00", "")
  defp strip_null_bytes(email), do: email

  # Nothing was checked against an account, so this is not a failed login, and
  # autofill or an empty form gets here: under its own event it counts towards
  # neither the failed-login alert nor the lockout. The submitted values stay
  # out of it.
  defp log_rejected_input(errors, opts) do
    SecurityLogger.log_security_event("login_input_rejected", %{
      reason: ValidationLog.field_names(errors),
      ip_address: opts[:ip],
      user_agent: opts[:user_agent]
    })
  end

  defp check_rate_limit_and_authenticate(email, password, opts) do
    RateLimit.with_limit(
      RateLimiter.check_auth_rate_limit(email, opts[:ip]),
      [event: "authentication", identifier: email, ip: opts[:ip], user_agent: opts[:user_agent]],
      fn -> authenticate_with_password(email, password, opts) end
    )
  end

  defp authenticate_with_password(email, password, opts) do
    case UserQueries.get_user_by_email(email) do
      {:error, :not_found} ->
        # Perform a dummy hash check to prevent timing-based email enumeration.
        # Without this, an attacker can distinguish "user not found" (fast) from
        # "wrong password" (slow hash check) by measuring response time.
        Password.no_user_verify()

        # Logged once, as the security event; the reason says the account
        # does not exist.
        SecurityLogger.log_authentication_attempt(email, false, "user_not_found", %{
          ip_address: opts[:ip],
          user_agent: opts[:user_agent]
        })

        Telemetry.login_failed(:user_not_found)

        {:error, :not_found, ErrorFormatter.format_auth_error(:not_found)}

      {:ok, user} ->
        verify_user_password(user, password, opts)
    end
  end

  # The password is checked before anything about the account is revealed.
  # "Not verified" and "social login" are only disclosed to someone who has
  # just proved they hold the password; everyone else gets the same generic
  # error, at the same hashing cost, as a wrong password on any other account.
  defp verify_user_password(user, password, opts) do
    if password_matches?(user, password) do
      authorise_login(user, password, opts)
    else
      log_auth_attempt(user, :invalid_password, opts)
      Telemetry.login_failed(:invalid_password)
      record_auth_attempt(user, false, opts)
      {:error, :invalid_password, ErrorFormatter.format_auth_error(:invalid_password)}
    end
  end

  defp authorise_login(user, password, opts) do
    cond do
      user.provider not in [nil, "email"] ->
        # A proved password is never a failed guess, so it clears the lockout
        # counter rather than adding to it.
        record_auth_attempt(user, true, opts)
        log_auth_attempt(user, :oauth_user, opts)
        Telemetry.login_failed(:oauth_user)
        {:error, :oauth_user, ErrorFormatter.format_auth_error(:oauth_user)}

      # Anyone can sign up an unverified account for an address they do not
      # own, so admitting to one, even to the holder of its password, would
      # tell them the address was free. It is answered as a wrong password,
      # and counted as one so the lockout cannot tell them apart either. The
      # genuine owner is sent a fresh link instead, which only they can read.
      user.verified_at == nil ->
        log_auth_attempt(user, :email_not_verified, opts)
        Telemetry.login_failed(:email_not_verified)
        record_auth_attempt(user, false, opts)
        Verification.send_link_after_sign_in(user, opts)
        {:error, :invalid_password, ErrorFormatter.format_auth_error(:invalid_password)}

      true ->
        record_auth_attempt(user, true, opts)
        log_auth_attempt(user, :success, opts)
        PasswordUpgrade.upgrade(user, password)

        Telemetry.login_completed(:password)

        {:ok, user, dgettext("auth", "Login successful.")}
    end
  end

  # Records the attempt against the failed-login throttle and audits the
  # moment the account crosses the throttle threshold.
  #
  # `check_auth_rate_limit/2` runs *before* this, as a read-only pre-check
  # (a count of the failed-login bucket) that returns an error without
  # recording anything once the failure count reaches the throttle threshold
  # (10 in the last hour). Under strictly sequential brute force that
  # short-circuits `authenticate_with_password/3` before this function can
  # record another failure, so the count freezes at the threshold and this
  # emits once per hour, as the 1-hour sliding window ages old attempts out
  # and throttling re-triggers. Throttling is the whole defence by design;
  # see `Tymeslot.Security.RateLimiter.Auth` for why there is no harder tier.
  #
  # That is not the concurrent case: the pre-check is read-only and separate
  # from the write below, so every request already past the pre-check when
  # the threshold is crossed records its own failure here and emits its own
  # `account_lockout` event. This function has no idempotency guard, so a
  # burst of concurrent failed logins against one account produces one
  # `account_lockout` audit entry per in-flight attempt, not one per lockout.
  defp record_auth_attempt(user, success, opts) do
    case RateLimiter.record_auth_attempt(user.email, opts[:ip], success) do
      {:error, :account_throttled, _message} ->
        SecurityLogger.log_account_lockout(user.email, "account_throttled", %{
          user_id: user.id,
          ip_address: opts[:ip],
          user_agent: opts[:user_agent]
        })

        Telemetry.lockout()

      _other ->
        :ok
    end
  end

  defp log_auth_attempt(user, :success, opts) do
    SecurityLogger.log_authentication_attempt(user.email, true, "success", %{
      user_id: user.id,
      ip_address: opts[:ip],
      user_agent: opts[:user_agent]
    })
  end

  defp log_auth_attempt(user, reason, opts) do
    SecurityLogger.log_authentication_attempt(user.email, false, to_string(reason), %{
      user_id: user.id,
      ip_address: opts[:ip],
      user_agent: opts[:user_agent]
    })
  end

  # An account without a password (signed up through a social login) still
  # pays for a dummy hash, so it cannot be told apart by response time.
  defp password_matches?(%{password_hash: hash}, password) when is_binary(hash),
    do: Password.verify_password(password, hash)

  defp password_matches?(_user, _password), do: Password.no_user_verify()
end
