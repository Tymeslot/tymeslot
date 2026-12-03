defmodule Tymeslot.Security.Captcha.ProviderDefaultTest do
  use ExUnit.Case, async: true

  @moduletag :security

  alias Tymeslot.Security.Captcha.ProviderDefault

  test "with both reCAPTCHA keys present the default is recaptcha" do
    env = %{"RECAPTCHA_SITE_KEY" => "k", "RECAPTCHA_SECRET_KEY" => "s"}

    assert ProviderDefault.compute(env) == "recaptcha"
    assert ProviderDefault.reason(env) == :recaptcha_keys_present
  end

  test "with one key missing or blank the default is altcha" do
    for env <- [
          %{"RECAPTCHA_SITE_KEY" => "k"},
          %{"RECAPTCHA_SECRET_KEY" => "s"},
          %{"RECAPTCHA_SITE_KEY" => "  ", "RECAPTCHA_SECRET_KEY" => "s"}
        ] do
      assert ProviderDefault.compute(env) == "altcha"
      assert ProviderDefault.reason(env) == :no_recaptcha_keys
    end
  end

  test "an empty environment defaults to altcha" do
    assert ProviderDefault.compute(%{}) == "altcha"
  end

  describe "a check turned on without reCAPTCHA keys" do
    test "through a deprecated RECAPTCHA_*_ENABLED variable, the default is none" do
      for var <- ["RECAPTCHA_BOOKING_ENABLED", "RECAPTCHA_SIGNUP_ENABLED"] do
        env = %{var => "true"}

        assert ProviderDefault.compute(env) == "none"
        assert ProviderDefault.reason(env) == :legacy_toggle_without_keys
      end
    end

    test "through the CAPTCHA_*_ENABLED name, the default is altcha" do
      for var <- ["CAPTCHA_BOOKING_ENABLED", "CAPTCHA_SIGNUP_ENABLED"] do
        assert ProviderDefault.compute(%{var => "true"}) == "altcha"
      end
    end

    test "a deprecated variable its replacement overrides does not count" do
      env = %{"RECAPTCHA_BOOKING_ENABLED" => "true", "CAPTCHA_BOOKING_ENABLED" => "true"}

      assert ProviderDefault.compute(env) == "altcha"
    end

    test "a deprecated variable that does not read true does not count" do
      for value <- ["false", "1", "TRUE"] do
        assert ProviderDefault.compute(%{"RECAPTCHA_BOOKING_ENABLED" => value}) == "altcha"
      end
    end

    test "with both keys present reCAPTCHA wins" do
      env = %{
        "RECAPTCHA_BOOKING_ENABLED" => "true",
        "RECAPTCHA_SITE_KEY" => "k",
        "RECAPTCHA_SECRET_KEY" => "s"
      }

      assert ProviderDefault.compute(env) == "recaptcha"
    end
  end
end
