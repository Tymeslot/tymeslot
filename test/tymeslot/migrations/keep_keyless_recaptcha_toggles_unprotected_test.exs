defmodule Tymeslot.Migrations.KeepKeylessRecaptchaTogglesUnprotectedTest do
  @moduledoc """
  Value-correctness regression for
  `20261114064234_keep_keyless_recaptcha_toggles_unprotected`: a toggle saved
  before the provider setting existed, on an instance without reCAPTCHA keys,
  must leave bot protection off after the upgrade rather than switch ALTCHA on.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :database
  @moduletag :security
  @moduletag :migrations
  @moduletag sync: [:migrations, :app_env, :system_env]

  alias Tymeslot.Repo
  alias Tymeslot.Test.MigrationRunner

  @version 20_261_114_064_234

  # The migration reads the real environment, which a scoped override does
  # not reach.
  @key_vars ~w(RECAPTCHA_SITE_KEY RECAPTCHA_SECRET_KEY)

  setup do
    old_captcha = Application.get_env(:tymeslot, :captcha, [])
    on_exit(fn -> Application.put_env(:tymeslot, :captcha, old_captcha) end)

    # config/test.exs names a provider; an upgraded instance names none.
    Application.put_env(:tymeslot, :captcha, Keyword.delete(old_captcha, :provider))

    old_keys = Map.new(@key_vars, &{&1, System.get_env(&1)})
    on_exit(fn -> System.put_env(old_keys) end)
    set_recaptcha_keys(nil)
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
    set_recaptcha_keys("test_key")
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

  defp set_recaptcha_keys(value), do: System.put_env(Map.new(@key_vars, &{&1, value}))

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
