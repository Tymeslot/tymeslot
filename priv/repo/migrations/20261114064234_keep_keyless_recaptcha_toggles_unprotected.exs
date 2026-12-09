defmodule Tymeslot.Repo.Migrations.KeepKeylessRecaptchaTogglesUnprotected do
  use Ecto.Migration

  require Logger

  # excellent_migrations:safety-assured-for-this-file raw_sql_executed
  # One UPDATE on the app_settings singleton (a single row), so it takes no
  # meaningful lock and needs no batching.

  # A bot-protection toggle saved on the admin page before the provider setting
  # existed was a reCAPTCHA toggle. Without reCAPTCHA keys it did nothing, and
  # the new computed default (ALTCHA when no keys are set) would put a widget
  # on those forms at upgrade. Storing "none" keeps the instance as it was; the
  # admin page then shows bot protection off and the admin opts in to ALTCHA
  # deliberately.
  #
  # Decided against the environment the upgrade boots with: every start
  # script runs migrations in the release's own environment, before the
  # server. Skipped when both reCAPTCHA keys are set (the toggle was working,
  # and the default keeps reCAPTCHA) or when configuration already names a
  # provider (CAPTCHA_PROVIDER, or a deployment's own config), since then the
  # operator has chosen. A provider already saved is never touched.
  def up do
    if not recaptcha_keys_present?() and is_nil(configured_provider()) do
      %{num_rows: marked} =
        repo().query!("""
        UPDATE app_settings
        SET captcha_provider = 'none'
        WHERE captcha_provider IS NULL
          AND (captcha_signup_enabled IS TRUE OR captcha_booking_enabled IS TRUE)
        """)

      if marked > 0 do
        Logger.warning(
          "Bot protection stays off: a bot-protection toggle was on without reCAPTCHA " <>
            "keys, which never ran a check, so the bot-protection provider is now saved " <>
            "as \"none\". To protect forms with ALTCHA, choose it on the admin settings " <>
            "page or set CAPTCHA_PROVIDER=altcha."
        )
      end
    end

    :ok
  end

  # Nothing to undo: the stored "none" is an ordinary admin value, and the
  # column itself belongs to an earlier migration.
  def down, do: :ok

  defp recaptcha_keys_present? do
    Enum.all?(["RECAPTCHA_SITE_KEY", "RECAPTCHA_SECRET_KEY"], fn var ->
      String.trim(System.get_env(var, "")) != ""
    end)
  end

  defp configured_provider do
    :tymeslot |> Application.get_env(:captcha, []) |> Keyword.get(:provider)
  end
end
