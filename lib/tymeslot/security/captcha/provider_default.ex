defmodule Tymeslot.Security.Captcha.ProviderDefault do
  @moduledoc """
  The bot-protection provider an instance uses when nothing sets one.

  An instance that already holds both reCAPTCHA keys keeps reCAPTCHA; any
  other instance gets ALTCHA, which needs no keys. Takes the environment as a
  map so it stays pure: production passes `System.get_env/0`.
  """

  @type env :: %{optional(String.t()) => String.t()}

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
    if present?(env, "RECAPTCHA_SITE_KEY") and present?(env, "RECAPTCHA_SECRET_KEY"),
      do: :recaptcha_keys_present,
      else: :no_recaptcha_keys
  end

  defp present?(env, var), do: String.trim(Map.get(env, var, "")) != ""
end
