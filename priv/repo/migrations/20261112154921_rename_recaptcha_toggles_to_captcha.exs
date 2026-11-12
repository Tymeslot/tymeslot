defmodule Tymeslot.Repo.Migrations.RenameRecaptchaTogglesToCaptcha do
  use Ecto.Migration
  # excellent_migrations:safety-assured-for-this-file column_renamed
  # app_settings is a single-row table that AppSettings.get!/0 and update/1 read
  # and write at request time. An old release still serving during an
  # overlapping deploy (e.g. Railway) can briefly error on its admin settings
  # page; acceptable, as it is admin-only and short-lived.

  def change do
    rename table(:app_settings), :recaptcha_signup_enabled, to: :captcha_signup_enabled
    rename table(:app_settings), :recaptcha_booking_enabled, to: :captcha_booking_enabled
  end
end
