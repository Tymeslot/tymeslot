defmodule TymeslotWeb.Dev.CaptchaControllerTest do
  @moduledoc """
  The dev route that switches the bot-protection provider for browser test
  runs.

  `GET /dev/captcha` is compiled in only when `config :tymeslot, :dev_routes`
  is true, which only `config/dev.exs` sets, so it is unreachable through the
  router here. The tests call the controller as a plug instead, which runs
  the action exactly as the route would, bar the pipeline (`:accepts` and the
  loopback-only plug).
  """
  use TymeslotWeb.ConnCase, async: false

  import Tymeslot.AppSettingsEnvHelpers

  alias Tymeslot.AppSettings
  alias TymeslotWeb.Dev.CaptchaController
  alias TymeslotWeb.Router

  @moduletag :security
  @moduletag :dev_support
  @moduletag :controllers

  setup :restore_app_settings_env

  setup do
    old_captcha = Application.get_env(:tymeslot, :captcha, [])
    on_exit(fn -> Application.put_env(:tymeslot, :captcha, old_captcha) end)
    :ok
  end

  defp request(params) do
    :get
    |> build_conn("/dev/captcha", params)
    |> CaptchaController.call(:update)
  end

  test "dev captcha route switches the provider" do
    assert AppSettings.get(:captcha_provider) == "none"

    conn = request(%{"provider" => "altcha", "booking" => "on"})

    assert json_response(conn, 200) == %{
             "provider" => "altcha",
             "booking" => "on",
             "signup" => "off",
             "source" => %{"provider" => "db", "booking" => "db", "signup" => "config"}
           }

    assert AppSettings.get(:captcha_provider) == "altcha"
    assert AppSettings.get(:captcha_booking_enabled) == true
  end

  test "with no parameters it reports the values and changes nothing" do
    {:ok, _settings} = AppSettings.update(%{captcha_provider: "recaptcha"})

    assert %{
             "provider" => "recaptcha",
             "booking" => "off",
             "source" => %{"provider" => "db", "booking" => "config"}
           } = json_response(request(%{}), 200)

    assert AppSettings.get!().captcha_provider == "recaptcha"
  end

  test "a pinned provider answers 409" do
    pin_setting(:captcha_provider, "CAPTCHA_PROVIDER")

    conn = request(%{"provider" => "altcha"})

    assert json_response(conn, 409) == %{
             "error" => "pinned",
             "setting" => "captcha_provider",
             "env_var" => "CAPTCHA_PROVIDER"
           }

    assert AppSettings.get(:captcha_provider) == "none"
  end

  test "default clears a stored value, so the config value applies again" do
    {:ok, _settings} = AppSettings.update(%{captcha_provider: "altcha"})

    conn = request(%{"provider" => "default"})

    assert %{"provider" => "none", "source" => %{"provider" => "config"}} =
             json_response(conn, 200)

    assert AppSettings.get!().captcha_provider == nil
  end

  test "the route is compiled only under dev_routes, which test config leaves off" do
    refute Application.get_env(:tymeslot, :dev_routes, false)

    refute Enum.any?(
             Router.__routes__(),
             &String.starts_with?(&1.path, "/dev/captcha")
           )
  end

  test "a pinned setting asked for the value it already has is no conflict" do
    pin_setting(:captcha_booking_enabled, "CAPTCHA_BOOKING_ENABLED")

    conn = request(%{"provider" => "altcha", "booking" => "off"})

    assert %{"provider" => "altcha", "booking" => "off"} = json_response(conn, 200)
    assert AppSettings.get(:captcha_provider) == "altcha"
  end

  test "a value outside the list answers 400 and changes nothing" do
    conn = request(%{"provider" => "hcaptcha"})

    assert json_response(conn, 400) == %{
             "error" => "provider must be one of none, recaptcha, altcha, default"
           }

    assert AppSettings.get(:captcha_provider) == "none"
  end

  test "an unknown parameter answers 400 and changes nothing" do
    conn = request(%{"provider" => "altcha", "difficulty" => "high"})

    assert %{"error" => "unknown parameter \"difficulty\"" <> _known} =
             json_response(conn, 400)

    assert AppSettings.get(:captcha_provider) == "none"
  end
end
