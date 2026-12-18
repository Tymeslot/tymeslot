defmodule Tymeslot.Captcha.RecaptchaHelpers do
  @moduledoc """
  Helper functions for reCAPTCHA v3 integration.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.AppSettings.CaptchaProviderDefault
  alias Tymeslot.Captcha.Recaptcha
  require Logger

  # Sent by `assets/js/hooks/recaptcha_v3_hook.js` in place of a token when the
  # reCAPTCHA script could not load.
  @script_blocked_marker "RECAPTCHA_SCRIPT_BLOCKED"

  @doc """
  Returns the reCAPTCHA site key from environment variables.
  """
  @spec site_key() :: String.t() | nil
  def site_key do
    AppEnv.get_system_env("RECAPTCHA_SITE_KEY")
  end

  @spec signup_min_score() :: float()
  def signup_min_score do
    recaptcha_cfg = AppEnv.get_env(:tymeslot, :recaptcha, [])
    Keyword.get(recaptcha_cfg, :signup_min_score, 0.3)
  end

  @spec signup_action() :: String.t()
  defp signup_action do
    recaptcha_cfg = AppEnv.get_env(:tymeslot, :recaptcha, [])
    Keyword.get(recaptcha_cfg, :signup_action, "signup_form")
  end

  @spec expected_hostnames() :: [String.t()]
  def expected_hostnames do
    recaptcha_cfg = AppEnv.get_env(:tymeslot, :recaptcha, [])
    Keyword.get(recaptcha_cfg, :expected_hostnames, [])
  end

  # Default minimum score for booking reCAPTCHA verification.
  # Google recommends 0.5 for most cases, but we use 0.3 to reduce false positives
  # for legitimate users on VPNs, mobile networks, or with privacy extensions.
  # Combined with honeypot and rate limiting for defense in depth.
  @default_booking_min_score 0.3

  @doc """
  Returns the minimum reCAPTCHA score required for booking submissions.

  Defaults to #{@default_booking_min_score} if not configured. Lower scores are more
  permissive (reduce false positives) but may allow more bot traffic.
  """
  @spec booking_min_score() :: float()
  def booking_min_score do
    recaptcha_cfg = AppEnv.get_env(:tymeslot, :recaptcha, [])
    Keyword.get(recaptcha_cfg, :booking_min_score, @default_booking_min_score)
  end

  @spec booking_action() :: String.t()
  def booking_action do
    recaptcha_cfg = AppEnv.get_env(:tymeslot, :recaptcha, [])
    Keyword.get(recaptcha_cfg, :booking_action, "booking_form")
  end

  @doc """
  Verifies the reCAPTCHA token a public form (`:booking` or `:signup`)
  submitted. Whether the form's protection is switched on is the caller's
  question (`Tymeslot.Captcha`), asked before this is called.

  Each form has its own score threshold and expected action. A form whose
  protection is switched on without keys is let through, with a warning
  logged at most once a minute.

  Accepts a nil or empty token, which fails verification when protection is
  active. `metadata` may carry `:ip` and `:user_agent` for the log lines.

  Returns:
  - `:ok` when the keys are missing, when verification passes, or when
    Google could not be reached (`verify_failing_open/4` reports that as
    `{:ok, :service_unavailable}`, which this function collapses to `:ok`)
  - `{:error, :recaptcha_failed}` when verification fails
  - `{:error, :recaptcha_script_blocked}` when the client reported the reCAPTCHA
    script could not load (JS disabled, CSP blocked, extension blocked) and
    Google, asked anyway, rejected the marker
  """
  @spec verify(:booking | :signup, String.t() | nil, map()) ::
          :ok | {:error, :recaptcha_failed} | {:error, :recaptcha_script_blocked}
  def verify(form, token, metadata) when form in [:booking, :signup] do
    case verify_reporting_outage(form, token, metadata) do
      {:ok, :service_unavailable} -> :ok
      result -> result
    end
  end

  @doc """
  Verifies a form's token as `verify/3` does, but reports a submission
  accepted because Google could not be reached as `{:ok, :service_unavailable}`
  instead of folding it into `:ok`, for a caller that records that no check
  ran.
  """
  @spec verify_reporting_outage(:booking | :signup, String.t() | nil, map()) ::
          :ok
          | {:ok, :service_unavailable}
          | {:error, :recaptcha_failed}
          | {:error, :recaptcha_script_blocked}
  def verify_reporting_outage(form, token, metadata) when form in [:booking, :signup] do
    if keys_present?() do
      verify_form_token(form, token, metadata)
    else
      log_disabled_due_to_missing_keys(form, metadata)
    end
  end

  @doc """
  Verifies a reCAPTCHA token, accepting the submission without a verdict if,
  and only if, Google could not be reached.

  The one outage policy for every public form. Losing a booking, a sign-up or a
  message to a Google outage costs more than letting a little spam through
  while it lasts, and the honeypot and rate limits still apply. Everything
  else still rejects: every verdict Google gives (a rejected token, a low
  score, a mismatched action or hostname), a missing or oversized token, and a
  missing secret.

  The script-blocked marker the client hook sends when the reCAPTCHA script
  cannot load is verified like any token, never answered locally: Google
  rejects it while siteverify answers, so it passes only when siteverify is
  unreachable too.

  `event` is the `event:` key of the warning logged when a submission is
  accepted without a verdict; `metadata` may carry `:ip` and `:user_agent` for
  it. `opts` are `Recaptcha.verify/2`'s.

  Returns `{:ok, details}` for a passing verdict, `{:ok, :service_unavailable}`
  for a submission accepted during an outage, and `{:error, reason}` otherwise.
  """
  @spec verify_failing_open(term(), String.t(), map(), [Recaptcha.verify_opt()]) ::
          {:ok, %{score: float(), action: String.t() | nil, hostname: String.t() | nil}}
          | {:ok, :service_unavailable}
          | {:error, atom()}
  def verify_failing_open(token, event, metadata, opts \\ []) do
    case Recaptcha.verify(token, opts) do
      {:error, :recaptcha_service_unavailable} ->
        Logger.warning("Submission accepted without reCAPTCHA: siteverify unavailable",
          event: event,
          script_blocked: token == @script_blocked_marker,
          ip: metadata[:ip] || "unknown",
          user_agent: metadata[:user_agent] || "unknown"
        )

        {:ok, :service_unavailable}

      result ->
        result
    end
  end

  # The booking and signup checks differ only in their settings and in the
  # names their log lines carry.
  @form_logs %{
    booking: %{
      passed: {"Booking reCAPTCHA passed", "booking_recaptcha_passed"},
      failed: {"Booking reCAPTCHA failed", "booking_recaptcha_failed"},
      script_blocked:
        {"Booking attempted with reCAPTCHA script blocked", "booking_recaptcha_script_blocked"},
      unavailable: "booking_recaptcha_unavailable",
      missing_keys:
        {"Booking reCAPTCHA is enabled but missing keys; booking protection is disabled",
         "booking_recaptcha_disabled_missing_keys"}
    },
    signup: %{
      passed: {"Signup reCAPTCHA passed", "signup_recaptcha_passed"},
      failed: {"Signup reCAPTCHA failed", "signup_recaptcha_failed"},
      script_blocked:
        {"Signup attempted with reCAPTCHA script blocked", "signup_recaptcha_script_blocked"},
      unavailable: "signup_recaptcha_unavailable",
      missing_keys:
        {"Signup reCAPTCHA is enabled but missing keys; signup protection is disabled",
         "signup_recaptcha_disabled_missing_keys"}
    }
  }

  defp verify_form_token(form, token, metadata) do
    logs = Map.fetch!(@form_logs, form)
    {passed_message, passed_event} = logs.passed
    {failed_message, failed_event} = logs.failed
    {blocked_message, blocked_event} = logs.script_blocked
    threshold = form_min_score(form)
    ip = metadata[:ip] || "unknown"
    user_agent = metadata[:user_agent] || "unknown"

    opts = [
      min_score: threshold,
      expected_action: form_action(form),
      expected_hostnames: expected_hostnames()
    ]

    case verify_failing_open(token, logs.unavailable, metadata, opts) do
      {:ok, :service_unavailable} ->
        {:ok, :service_unavailable}

      {:ok, %{score: score, action: action, hostname: hostname}} ->
        Logger.info(passed_message,
          event: passed_event,
          score: score,
          threshold: threshold,
          action: action,
          hostname: hostname,
          ip: ip,
          user_agent: user_agent
        )

        :ok

      # Google answered and refused the marker: the script really did not load
      # in a browser while reCAPTCHA was up, so the visitor gets the advice that
      # fits (enable JavaScript, allow the script) rather than a bare failure.
      {:error, _reason} when token == @script_blocked_marker ->
        Logger.warning(blocked_message,
          event: blocked_event,
          ip: ip,
          user_agent: user_agent,
          hint:
            "Check: JavaScript disabled, browser extension, or Content-Security-Policy blocking reCAPTCHA"
        )

        {:error, :recaptcha_script_blocked}

      {:error, reason} ->
        Logger.warning(failed_message,
          event: failed_event,
          reason: reason,
          threshold: threshold,
          ip: ip,
          user_agent: user_agent
        )

        {:error, :recaptcha_failed}
    end
  end

  defp form_min_score(:booking), do: booking_min_score()
  defp form_min_score(:signup), do: signup_min_score()

  defp form_action(:booking), do: booking_action()
  defp form_action(:signup), do: signup_action()

  defp keys_present?, do: CaptchaProviderDefault.keys_present?(CaptchaProviderDefault.env())

  # Avoid log spam by emitting at most once per minute per node and form. The
  # timestamp is swapped atomically, so concurrent submissions log it once.
  defp log_disabled_due_to_missing_keys(form, metadata) do
    now_sec = System.system_time(:second)
    counter = throttle_counter({__MODULE__, :missing_keys_logged_at, form})
    last_sec = :atomics.get(counter, 1)

    if now_sec - last_sec >= 60 and
         :atomics.compare_exchange(counter, 1, last_sec, now_sec) == :ok do
      {message, event} = Map.fetch!(@form_logs, form).missing_keys

      Logger.warning(message,
        event: event,
        ip: metadata[:ip] || "unknown",
        user_agent: metadata[:user_agent] || "unknown"
      )
    end

    :ok
  end

  defp throttle_counter(key) do
    case :persistent_term.get(key, nil) do
      nil ->
        counter = :atomics.new(1, [])
        :persistent_term.put(key, counter)
        counter

      counter ->
        counter
    end
  end
end
