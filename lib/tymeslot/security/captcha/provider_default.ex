defmodule Tymeslot.Security.Captcha.ProviderDefault do
  @moduledoc """
  The bot-protection provider an instance uses when nothing sets one.

  An instance that already holds both reCAPTCHA keys keeps reCAPTCHA; any
  other instance gets ALTCHA, which needs no keys. Takes the environment as a
  map so it stays pure: production passes `System.get_env/0`.
  """

  @type env :: %{optional(String.t()) => String.t()}

  @key_vars ["RECAPTCHA_SITE_KEY", "RECAPTCHA_SECRET_KEY"]

  @doc """
  The reCAPTCHA key variables from the process environment, for
  `compute/1` and `reason/1`. Only those two, so the whole environment is not
  copied on every lookup.
  """
  @spec key_env() :: env()
  def key_env do
    for name <- @key_vars, value = System.get_env(name), into: %{}, do: {name, value}
  end

  @doc "The default provider for `env`: `recaptcha` or `altcha`."
  @spec compute(env()) :: String.t()
  def compute(env) do
    case reason(env) do
      :recaptcha_keys_present -> "recaptcha"
      :no_recaptcha_keys -> "altcha"
    end
  end

  @doc "Why `compute/1` chose what it did, for the admin panel to explain."
  @spec reason(map()) :: :recaptcha_keys_present | :no_recaptcha_keys
  def reason(env) do
    if keys_present?(env), do: :recaptcha_keys_present, else: :no_recaptcha_keys
  end

  @doc """
  Whether `env` holds both reCAPTCHA keys. A key that is unset, empty or only
  whitespace counts as missing. The one rule for key presence, shared by the
  provider default and the reCAPTCHA checks themselves.
  """
  @spec keys_present?(map()) :: boolean()
  def keys_present?(env), do: Enum.all?(@key_vars, &present?(Map.get(env, &1)))

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false
end
