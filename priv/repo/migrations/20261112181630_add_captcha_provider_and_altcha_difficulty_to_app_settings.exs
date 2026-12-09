defmodule Tymeslot.Repo.Migrations.AddCaptchaProviderAndAltchaDifficultyToAppSettings do
  use Ecto.Migration

  # Two nullable columns on the app_settings singleton: the instance-wide
  # bot-protection provider ("none", "recaptcha" or "altcha") and the ALTCHA
  # difficulty preset ("low", "standard" or "high"). Nil means "no admin
  # override", so existing rows need no backfill: the provider then falls back
  # to a default computed from the environment, and the difficulty to
  # "standard".
  def change do
    alter table(:app_settings) do
      add(:captcha_provider, :string)
      add(:altcha_difficulty, :string)
    end
  end
end
