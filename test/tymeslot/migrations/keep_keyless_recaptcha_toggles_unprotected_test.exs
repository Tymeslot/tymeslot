defmodule Tymeslot.Migrations.KeepKeylessRecaptchaTogglesUnprotectedTest do
  @moduledoc """
  Value-correctness regression for
  `20261114064234_keep_keyless_recaptcha_toggles_unprotected`: a toggle saved
  before the provider setting existed, on an instance without reCAPTCHA keys,
  must leave bot protection off after the upgrade rather than switch ALTCHA on.
  """

  use Tymeslot.DataCase, async: false

  import Tymeslot.Test.RecaptchaKeys

  @moduletag :database
  @moduletag :security
  @moduletag :migrations
  @moduletag sync: [:migrations, :app_env, :system_env]

  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_114_064_234

  setup do
    old_captcha = Application.get_env(:tymeslot, :captcha, [])
    on_exit(fn -> Application.put_env(:tymeslot, :captcha, old_captcha) end)

    # config/test.exs names a provider; an upgraded instance names none.
    Application.put_env(:tymeslot, :captcha, Keyword.delete(old_captcha, :provider))
    delete_recaptcha_keys()
    :ok
  end

  test "a toggle on without reCAPTCHA keys stores provider none" do
    store(booking: true, signup: false, provider: nil)

    MigrationRunner.replay!(@version)

    assert stored_provider() == "none"
  end

  test "a signup toggle alone is enough" do
    store(booking: false, signup: true, provider: nil)

    MigrationRunner.replay!(@version)

    assert stored_provider() == "none"
  end

  test "with both reCAPTCHA keys set the provider stays unset, so reCAPTCHA keeps running" do
    put_recaptcha_keys()
    store(booking: true, signup: true, provider: nil)

    MigrationRunner.replay!(@version)

    assert stored_provider() == nil
  end

  test "a provider named in configuration leaves the row alone" do
    Application.put_env(:tymeslot, :captcha, provider: "altcha")
    store(booking: true, signup: false, provider: nil)

    MigrationRunner.replay!(@version)

    assert stored_provider() == nil
  end

  test "with every toggle off nothing is stored" do
    store(booking: false, signup: false, provider: nil)

    MigrationRunner.replay!(@version)

    assert stored_provider() == nil
  end

  test "a provider already saved is kept" do
    store(booking: true, signup: false, provider: "altcha")

    MigrationRunner.replay!(@version)

    assert stored_provider() == "altcha"
  end

  defp store(booking: booking, signup: signup, provider: provider) do
    Repo.query!(
      "UPDATE app_settings SET captcha_booking_enabled = $1, captcha_signup_enabled = $2, captcha_provider = $3 WHERE id = 1",
      [booking, signup, provider]
    )
  end

  defp stored_provider do
    %{rows: [[provider]]} = Repo.query!("SELECT captcha_provider FROM app_settings WHERE id = 1")
    provider
  end
end
