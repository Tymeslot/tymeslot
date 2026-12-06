defmodule Tymeslot.Auth.SignupSecurity do
  @moduledoc """
  Layered security gate for new-account signup.

  Runs the hybrid pipeline that decides whether a signup submission may
  proceed to actual user creation:

  1. **Honeypot** — a hidden form field that legitimate browsers leave empty;
     bots that auto-fill all fields trip it.
  2. **Time to submit** (`Tymeslot.Security.SubmitTiming`): a form sent
     faster after it appeared than a person or an agent reading it could is
     refused with an error the visitor can retry. Checked before the rate
     limit, so the retry is not charged for it.
  3. **Rate limit** — fast per-IP gate that runs before the bot check, so
     bots cannot spend unlimited attempts on it (Google API quota under
     reCAPTCHA, a PBKDF2 verification per attempt under ALTCHA). The per-address limit is
     not part of the gate: `Tymeslot.Auth.Registration` charges it once the
     input is valid, and answers it without refusing.
  4. **Bot check** (`Tymeslot.Security.Captcha`): the instance's provider,
     ALTCHA proof-of-work or reCAPTCHA v3, when the signup check is on.

  This module owns the gate decision only. `Tymeslot.Auth.Registration`
  runs it at the start of every sign-up, so the signup rate limit is charged
  exactly once per attempt; the caller then answers the outcome.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Auth.RateLimit
  alias Tymeslot.Security.Captcha
  alias Tymeslot.Security.Honeypot
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.SecurityLogger
  alias Tymeslot.Security.SubmitTiming

  @type metadata :: %{
          required(:ip) => String.t() | nil,
          optional(:user_agent) => String.t() | nil
        }

  @type gate_result ::
          :ok
          | :honeypot
          | {:error, :too_fast, String.t()}
          | {:error, :rate_limited, String.t()}
          | {:error, :captcha_failed, String.t()}
          | {:error, :captcha_unavailable, String.t()}
          | {:error, :captcha_insecure_context, String.t()}

  @doc """
  Decides whether a signup submission should proceed to registration.

  `opts` carries the request context (`:ip`, `:user_agent`), the form's
  `Tymeslot.Security.SubmitTiming.start/0` reading as `:form_shown_at` (left
  out, the submit is not timed), and `:bot_checks` (default `true`): `false`
  skips the honeypot, the time to submit and the bot check, which only a browser
  form can satisfy, for trusted server-side callers. The rate limit always
  applies.

  Returns:
  - `:honeypot` — bot-filled honeypot, caller should fake success
  - `:ok` — human submission within rate limits, caller may register
  - `{:error, kind, message}` — rejected by the time to submit, the rate
    limiter or the bot check
  """
  @spec gate(map(), keyword()) :: gate_result()
  def gate(user_params, opts) do
    metadata = opts |> Keyword.take([:ip, :user_agent]) |> Map.new()
    bot_checks? = Keyword.get(opts, :bot_checks, true)

    if bot_checks? and Honeypot.tripped?(user_params) do
      log_honeypot_signup(metadata)
      :honeypot
    else
      with :ok <- check_submit_timing(bot_checks?, opts[:form_shown_at], metadata),
           :ok <- check_rate_limit(user_params, metadata) do
        if bot_checks?, do: verify_captcha(user_params, metadata), else: :ok
      end
    end
  end

  defp check_submit_timing(false, _shown_at, _metadata), do: :ok

  defp check_submit_timing(true, shown_at, metadata) do
    case SubmitTiming.check(:signup, shown_at, %{
           ip_address: metadata[:ip],
           user_agent: metadata[:user_agent]
         }) do
      :ok -> :ok
      {:error, :too_fast} -> {:error, :too_fast, SubmitTiming.message()}
    end
  end

  @doc """
  Logs a honeypot-triggered "resend verification" attempt — the bot has
  followed the decoy success path and is requesting another email.
  """
  @spec log_honeypot_resend(metadata() | keyword()) :: :ok
  def log_honeypot_resend(metadata) do
    SecurityLogger.log_security_event("signup_honeypot_resend", %{
      ip_address: metadata[:ip],
      user_agent: metadata[:user_agent]
    })
  end

  defp log_honeypot_signup(metadata) do
    SecurityLogger.log_security_event("signup_honeypot_triggered", %{
      ip_address: metadata[:ip],
      user_agent: metadata[:user_agent]
    })
  end

  defp check_rate_limit(user_params, metadata) do
    email = user_params["email"]

    if is_binary(email) and email != "" do
      RateLimit.check(RateLimiter.check(:signup_ip, metadata[:ip]),
        event: "signup",
        identifier: email,
        ip: metadata[:ip],
        user_agent: metadata[:user_agent]
      )
    else
      {:error, :rate_limited,
       dgettext("auth", "Too many signup attempts. Please try again later.")}
    end
  end

  defp verify_captcha(user_params, metadata) do
    case Captcha.verify(:signup, user_params, metadata) do
      :ok ->
        :ok

      {:error, :captcha_failed} ->
        {:error, :captcha_failed,
         dgettext("auth", "Security verification failed. Please try again.")}

      {:error, :captcha_insecure_context} ->
        {:error, :captcha_insecure_context,
         dgettext(
           "auth",
           "Security verification needs a secure (HTTPS) connection, and this page was not loaded over one, so the form cannot be sent. Please let the site owner know."
         )}

      {:error, :captcha_unavailable} ->
        {:error, :captcha_unavailable,
         dgettext(
           "auth",
           "Security verification unavailable. Please enable JavaScript and refresh the page, or contact support if the problem persists."
         )}
    end
  end
end
