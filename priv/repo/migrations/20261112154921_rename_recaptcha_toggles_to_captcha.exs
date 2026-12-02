defmodule Tymeslot.Repo.Migrations.RenameRecaptchaTogglesToCaptcha do
  use Ecto.Migration
  # excellent_migrations:safety-assured-for-this-file column_renamed
  # app_settings is a single-row table that AppSettings.get!/0 and update/1 read
  # and write at request time. During an overlapping deploy (e.g. Railway) an
  # old release still serving can error on its admin settings page, and an old
  # node that (re)loads its settings after this runs gets a failed read, which
  # AppSettingsQueries.get_settings/1 turns into "no overrides": that node
  # serves with every admin-saved setting dropped until it is replaced.
  # Acceptable, as it lasts only as long as the overlap.

  def change do
    rename table(:app_settings), :recaptcha_signup_enabled, to: :captcha_signup_enabled
    rename table(:app_settings), :recaptcha_booking_enabled, to: :captcha_booking_enabled
  end
end
