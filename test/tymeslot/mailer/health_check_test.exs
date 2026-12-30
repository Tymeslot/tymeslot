defmodule Tymeslot.Mailer.HealthCheckTest do
  use ExUnit.Case, async: true
  @moduletag :mailer

  import ExUnit.CaptureLog

  alias Tymeslot.Mailer.HealthCheck
  alias Tymeslot.Mailer.SMTPConfig
  alias Tymeslot.Test.FakeSmtpRelay
  alias Tymeslot.Test.LogCapture

  # `scope: :test` keeps another async test's events out of the assertions.
  setup do: LogCapture.attach(scope: :test)

  describe "validate_startup_config/1 for SMTP" do
    test "validates complete and valid SMTP configuration" do
      # Use empty list for cacerts in test (since :castore module may not be loaded)
      config = [
        adapter: Tymeslot.Mailer.SMTPAdapter,
        relay: "smtp.example.com",
        port: 587,
        username: "user@example.com",
        password: "secret123",
        ssl: false,
        tls: :always,
        tls_options: [
          versions: [:"tlsv1.2", :"tlsv1.3"],
          verify: :verify_peer,
          cacerts: [],
          server_name_indication: ~c"smtp.example.com",
          depth: 5
        ]
      ]

      # Structure validation passes, so the connection probe runs and fails in CI
      # (no real SMTP server). The failure's reason is the probe's, which a
      # structure error never reaches.
      assert rejection_reason(config) =~ "Cannot connect to smtp.example.com:587"
    end

    test "accepts a relay that needs no login" do
      relay = FakeSmtpRelay.start()

      config =
        [host: "localhost", port: 25]
        |> SMTPConfig.build()
        |> Keyword.put(:port, relay.port)

      capture_log(fn -> assert :ok = HealthCheck.validate_startup_config(config) end)

      # Structure validation used to demand credentials and stop before the
      # probe ever reached the relay.
      assert_receive {:smtp_relay, :ehlo}
    end

    test "logs error but returns :ok when SMTP host (relay) is missing" do
      config = [
        adapter: Tymeslot.Mailer.SMTPAdapter,
        relay: nil,
        port: 587,
        username: "user",
        password: "pass"
      ]

      assert rejection_reason(config) ==
               "SMTP host (relay) is required and cannot be empty"
    end

    test "logs error but returns :ok when SMTP host is empty string" do
      config = [
        adapter: Tymeslot.Mailer.SMTPAdapter,
        relay: "",
        port: 587,
        username: "user",
        password: "pass"
      ]

      assert rejection_reason(config) ==
               "SMTP host (relay) is required and cannot be empty"
    end

    test "logs error but returns :ok when SMTP username is missing" do
      config = [
        adapter: Tymeslot.Mailer.SMTPAdapter,
        relay: "smtp.example.com",
        port: 587,
        username: nil,
        password: "pass"
      ]

      assert rejection_reason(config) ==
               "SMTP username and password must both be set when authentication is used"
    end

    test "logs error but returns :ok when SMTP username is empty string" do
      config = [
        adapter: Tymeslot.Mailer.SMTPAdapter,
        relay: "smtp.example.com",
        port: 587,
        username: "",
        password: "pass"
      ]

      assert rejection_reason(config) ==
               "SMTP username and password must both be set when authentication is used"
    end

    test "logs error but returns :ok when SMTP password is missing" do
      config = [
        adapter: Tymeslot.Mailer.SMTPAdapter,
        relay: "smtp.example.com",
        port: 587,
        username: "user",
        password: nil
      ]

      assert rejection_reason(config) ==
               "SMTP username and password must both be set when authentication is used"
    end

    test "logs error but returns :ok when SMTP password is empty string" do
      config = [
        adapter: Tymeslot.Mailer.SMTPAdapter,
        relay: "smtp.example.com",
        port: 587,
        username: "user",
        password: ""
      ]

      assert rejection_reason(config) ==
               "SMTP username and password must both be set when authentication is used"
    end

    test "logs error but returns :ok when SMTP port is not an integer" do
      config = [
        adapter: Tymeslot.Mailer.SMTPAdapter,
        relay: "smtp.example.com",
        port: "not_an_int",
        username: "user",
        password: "pass"
      ]

      assert rejection_reason(config) ==
               "SMTP port must be an integer"
    end

    test "logs error but returns :ok when SMTP port is out of valid range (too low)" do
      config = [
        adapter: Tymeslot.Mailer.SMTPAdapter,
        relay: "smtp.example.com",
        port: 0,
        username: "user",
        password: "pass"
      ]

      assert rejection_reason(config) ==
               "SMTP port must be between 1-65535, got: 0"
    end

    test "logs error but returns :ok when SMTP port is out of valid range (too high)" do
      config = [
        adapter: Tymeslot.Mailer.SMTPAdapter,
        relay: "smtp.example.com",
        port: 99_999,
        username: "user",
        password: "pass"
      ]

      assert rejection_reason(config) ==
               "SMTP port must be between 1-65535, got: 99999"
    end
  end

  describe "validate_startup_config/1 for other adapters" do
    test "passes validation for Test adapter" do
      config = [adapter: Swoosh.Adapters.Test]
      dev_adapter_logs_at_info()

      log =
        capture_log([level: :info], fn ->
          assert :ok = HealthCheck.validate_startup_config(config)
        end)

      assert log =~ "development adapter; no validation needed"
    end

    test "passes validation for Local adapter" do
      config = [adapter: Swoosh.Adapters.Local]
      dev_adapter_logs_at_info()

      log =
        capture_log([level: :info], fn ->
          assert :ok = HealthCheck.validate_startup_config(config)
        end)

      assert log =~ "development adapter; no validation needed"
    end

    test "logs error but returns :ok when adapter is not configured" do
      config = [adapter: nil]

      log =
        capture_log([level: :error], fn ->
          assert :ok = HealthCheck.validate_startup_config(config)
        end)

      assert log =~ "Mailer adapter not configured"
    end

    test "warns but returns :ok for an adapter outside the registry" do
      config = [adapter: Swoosh.Adapters.Mandrill, api_key: "key"]

      log =
        capture_log([level: :warning], fn ->
          assert :ok = HealthCheck.validate_startup_config(config)
        end)

      assert log =~ "not in the provider registry"
    end
  end

  describe "validate_startup_config/1 for Postmark" do
    test "logs error but returns :ok when Postmark API key is missing" do
      config = [
        adapter: Swoosh.Adapters.Postmark,
        api_key: nil
      ]

      assert rejection_reason(config) ==
               "Postmark api_key is required (set POSTMARK_API_KEY)"
    end

    test "logs error but returns :ok when Postmark API key is empty string" do
      config = [
        adapter: Swoosh.Adapters.Postmark,
        api_key: ""
      ]

      assert rejection_reason(config) ==
               "Postmark api_key cannot be empty"
    end

    test "logs error but returns :ok when Postmark API key is whitespace only" do
      config = [
        adapter: Swoosh.Adapters.Postmark,
        api_key: "   "
      ]

      assert rejection_reason(config) ==
               "Postmark api_key cannot be empty"
    end

    test "logs error but returns :ok when Postmark API key is not a string" do
      config = [
        adapter: Swoosh.Adapters.Postmark,
        api_key: :not_a_string
      ]

      assert rejection_reason(config) ==
               "Postmark api_key must be a string, got: :not_a_string"
    end
  end

  describe "validate_startup_config/1 for the other API providers" do
    test "logs error but returns :ok when the SendGrid key is missing" do
      config = [
        adapter: Swoosh.Adapters.Sendgrid,
        api_key: nil
      ]

      assert rejection_reason(config) ==
               "SendGrid api_key is required (set SENDGRID_API_KEY)"
    end

    test "logs error but returns :ok when the SendGrid key is blank" do
      config = [
        adapter: Swoosh.Adapters.Sendgrid,
        api_key: "   "
      ]

      assert rejection_reason(config) ==
               "SendGrid api_key cannot be empty"
    end

    test "logs error but returns :ok when the Mailgun domain is missing" do
      config = [
        adapter: Swoosh.Adapters.Mailgun,
        api_key: "key",
        domain: nil
      ]

      assert rejection_reason(config) ==
               "Mailgun domain is required (set MAILGUN_DOMAIN)"
    end

    test "logs error but returns :ok when the AhaSend account id is missing" do
      config = [
        adapter: Swoosh.Adapters.AhaSend,
        api_key: "aha-sk-key",
        account_id: nil
      ]

      assert rejection_reason(config) ==
               "AhaSend account_id is required (set AHASEND_ACCOUNT_ID)"
    end

    test "logs error but returns :ok when a credential is not a string" do
      config = [
        adapter: Swoosh.Adapters.AhaSend,
        api_key: :not_a_string,
        account_id: "acct-1"
      ]

      assert rejection_reason(config) ==
               "AhaSend api_key must be a string, got: :not_a_string"
    end
  end

  describe "connection testing (structure validation only)" do
    # Note: Full connection tests would require real SMTP server or mocking
    # These tests only verify that the validation logic correctly identifies structure issues

    test "structure validation catches all required field issues" do
      # Missing all fields
      config = [
        adapter: Tymeslot.Mailer.SMTPAdapter,
        relay: nil,
        port: nil,
        username: nil,
        password: nil
      ]

      assert rejection_reason(config) ==
               "SMTP host (relay) is required and cannot be empty"
    end
  end

  # Runs a configuration the check must reject, and returns the reason it
  # logged. `capture_log` only keeps the expected error off the console.
  defp rejection_reason(config) do
    capture_log(fn -> assert :ok = HealthCheck.validate_startup_config(config) end)

    LogCapture.await_log("Mailer configuration validation failed").meta.reason
  end

  # The test env pins the primary level at :warning, where the dev-adapter line
  # is never emitted. Lowering only HealthCheck's own level keeps concurrent
  # async tests' output unchanged; nothing else calls validate_startup_config/1.
  defp dev_adapter_logs_at_info do
    Logger.put_module_level(HealthCheck, :info)
    on_exit(fn -> Logger.delete_module_level(HealthCheck) end)
  end
end
