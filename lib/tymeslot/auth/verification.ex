defmodule Tymeslot.Auth.Verification do
  @moduledoc """
  Handles user verification processes.
  """

  require Logger

  alias Tymeslot.Auth.{AccountTokens, RateLimit, SignupBrowser, SignupSecurity, UserSchema}
  alias Tymeslot.Auth.Helpers.AccountLogging
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Infrastructure.Config
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Repo
  alias Tymeslot.Security.{RateLimiter, SecurityLogger, Token}
  alias Tymeslot.Utils.UrlBuilder

  @type verification_result ::
          {:ok, term()} | {:error, atom()} | {:error, :rate_limited, String.t()}

  @doc """
  Issues a fresh verification token for a user, replacing any earlier one,
  and returns the raw token for the emailed link, bound to the `browser`
  asking for it (`Tymeslot.Auth.SignupBrowser`) when there is one.
  """
  @spec issue_verification_token(integer(), SignupBrowser.id() | nil) ::
          {:ok, UserSchema.t(), String.t()} | {:error, :user_not_found | :token_storage_failed}
  def issue_verification_token(user_id, browser \\ nil) do
    with {:ok, user} <- fetch_user(user_id, "storing verification token"),
         {:ok, updated_user, token} <-
           AccountTokens.issue(:verification, user, %{browser: browser}) do
      {:ok, updated_user, token}
    else
      {:error, :user_not_found} = error ->
        error

      {:error, _changeset} ->
        Logger.error("Token storage failed", user_id: user_id)
        {:error, :token_storage_failed}
    end
  end

  @doc """
  Verifies the user behind an email verification `token`: looks the user up
  by token, refuses an expired one, and marks the user as verified.
  """
  @spec verify_user(String.t()) :: {:ok, term()} | {:error, atom()}
  def verify_user(token) when is_binary(token) do
    # The token's row is locked while it is spent, so two clicks on the same
    # link cannot both verify.
    Repo.transaction(fn ->
      case AccountTokens.fetch(:verification, token, lock: true) do
        {:ok, user} ->
          case verify_fetched_user(user) do
            {:ok, verified_user} -> verified_user
            {:error, reason} -> Repo.rollback(reason)
          end

        # Not logged here: a token names no account, and a second post of a
        # spent link is routine. The caller reports the rejection.
        {:error, :invalid_token} ->
          Repo.rollback(:invalid_token)

        {:error, :token_expired, user} ->
          Logger.warning("Email verification failed - token expired")
          AccountLogging.log_operation_failure("email_verification", user.id, :token_expired)
          Repo.rollback(:token_expired)
      end
    end)
  end

  @doc """
  Verifies the email address behind `token` and decides whether the person who
  opened the link may be signed straight in.

  Auto-login is granted only in the browser that asked for the link: the one
  that signed up, or the one that proved the password at a refused sign-in.
  Anyone can sign up with someone else's address and a password of their own,
  so an owner following the link elsewhere is never put into an account whose
  password another person may know: they have to reset it to get in, which
  replaces it. A link forwarded or intercepted hands over no session either.

  `opts` carries the client (`:ip`, `:user_agent`, and the `:browser` id, see
  `Tymeslot.Auth.SignupBrowser`). Following links is
  limited per address; over the limit the result is
  `{:error, {:rate_limited, message}}` and the token is left untouched.
  """
  @spec verify_email_and_maybe_login(String.t(), keyword()) ::
          {:ok, term(), :auto_login | :manual}
          | {:error, atom() | {:rate_limited, String.t()}}
  def verify_email_and_maybe_login(token, opts) when is_binary(token) do
    limit = RateLimiter.check(:verification_link, opts[:ip])
    context = [event: "email_verification_link", ip: opts[:ip], user_agent: opts[:user_agent]]

    with :ok <- limit_link(limit, context),
         {:ok, verified_user} <- verify_user(token) do
      mode = if SignupBrowser.bound_to?(token, opts[:browser]), do: :auto_login, else: :manual
      {:ok, verified_user, mode}
    end
  end

  defp limit_link(limit, context) do
    case RateLimit.check(limit, context) do
      :ok -> :ok
      {:error, :rate_limited, message} -> {:error, {:rate_limited, message}}
    end
  end

  @doc """
  Sends `user` a fresh verification link, within the per-account and
  per-address limits the initial send and every resend share.

  `opts` carries the requesting client: `:ip` keys the limit, and `:browser`
  is where following the link may sign in.
  """
  @spec send_verification_email(UserSchema.t(), keyword()) :: verification_result()
  def send_verification_email(user, opts) do
    ip = opts[:ip]

    RateLimit.with_limit(
      RateLimiter.check_verification_rate_limit(user.id, ip),
      [event: "email_verification", identifier: user.id, ip: ip],
      fn ->
        issue_and_send(user, opts[:browser])
      end
    )
  end

  @doc """
  Resends the verification email for `email`, answering the same way whatever
  the address turns out to be.

  The address bucket is charged first, before anything is looked up, so the
  only refusal a caller can see depends on who is asking and never on the
  account. After that the reply is `:ok` for an unverified account (which is
  sent a fresh link), a verified one, an unknown address, `nil` (no account to
  resend for), and an account that has used up its own resend allowance: the
  mailbox is the only place the difference shows.

  Callers pass an address the requester has already proved is theirs (the
  session-bound unverified user), never one typed into a form.

  `opts` carries the client (`:ip`, `:user_agent`, `:browser`) and `:honeypot`, `true`
  when the resend comes from the decoy screen shown to a sign-up caught by the
  honeypot or the headless browser check; such resends are audited as bot
  traffic. `:tell_outcome`, `true` only for a requester who has already been
  told that this account's email did not go out (a provider sign-in to it,
  see `Tymeslot.Auth.SocialAuthentication.admit/3`), reports the account's own
  allowance like the address's, a failed send as `:not_sent` and an account
  verified since, from another device say, as `:already_verified`: there is
  nothing left to hide from them, and "sent" would be untrue.
  """
  @spec resend_verification_email_by_email(String.t() | nil, keyword()) ::
          :ok | {:error, :rate_limited, String.t()} | {:error, :not_sent | :already_verified}
  def resend_verification_email_by_email(email, opts) do
    ip = opts[:ip]

    result =
      RateLimit.with_limit(
        RateLimiter.check(:verification_ip, ip),
        [event: "email_verification", identifier: nil, ip: ip, user_agent: opts[:user_agent]],
        fn -> email |> account() |> resend(opts) end
      )

    if opts[:honeypot], do: audit_honeypot_resend(result, opts)
    result
  end

  # A resend from the decoy screen, where a sign-up caught by the honeypot or
  # the headless browser check lands, is a bot following the fake success path.
  # A refused one is recorded separately too, since it is the limiter rejecting
  # traffic already known to be a bot; there is no account to name it by.
  defp audit_honeypot_resend(:ok, opts), do: SignupSecurity.log_honeypot_resend(opts)

  defp audit_honeypot_resend({:error, :rate_limited, _message}, opts) do
    SecurityLogger.log_rate_limit_violation(nil, "email_verification_honeypot", %{
      ip_address: opts[:ip],
      user_agent: opts[:user_agent]
    })
  end

  @doc """
  Sends an unverified account a fresh verification link after its owner
  proved the password at sign-in, within the usual per-account and per-address
  limits.

  Silent by design: sign-in answers an unverified account exactly as it
  answers a wrong password, so this is how a genuine new user who lost the
  first email still gets one. Whatever happens here is logged, never returned.
  """
  @spec send_link_after_sign_in(UserSchema.t(), keyword()) :: :ok
  def send_link_after_sign_in(%UserSchema{verified_at: nil} = user, opts) do
    with {:error, reason} <- send_verification_email(user, opts) do
      Logger.error("Verification link after sign-in failed",
        user_id: user.id,
        reason: LogFormat.reason(reason)
      )
    end

    :ok
  end

  def send_link_after_sign_in(_verified_user, _opts), do: :ok

  defp account(nil), do: nil

  defp account(email) do
    case Config.user_queries_module().get_user_by_email(email) do
      {:ok, user} -> user
      _unknown -> nil
    end
  end

  defp resend(%{verified_at: nil} = user, opts) do
    result =
      RateLimit.with_limit(
        RateLimiter.check(:verification_user, user.id),
        [event: "email_verification", identifier: user.id, ip: opts[:ip]],
        fn ->
          with {:error, reason} <- issue_and_send(user, opts[:browser]) do
            Logger.error("Verification resend failed",
              user_id: user.id,
              reason: LogFormat.reason(reason)
            )

            {:error, :not_sent}
          end
        end
      )

    if opts[:tell_outcome], do: outcome(result), else: :ok
  end

  # No email goes out: the account is verified, or there is none.
  defp resend(account, opts), do: if(opts[:tell_outcome], do: nothing_sent(account), else: :ok)

  defp nothing_sent(nil), do: {:error, :not_sent}
  defp nothing_sent(_verified), do: {:error, :already_verified}

  defp outcome({:ok, _user}), do: :ok
  defp outcome(refused_or_failed), do: refused_or_failed

  # Private functions

  @spec verify_fetched_user(UserSchema.t()) :: verification_result()
  defp verify_fetched_user(user) do
    case mark_user_as_verified(user) do
      {:ok, updated_user} ->
        Logger.info("Email verification successful", user_id: updated_user.id)
        {:ok, updated_user}

      {:error, reason} = error ->
        Logger.error("Email verification failed", reason: LogFormat.reason(reason))
        # The token resolved and had not expired, only the update failed, so
        # the token may still be valid and unconsumed.
        AccountLogging.log_operation_failure("email_verification", user.id, reason)
        error
    end
  end

  @spec mark_user_as_verified(UserSchema.t()) :: {:ok, UserSchema.t()} | {:error, atom()}
  defp mark_user_as_verified(user) do
    case AccountTokens.consume(:verification, user) do
      {:ok, updated_user} ->
        AccountLogging.log_user_verified(updated_user, "email")
        :telemetry.execute([:tymeslot, :auth, :email_verified], %{count: 1}, %{})
        {:ok, updated_user}

      {:error, _changeset} ->
        AccountLogging.log_operation_failure("verification", user.id, :verification_failed)
        {:error, :verification_failed}
    end
  end

  defp fetch_user(user_id, context) do
    case Config.user_queries_module().get_user(user_id) do
      {:ok, user} ->
        {:ok, user}

      _other ->
        Logger.error("User not found", during: context, user_id: user_id)
        {:error, :user_not_found}
    end
  end

  defp issue_and_send(user, browser) do
    # Persist the token first, then queue the job with its hash; see
    # `Tymeslot.Auth.PasswordReset` for why the worker needs the hash.
    with {:ok, updated_user, token} <- issue_verification_token(user.id, browser),
         {:ok, _status} <-
           schedule_verification_email(
             updated_user,
             UrlBuilder.email_verification_url(token),
             Token.hash_token(token)
           ) do
      {:ok, updated_user}
    else
      {:error, :token_storage_failed} ->
        Logger.error("Failed to store verification token", user_id: user.id)
        {:error, :token_storage_failed}

      {:error, :user_not_found} ->
        Logger.error("Unknown error during email verification", user_id: user.id)
        {:error, :unknown}

      {:error, _reason} ->
        Logger.error("Failed to send verification email", user_id: user.id)
        {:error, :email_send_failed}
    end
  end

  defp schedule_verification_email(user, verification_url, token_hash) do
    # Use the email worker to send the verification email asynchronously.
    case EmailScheduler.schedule_email_verification(user.id, verification_url, token_hash) do
      {:ok, :scheduled} ->
        Logger.info("Verification email job scheduled", user_id: user.id)
        {:ok, :scheduled}

      {:ok, :duplicate} ->
        {:ok, :duplicate}

      {:error, reason} ->
        Logger.error("Failed to schedule verification email",
          user_id: user.id,
          reason: LogFormat.reason(reason)
        )

        {:error, reason}
    end
  end
end
