defmodule Tymeslot.Migrations.RenameRecaptchaTogglesToCaptchaTest do
  @moduledoc """
  Value-correctness regression for
  `20261112154921_rename_recaptcha_toggles_to_captcha`: a toggle an admin
  already saved must still be on after the rename, and after rolling it back.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :database
  @moduletag :infrastructure
  @moduletag :migrations
  @moduletag sync: :migrations

  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_112_154_921

  test "a stored toggle survives the rename" do
    MigrationRunner.down!(@version)

    Repo.query!(
      "UPDATE app_settings SET recaptcha_booking_enabled = true, recaptcha_signup_enabled = false WHERE id = 1"
    )

    MigrationRunner.up!(@version)

    assert toggles("captcha_booking_enabled", "captcha_signup_enabled") == [true, false]

    MigrationRunner.down!(@version)

    assert toggles("recaptcha_booking_enabled", "recaptcha_signup_enabled") == [true, false]
  end

  defp toggles(booking, signup) do
    %{rows: [row]} =
      Repo.query!("SELECT #{booking}, #{signup} FROM app_settings WHERE id = 1")

    row
  end
end
