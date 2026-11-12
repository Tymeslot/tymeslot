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
end
