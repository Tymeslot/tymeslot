defmodule Tymeslot.Security.CaptchaTest do
  use Tymeslot.DataCase, async: false

  import Mox

  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Security.Captcha
  alias Tymeslot.Test.AltchaHelpers

  @moduletag :security
  @moduletag :unit

  setup :set_mox_from_context
  setup :verify_on_exit!

  setup do
    old_captcha = Application.get_env(:tymeslot, :captcha, [])
    old_client = Application.get_env(:tymeslot, :http_client_module)
    old_site = System.get_env("RECAPTCHA_SITE_KEY")
    old_secret = System.get_env("RECAPTCHA_SECRET_KEY")

    on_exit(fn ->
      Application.put_env(:tymeslot, :captcha, old_captcha)

      if old_client,
        do: Application.put_env(:tymeslot, :http_client_module, old_client),
        else: Application.delete_env(:tymeslot, :http_client_module)

      restore_env("RECAPTCHA_SITE_KEY", old_site)
      restore_env("RECAPTCHA_SECRET_KEY", old_secret)
    end)

    :ok
  end

  defp configure(opts), do: Application.put_env(:tymeslot, :captcha, opts)

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)

  defp with_recaptcha_keys do
    Application.put_env(:tymeslot, :http_client_module, HTTPClientMock)
    System.put_env("RECAPTCHA_SITE_KEY", "site")
    System.put_env("RECAPTCHA_SECRET_KEY", "secret")
  end

  test "provider none: verify is :ok without reading any token" do
    configure(provider: "none", booking_enabled: true, signup_enabled: true)

    assert Captcha.provider() == :none
    refute Captcha.active?(:booking)
    assert :ok = Captcha.verify(:booking, %{}, %{})
  end

  describe "altcha" do
    setup do
      configure(provider: "altcha", booking_enabled: true, signup_enabled: false)
    end

    test "a solved payload passes once, then fails as a replay" do
      params = %{"altcha" => AltchaHelpers.solved_payload()}

      assert :ok = Captcha.verify(:booking, params, %{})
      assert {:error, :captcha_failed} = Captcha.verify(:booking, params, %{})
    end

    test "no payload is :captcha_unavailable" do
      assert {:error, :captcha_unavailable} = Captcha.verify(:booking, %{}, %{})
    end

    test "a tampered payload is :captcha_failed" do
      params = %{"altcha" => AltchaHelpers.payload_with(tamper_signature: true)}
      assert {:error, :captcha_failed} = Captcha.verify(:booking, params, %{})
    end

    test "toggle off means no check" do
      configure(provider: "altcha", booking_enabled: false, signup_enabled: false)

      assert :ok = Captcha.verify(:booking, %{"altcha" => ""}, %{})
    end

    test "field_name is altcha" do
      assert Captcha.field_name() == "altcha"
    end
  end

  describe "recaptcha" do
    setup do
      configure(provider: "recaptcha", booking_enabled: true, signup_enabled: false)
      with_recaptcha_keys()
    end

    test "delegates and maps the script-blocked marker" do
      expect(HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body: Jason.encode!(%{"success" => false, "error-codes" => ["invalid-input-response"]})
         }}
      end)

      assert {:error, :captcha_unavailable} =
               Captcha.verify(
                 :booking,
                 %{"g-recaptcha-response" => "RECAPTCHA_SCRIPT_BLOCKED"},
                 %{}
               )
    end

    test "a refused token is :captcha_failed" do
      expect(HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body: Jason.encode!(%{"success" => false, "error-codes" => ["invalid-input-response"]})
         }}
      end)

      assert {:error, :captcha_failed} =
               Captcha.verify(:booking, %{"g-recaptcha-response" => "forged"}, %{})
    end

    test "a missing token is :captcha_unavailable" do
      assert {:error, :captcha_unavailable} = Captcha.verify(:booking, %{}, %{})
    end

    test "field_name is the reCAPTCHA field" do
      assert Captcha.field_name() == "g-recaptcha-response"
    end
  end

  describe ":contact form" do
    test "altcha with only the signup toggle on and no payload is unavailable" do
      configure(provider: "altcha", signup_enabled: true, booking_enabled: false)

      assert {:error, :captcha_unavailable} = Captcha.verify(:contact, %{}, %{})
    end

    test "recaptcha with a refused token is :captcha_failed" do
      configure(provider: "recaptcha", signup_enabled: true, booking_enabled: false)
      with_recaptcha_keys()

      expect(HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body: Jason.encode!(%{"success" => false, "error-codes" => ["invalid-input-response"]})
         }}
      end)

      assert {:error, :captcha_failed} =
               Captcha.verify(:contact, %{"g-recaptcha-response" => "forged"}, %{})
    end

    test "recaptcha with toggles on but no keys is :ok" do
      configure(provider: "recaptcha", signup_enabled: true, booking_enabled: true)
      System.delete_env("RECAPTCHA_SITE_KEY")
      System.delete_env("RECAPTCHA_SECRET_KEY")

      assert :ok = Captcha.verify(:contact, %{}, %{})
    end
  end

  describe "active?/1" do
    test "active?(:contact) follows either toggle" do
      configure(provider: "altcha", signup_enabled: true, booking_enabled: false)
      assert Captcha.active?(:contact)

      configure(provider: "altcha", signup_enabled: false, booking_enabled: false)
      refute Captcha.active?(:contact)

      configure(provider: "none", signup_enabled: true, booking_enabled: true)
      refute Captcha.active?(:contact)
    end

    test "recaptcha needs both keys as well as the toggle" do
      configure(provider: "recaptcha", signup_enabled: true, booking_enabled: false)
      System.delete_env("RECAPTCHA_SITE_KEY")
      System.delete_env("RECAPTCHA_SECRET_KEY")
      refute Captcha.active?(:signup)

      with_recaptcha_keys()
      assert Captcha.active?(:signup)
      refute Captcha.active?(:booking)
    end

    test "loads_google? is false under altcha even with keys present" do
      configure(provider: "altcha", signup_enabled: true, booking_enabled: true)
      with_recaptcha_keys()

      refute Captcha.loads_google?()
      assert Captcha.any_active?()
    end

    test "loads_google? is true under recaptcha with a toggle and keys" do
      configure(provider: "recaptcha", signup_enabled: false, booking_enabled: true)
      with_recaptcha_keys()

      assert Captcha.loads_google?()
    end
  end
end
