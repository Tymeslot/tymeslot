defmodule Tymeslot.AppSettings.CaptchaProviderDefault do
  @moduledoc """
  The bot-protection provider an instance uses when nothing sets one.

  An instance that holds both reCAPTCHA keys keeps reCAPTCHA. One that turns
  a check on through a deprecated `RECAPTCHA_*_ENABLED` variable without the
  keys gets `none`: before the provider setting existed that check was
  silently skipped, and an upgrade must not put a widget on its forms. Any
  other instance gets ALTCHA, which needs no keys.

  Takes the environment as a map so it stays pure: production passes `env/0`.

  The admin-page counterpart of the deprecated variables, a toggle saved
  before the upgrade, is settled once by the migration
  `20261114064234_keep_keyless_recaptcha_toggles_unprotected`, which stores
  `none` for it.
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.AppSettings.EnvPins

  @type env :: %{optional(String.t()) => String.t()}
  @type reason :: :recaptcha_keys_present | :legacy_toggle_without_keys | :no_recaptcha_keys

  @key_vars ["RECAPTCHA_SITE_KEY", "RECAPTCHA_SECRET_KEY"]

  # Each toggle's variable and its deprecated predecessor, in EnvPins order.
  @toggle_vars [
    ["CAPTCHA_SIGNUP_ENABLED", "RECAPTCHA_SIGNUP_ENABLED"],
    ["CAPTCHA_BOOKING_ENABLED", "RECAPTCHA_BOOKING_ENABLED"]
  ]

  @doc """
  The variables `compute/1` and `reason/1` read, from the process
  environment. Only those, so the whole environment is not copied on every
  lookup.
  """
  @spec env() :: env()
  def env do
    for name <- @key_vars ++ List.flatten(@toggle_vars),
        value = AppEnv.get_system_env(name),
        into: %{},
        do: {name, value}
  end

  @doc "The default provider for `env`: `recaptcha`, `none` or `altcha`."
  @spec compute(env()) :: String.t()
  def compute(env) do
    case reason(env) do
      :recaptcha_keys_present -> "recaptcha"
      :legacy_toggle_without_keys -> "none"
      :no_recaptcha_keys -> "altcha"
    end
  end

  @doc "Why `compute/1` chose what it did, for the admin panel to explain."
  @spec reason(env()) :: reason()
  def reason(env) do
    cond do
      keys_present?(env) -> :recaptcha_keys_present
      legacy_toggle?(env) -> :legacy_toggle_without_keys
      true -> :no_recaptcha_keys
    end
  end

  @doc """
  Whether `env` holds both reCAPTCHA keys. A key that is unset, empty or only
  whitespace counts as missing. The one rule for key presence, shared by the
  provider default and the reCAPTCHA checks themselves.
  """
  @spec keys_present?(env()) :: boolean()
  def keys_present?(env), do: Enum.all?(@key_vars, &present?(Map.get(env, &1)))

  # A deprecated variable turns its toggle on: it is the one in effect (its
  # replacement is unset) and reads "true", as config/runtime.exs parses it.
  defp legacy_toggle?(env) do
    Enum.any?(@toggle_vars, fn [replacement | _deprecated] = vars ->
      case EnvPins.first_set(env, vars) do
        {var, "true"} -> var != replacement
        _other -> false
      end
    end)
  end

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false
end
