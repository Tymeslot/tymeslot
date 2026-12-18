defmodule Tymeslot.CaptchaTest do
  use Tymeslot.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox
  import Tymeslot.Test.RecaptchaKeys

  alias Tymeslot.Captcha
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Test.AltchaHelpers
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Test.TelemetryCapture

  @moduletag :security
  @moduletag :unit
  @moduletag sync: [:app_env, :logger]

  setup :set_mox_from_context
  setup :verify_on_exit!

  setup do
    old_captcha = Application.get_env(:tymeslot, :captcha, [])
    old_client = Application.get_env(:tymeslot, :http_client_module)

    on_exit(fn ->
      Application.put_env(:tymeslot, :captcha, old_captcha)

      if old_client,
        do: Application.put_env(:tymeslot, :http_client_module, old_client),
        else: Application.delete_env(:tymeslot, :http_client_module)
    end)

    :ok
  end

  defp configure(opts), do: Application.put_env(:tymeslot, :captcha, opts)

  defp with_recaptcha_keys do
    Application.put_env(:tymeslot, :http_client_module, HTTPClientMock)
    put_recaptcha_keys("site", "secret")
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

    test "the widget's unreachable marker is :captcha_failed, so the visitor is asked to retry" do
      params = %{"altcha" => "ALTCHA_CHALLENGE_UNREACHABLE"}
      assert {:error, :captcha_failed} = Captcha.verify(:booking, params, %{})
    end

    # An instance on a secure address meets the marker only where the page
    # around the form is not secure, typically an embed in a plain-HTTP
    # website: nothing for the operator to fix, so it is not a warning.
    test "the widget's insecure-context marker is :captcha_insecure_context, logged as info" do
      # The suite logs from :warning up; this test reads an :info event.
      LogCapture.attach(logger_level: :info)
      params = %{"altcha" => "ALTCHA_INSECURE_CONTEXT"}

      assert {:error, :captcha_insecure_context} =
               Captcha.verify(:booking, params, %{ip_address: "203.0.113.9"})

      event = LogCapture.await_log("Security event")
      assert event.level == :info
      assert event.meta[:event_type] == "captcha_insecure_context"
      assert event.meta[:reason] == :insecure_context
    end

    test "the marker on an instance served over plain HTTP is a warning: it is misconfigured" do
      serve_from("http://bookings.example.test")
      LogCapture.attach()

      assert {:error, :captcha_insecure_context} =
               Captcha.verify(:booking, %{"altcha" => "ALTCHA_INSECURE_CONTEXT"}, %{})

      event = LogCapture.await_log("Security event")
      assert event.level == :warning
      assert event.meta[:event_type] == "captcha_insecure_context"
    end

    # A full server is the operator's problem, not a failed check: a warning
    # of its own, and never logged or counted as a failed check.
    test "every verification slot taken is :captcha_failed, logged as a captcha_busy warning" do
      LogCapture.attach()
      ref = TelemetryCapture.attach([[:tymeslot, :captcha, :verified]])
      params = %{"altcha" => AltchaHelpers.solved_payload()}
      blockers = AltchaHelpers.take_every_verification_slot()

      try do
        assert {:error, :captcha_failed} =
                 Captcha.verify(:booking, params, %{ip_address: "203.0.113.9"})
      after
        AltchaHelpers.release_verification_slots(blockers)
      end

      event = LogCapture.await_log("Security event")
      assert event.level == :warning
      assert event.meta[:event_type] == "captcha_busy"
      assert event.meta[:reason] == :busy
      refute Enum.any?(LogCapture.drain(), &(&1.meta[:event_type] == "captcha_failed"))

      assert_received {[:tymeslot, :captcha, :verified], ^ref, %{count: 1}, %{result: :busy}}

      # Left unspent, so the same payload verifies once a slot is free.
      assert :ok = Captcha.verify(:booking, params, %{})
    end

    test "a tampered payload is :captcha_failed" do
      params = %{"altcha" => AltchaHelpers.payload_with(tamper_signature: true)}
      assert {:error, :captcha_failed} = Captcha.verify(:booking, params, %{})
    end

    test "toggle off means no check" do
      configure(provider: "altcha", booking_enabled: false, signup_enabled: false)

      assert :ok = Captcha.verify(:booking, %{"altcha" => ""}, %{})
    end
  end

  describe "altcha_payload?/1" do
    test "a submitted payload counts, solved or not" do
      assert Captcha.altcha_payload?(%{"altcha" => AltchaHelpers.solved_payload()})
      assert Captcha.altcha_payload?(%{"altcha" => "garbage"})
    end

    test "nothing, or the hook's marker in place of a payload, does not" do
      refute Captcha.altcha_payload?(%{})
      refute Captcha.altcha_payload?(%{"altcha" => ""})
      refute Captcha.altcha_payload?(%{"altcha" => "ALTCHA_CHALLENGE_UNREACHABLE"})
      refute Captcha.altcha_payload?(%{"altcha" => "ALTCHA_INSECURE_CONTEXT"})
      refute Captcha.altcha_payload?(%{"altcha" => %{"crafted" => "map"}})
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
      delete_recaptcha_keys()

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
      delete_recaptcha_keys()
      refute Captcha.active?(:signup)

      with_recaptcha_keys()
      assert Captcha.active?(:signup)
      refute Captcha.active?(:booking)
    end

    test "a provider atom from a deployment's config is read like its string" do
      configure(provider: :altcha, signup_enabled: false, booking_enabled: true)

      assert Captcha.provider() == :altcha
      assert Captcha.active?(:booking)
    end

    test "an unrecognised provider is read as the computed default, never as none" do
      configure(provider: "altcah", signup_enabled: false, booking_enabled: true)
      with_recaptcha_keys()

      assert Captcha.provider() == :recaptcha
      assert Captcha.active?(:booking)
    end

    test "loads_google? is false under altcha even with keys present" do
      configure(provider: "altcha", signup_enabled: true, booking_enabled: true)
      with_recaptcha_keys()

      refute Captcha.loads_google?()
    end

    test "loads_google? is true under recaptcha with a toggle and keys" do
      configure(provider: "recaptcha", signup_enabled: false, booking_enabled: true)
      with_recaptcha_keys()

      assert Captcha.loads_google?()
    end

    test "under recaptcha with keys, each toggle alone makes a check active" do
      with_recaptcha_keys()

      configure(provider: "recaptcha", signup_enabled: false, booking_enabled: false)
      refute Captcha.active?(:booking) or Captcha.active?(:signup)
      refute Captcha.loads_google?()

      configure(provider: "recaptcha", signup_enabled: false, booking_enabled: true)
      assert {Captcha.active?(:booking), Captcha.active?(:signup)} == {true, false}

      configure(provider: "recaptcha", signup_enabled: true, booking_enabled: false)
      assert {Captcha.active?(:booking), Captcha.active?(:signup)} == {false, true}
    end
  end

  describe "the per-form toggles" do
    test "read the provider-neutral :captcha config, off when unset" do
      configure(provider: "altcha", signup_enabled: true)

      assert Captcha.signup_enabled?()
      refute Captcha.booking_enabled?()
    end

    test "a toggle off skips reCAPTCHA verification without asking Google" do
      configure(provider: "recaptcha", signup_enabled: false, booking_enabled: false)
      with_recaptcha_keys()
      expect(HTTPClientMock, :post, 0, fn _url, _body, _headers, _opts -> :unused end)

      assert :ok = Captcha.verify(:booking, %{"g-recaptcha-response" => "forged"}, %{})
      assert :ok = Captcha.verify(:signup, %{}, %{})
    end
  end

  describe "upgrading with a check on and no reCAPTCHA keys" do
    setup do
      delete_recaptcha_keys()

      # As config/runtime.exs reads either name: the toggle is on, and no
      # provider is configured, so the computed default decides.
      configure(booking_enabled: true)
    end

    test "the deprecated RECAPTCHA_BOOKING_ENABLED keeps the booking form unprotected" do
      put_booking_toggle_var("RECAPTCHA_BOOKING_ENABLED")

      assert Captcha.provider() == :none
      refute Captcha.active?(:booking)
      assert :ok = Captcha.verify(:booking, %{}, %{})
    end

    test "the deprecated variable logs a boot warning saying how to opt in" do
      put_booking_toggle_var("RECAPTCHA_BOOKING_ENABLED")

      log = capture_log(fn -> Captcha.warn_if_legacy_toggle_keeps_protection_off() end)

      assert log =~ "Bot protection stays off"
      assert log =~ "CAPTCHA_PROVIDER=altcha"
    end

    test "CAPTCHA_BOOKING_ENABLED on a fresh instance gets ALTCHA, with no warning" do
      put_booking_toggle_var("CAPTCHA_BOOKING_ENABLED")

      assert Captcha.provider() == :altcha
      assert Captcha.active?(:booking)
      assert {:error, :captcha_unavailable} = Captcha.verify(:booking, %{}, %{})

      assert capture_log(fn -> Captcha.warn_if_legacy_toggle_keeps_protection_off() end) == ""
    end

    test "a provider saved on the admin page outranks the computed none" do
      put_booking_toggle_var("RECAPTCHA_BOOKING_ENABLED")
      configure(booking_enabled: true, provider: "altcha")

      assert Captcha.active?(:booking)
      assert capture_log(fn -> Captcha.warn_if_legacy_toggle_keeps_protection_off() end) == ""
    end
  end

  # `Endpoint.url/0` reads the URL the endpoint warmed up into
  # `:persistent_term`: swapping it changes the public address every caller
  # sees until the test exits.
  defp serve_from(url) do
    key = {Phoenix.Endpoint, TymeslotWeb.Endpoint}
    original = :persistent_term.get(key)
    :persistent_term.put(key, %{original | url: url, struct_url: URI.parse(url)})
    on_exit(fn -> :persistent_term.put(key, original) end)
  end
end
