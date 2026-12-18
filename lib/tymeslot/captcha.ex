defmodule Tymeslot.Captcha do
  @moduledoc """
  The one entry point for bot checks on public forms.

  An instance runs one provider (`AppSettings` key `:captcha_provider`):
  `"none"` switches every check off whatever the per-form toggles say,
  `"recaptcha"` verifies Google reCAPTCHA v3 tokens, `"altcha"` verifies
  ALTCHA proof-of-work payloads. Forms and guards call `verify/3` and
  `active?/1` and never name a provider.

  Callers rate-limit before calling `verify/3`: an ALTCHA check costs one
  Argon2id derivation per attempt, in time and memory.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.AppSettings
  alias Tymeslot.AppSettings.CaptchaProviderDefault
  alias Tymeslot.Captcha.Altcha
  alias Tymeslot.Captcha.RecaptchaHelpers
  alias Tymeslot.Security.SecurityLogger
  alias Tymeslot.Security.Telemetry
  alias Tymeslot.Utils.UrlBuilder

  require Logger

  @type provider :: :none | :recaptcha | :altcha
  @type form :: :signup | :booking | :contact
  @type error :: :captcha_failed | :captcha_unavailable | :captcha_insecure_context

  @recaptcha_field "g-recaptcha-response"
  @altcha_field "altcha"

  @doc """
  The provider this instance runs.

  A value outside the three, which only hand-edited data or a deployment's
  own config can produce, is read as the computed default rather than as
  `none`, so a typo never switches protection off.
  """
  @spec provider() :: provider()
  def provider do
    case parse_provider(AppSettings.get(:captcha_provider)) do
      {:ok, provider} -> provider
      :error -> default_provider()
    end
  end

  @doc """
  Whether the check on `form` runs. `:contact` is active while either toggle
  is on. Always false for provider `none`; under reCAPTCHA both keys must be
  present too.
  """
  @spec active?(form()) :: boolean()
  def active?(form) do
    case provider() do
      :none -> false
      :recaptcha -> recaptcha_active?(form)
      :altcha -> toggle_on?(form)
    end
  end

  @doc """
  Whether `form` can only be sent from a page that is a secure context: the
  ALTCHA widget needs one, so a page served over plain HTTP (or a booking
  page embedded in a website served over it) cannot send the form.
  """
  @spec requires_secure_page?(form()) :: boolean()
  def requires_secure_page?(form), do: provider() == :altcha and active?(form)

  @doc """
  Why the provider defaults to what it does when nothing sets it; see
  `CaptchaProviderDefault.reason/1`.
  """
  @spec default_reason() :: CaptchaProviderDefault.reason()
  def default_reason, do: CaptchaProviderDefault.reason(CaptchaProviderDefault.env())

  @doc """
  Logs a warning at boot when bot protection is off because a deprecated
  `RECAPTCHA_*_ENABLED` variable turns a check on without reCAPTCHA keys
  (see `CaptchaProviderDefault`), saying how to opt in to ALTCHA.
  """
  @spec warn_if_legacy_toggle_keeps_protection_off() :: :ok
  def warn_if_legacy_toggle_keeps_protection_off do
    if provider() == :none and default_reason() == :legacy_toggle_without_keys do
      Logger.warning(
        "Bot protection stays off: a deprecated RECAPTCHA_*_ENABLED variable turns a " <>
          "check on, but no reCAPTCHA keys are set, so no check ran before and none " <>
          "runs now. To protect forms with ALTCHA, set CAPTCHA_PROVIDER=altcha or choose " <>
          "ALTCHA on the admin settings page, and rename the variable to its " <>
          "CAPTCHA_*_ENABLED form."
      )
    end

    :ok
  end

  @doc "Whether both reCAPTCHA keys are set in the environment."
  @spec recaptcha_keys_present?() :: boolean()
  def recaptcha_keys_present?,
    do: CaptchaProviderDefault.keys_present?(CaptchaProviderDefault.env())

  @doc """
  Whether the signup check is switched on, whatever the provider.

  Fixed by `CAPTCHA_SIGNUP_ENABLED` (or the deprecated
  `RECAPTCHA_SIGNUP_ENABLED`) when either is set; otherwise changeable from
  the admin settings (`Tymeslot.AppSettings`), for an emergency disable
  without a redeploy. `active?/1` is the question a form asks.
  """
  @spec signup_enabled?() :: boolean()
  def signup_enabled?, do: toggle(:signup_enabled)

  @doc "Whether the booking check is switched on; see `signup_enabled?/0`."
  @spec booking_enabled?() :: boolean()
  def booking_enabled?, do: toggle(:booking_enabled)

  @doc "Whether pages must allow Google's origins (reCAPTCHA is in use)."
  @spec loads_google?() :: boolean()
  def loads_google?,
    do: provider() == :recaptcha and any_toggle_on?() and recaptcha_keys_present?()

  @doc """
  Verifies the token in `params` for `form`.

  `params` is the map that holds the token field. Returns `:ok` when the
  check is off or passes (or, under reCAPTCHA, when Google could not be reached
  and the submission is let through, which the telemetry counts as
  `:unchecked`), `{:error, :captcha_failed}` when the check ran and
  failed (a payload replayed, an ALTCHA widget that could not fetch a
  challenge, or every ALTCHA verification slot on the node taken, which the
  telemetry counts as `:busy`; each asks the visitor to try again),
  `{:error, :captcha_unavailable}`
  when the visitor's browser could not run it (script blocked, no payload), and
  `{:error, :captcha_insecure_context}` when the ALTCHA widget cannot run on
  the page at all, because it was not served over HTTPS (see `Altcha`).
  """
  @spec verify(form(), map(), map()) :: :ok | {:error, error()}
  def verify(form, params, metadata) do
    provider = provider()
    outcome = check(provider, form, params, metadata)
    Telemetry.captcha_verified(form, provider, result_tag(outcome))

    case outcome do
      :busy -> {:error, :captcha_failed}
      {:error, _error} = failure -> failure
      _passed_or_skipped -> :ok
    end
  end

  # What the check came to: `:passed`, `:skipped` (the provider or the form's
  # toggle is off, so nothing ran), `:unchecked` (reCAPTCHA's verdict service
  # could not be reached, and the submission was let through), `:busy` (every
  # ALTCHA verification slot was taken) or the error `verify/3` answers.
  defp check(:none, _form, _params, _metadata), do: :skipped
  defp check(:recaptcha, form, params, metadata), do: verify_recaptcha(form, params, metadata)

  defp check(:altcha, form, params, metadata),
    do: if(toggle_on?(form), do: verify_altcha(form, params, metadata), else: :skipped)

  defp result_tag(:passed), do: :passed
  defp result_tag(:skipped), do: :skipped
  defp result_tag(:unchecked), do: :unchecked
  defp result_tag(:busy), do: :busy
  defp result_tag({:error, :captcha_failed}), do: :failed
  defp result_tag({:error, :captcha_unavailable}), do: :unavailable
  defp result_tag({:error, :captcha_insecure_context}), do: :insecure_context

  @doc """
  Whether `params` carry an ALTCHA payload for `verify/3` to check, which
  spends it: false when they carry none, or only a marker the widget posts
  when it could not run. Forms reset their widget after a refused submit only
  when this holds, so a solve still running is not cut short.
  """
  @spec altcha_payload?(map()) :: boolean()
  def altcha_payload?(params), do: Altcha.payload?(params[@altcha_field])

  # reCAPTCHA

  # A switched-on check without both keys does not run: misconfiguration
  # must not block legitimate visitors.
  defp recaptcha_active?(form), do: toggle_on?(form) and recaptcha_keys_present?()

  # Signup and booking go through `RecaptchaHelpers.verify/3` while their
  # toggle is on, which also logs (throttled) when the keys are missing.
  defp verify_recaptcha(:contact, params, metadata) do
    if recaptcha_active?(:contact) do
      token = params[@recaptcha_field]

      recaptcha_result(
        token,
        RecaptchaHelpers.verify_failing_open(token, "contact_recaptcha_unavailable", metadata)
      )
    else
      :skipped
    end
  end

  defp verify_recaptcha(form, params, metadata) do
    if toggle_on?(form) do
      token = params[@recaptcha_field]
      recaptcha_result(token, RecaptchaHelpers.verify_reporting_outage(form, token, metadata))
    else
      :skipped
    end
  end

  # `RecaptchaHelpers.verify_reporting_outage/3` answers `:ok` without a check
  # when the keys are missing (see `recaptcha_active?/1`).
  defp recaptcha_result(_token, :ok),
    do: if(recaptcha_keys_present?(), do: :passed, else: :skipped)

  # Google could not be reached and the submission went through unchecked.
  defp recaptcha_result(_token, {:ok, :service_unavailable}), do: :unchecked

  defp recaptcha_result(_token, {:ok, _details}), do: :passed

  defp recaptcha_result(token, {:error, reason}) do
    if reason == :recaptcha_script_blocked or blank?(token),
      do: {:error, :captcha_unavailable},
      else: {:error, :captcha_failed}
  end

  # ALTCHA

  defp verify_altcha(form, params, metadata) do
    case Altcha.verify(params[@altcha_field]) do
      :ok ->
        :passed

      {:error, :insecure_context} ->
        SecurityLogger.log_security_event(
          "captcha_insecure_context",
          Map.merge(metadata, %{provider: :altcha, form: form, reason: :insecure_context}),
          insecure_context_level()
        )

        {:error, :captcha_insecure_context}

      # Every verification slot on the node was taken: the instance is short
      # of capacity, which the operator should see, and the visitor failed
      # nothing, so it is not counted as a failed check. The visitor is asked
      # to try again, as for one.
      {:error, :busy} ->
        SecurityLogger.log_security_event(
          "captcha_busy",
          Map.merge(metadata, %{provider: :altcha, form: form, reason: :busy}),
          :warning
        )

        :busy

      {:error, reason} ->
        SecurityLogger.log_security_event(
          "captcha_failed",
          Map.merge(metadata, %{provider: :altcha, form: form, reason: reason})
        )

        # The widget's "no challenge reached me" marker (`:unreachable`) is a
        # check that ran and could not finish: the visitor should try again,
        # not look for a blocked script.
        {:error, if(reason == :missing, do: :captcha_unavailable, else: :captcha_failed)}
    end
  end

  defp any_toggle_on?, do: signup_enabled?() or booking_enabled?()

  defp parse_provider(value) when is_atom(value),
    do: parse_provider(Atom.to_string(value))

  defp parse_provider("none"), do: {:ok, :none}
  defp parse_provider("recaptcha"), do: {:ok, :recaptcha}
  defp parse_provider("altcha"), do: {:ok, :altcha}
  defp parse_provider(_unrecognised), do: :error

  defp default_provider do
    {:ok, provider} = parse_provider(CaptchaProviderDefault.compute(CaptchaProviderDefault.env()))
    provider
  end

  defp toggle_on?(:signup), do: signup_enabled?()
  defp toggle_on?(:booking), do: booking_enabled?()
  defp toggle_on?(:contact), do: signup_enabled?() or booking_enabled?()

  defp toggle(key) do
    :tymeslot
    |> AppEnv.get_env(:captcha, [])
    |> Keyword.get(key, false)
  end

  # With a public address that is not a secure origin the instance is
  # misconfigured, and every visitor is refused: a warning, so it stands out
  # in the logs. Otherwise the page the visitor saw was not secure through no
  # fault of the instance, typically a booking page embedded in a website
  # served over plain HTTP.
  defp insecure_context_level,
    do: if(Altcha.secure_origin?(UrlBuilder.base_url()), do: :info, else: :warning)

  defp blank?(token) when is_binary(token), do: String.trim(token) == ""
  defp blank?(_token), do: true
end
