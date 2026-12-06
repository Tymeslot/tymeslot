defmodule Tymeslot.Config.RuntimeCaptchaConfigTest do
  @moduledoc """
  Pins how `config/runtime.exs` turns the bot-protection environment
  variables into the `:captcha` application config, by evaluating the file
  under a controlled environment.

  The process environment is replaced wholesale for each read, so whatever
  the developer's shell exports cannot change the outcome, and restored
  straight afterwards. That is why the module is `async: false`.
  """

  use ExUnit.Case, async: false

  @moduletag :security
  @moduletag sync: :system_env

  import ExUnit.CaptureLog

  alias Config.Reader

  @runtime_exs Path.expand("../../../config/runtime.exs", __DIR__)

  # Every variable the bot-protection block reads, set but blank (which the
  # block treats as unset), so a dotenv file, which fills only unset keys,
  # cannot decide the outcome.
  @blank_env Map.new(
               ~w(CAPTCHA_SIGNUP_ENABLED CAPTCHA_BOOKING_ENABLED RECAPTCHA_SIGNUP_ENABLED
                  RECAPTCHA_BOOKING_ENABLED CAPTCHA_PROVIDER ALTCHA_DIFFICULTY),
               &{&1, ""}
             )

  # A backstop: each read restores the environment itself, but a crash
  # between the swap and that restore must not leak into later modules.
  setup do
    original = System.get_env()
    on_exit(fn -> replace_env(original) end)
  end

  describe "the signup and booking toggles" do
    test "are off when no variable is set" do
      captcha = captcha_config(%{})

      assert captcha[:signup_enabled] == false
      assert captcha[:booking_enabled] == false
    end

    test "follow CAPTCHA_SIGNUP_ENABLED and CAPTCHA_BOOKING_ENABLED" do
      captcha =
        captcha_config(%{"CAPTCHA_SIGNUP_ENABLED" => "true", "CAPTCHA_BOOKING_ENABLED" => "true"})

      assert captcha[:signup_enabled] == true
      assert captcha[:booking_enabled] == true
    end

    test "fall back to the deprecated RECAPTCHA_*_ENABLED names" do
      captcha =
        captcha_config(%{
          "RECAPTCHA_SIGNUP_ENABLED" => "true",
          "RECAPTCHA_BOOKING_ENABLED" => "true"
        })

      assert captcha[:signup_enabled] == true
      assert captcha[:booking_enabled] == true
    end

    test "take the new name over the deprecated one, in both directions" do
      captcha =
        captcha_config(%{
          "CAPTCHA_SIGNUP_ENABLED" => "false",
          "RECAPTCHA_SIGNUP_ENABLED" => "true",
          "CAPTCHA_BOOKING_ENABLED" => "true",
          "RECAPTCHA_BOOKING_ENABLED" => "false"
        })

      assert captcha[:signup_enabled] == false
      assert captcha[:booking_enabled] == true
    end

    test "fall back to the deprecated name when the new one is blank" do
      captcha =
        captcha_config(%{
          "CAPTCHA_SIGNUP_ENABLED" => "   ",
          "RECAPTCHA_SIGNUP_ENABLED" => "true",
          "CAPTCHA_BOOKING_ENABLED" => "",
          "RECAPTCHA_BOOKING_ENABLED" => "true"
        })

      assert captcha[:signup_enabled] == true
      assert captcha[:booking_enabled] == true
    end

    test "read anything but \"true\" as off" do
      captcha =
        captcha_config(%{"CAPTCHA_SIGNUP_ENABLED" => "1", "CAPTCHA_BOOKING_ENABLED" => "yes"})

      assert captcha[:signup_enabled] == false
      assert captcha[:booking_enabled] == false
    end
  end

  describe "the provider and ALTCHA difficulty" do
    test "are left out when their variables are unset or blank" do
      captcha = captcha_config(%{})

      refute Keyword.has_key?(captcha, :provider)
      refute Keyword.has_key?(captcha, :altcha_difficulty)
    end

    test "are applied, trimmed" do
      captcha =
        captcha_config(%{"CAPTCHA_PROVIDER" => "  altcha ", "ALTCHA_DIFFICULTY" => " high\n"})

      assert captcha[:provider] == "altcha"
      assert captcha[:altcha_difficulty] == "high"
    end

    test "are left out when the value is not a recognised choice" do
      captcha =
        captcha_config(%{"CAPTCHA_PROVIDER" => "hcaptcha", "ALTCHA_DIFFICULTY" => "extreme"})

      refute Keyword.has_key?(captcha, :provider)
      refute Keyword.has_key?(captcha, :altcha_difficulty)
    end
  end

  defp captcha_config(extra_env) do
    original = System.get_env()

    replace_env(
      original
      |> Map.take(~w(PATH HOME))
      |> Map.merge(@blank_env)
      |> Map.merge(extra_env)
    )

    try do
      {config, _log} = with_log(fn -> Reader.read!(@runtime_exs, env: :dev) end)
      config[:tymeslot][:captcha] || []
    after
      replace_env(original)
    end
  end

  defp replace_env(env) do
    System.get_env() |> Map.keys() |> Enum.each(&System.delete_env/1)
    System.put_env(env)
  end
end
