defmodule Tymeslot.Infrastructure.AdminAlertsTest do
  use ExUnit.Case, async: true

  @moduletag :infrastructure
  @moduletag :unit

  import Tymeslot.AdminAlertsCaptureHelpers
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.AppEnv
  alias Tymeslot.Infrastructure.AdminAlerts
  alias Tymeslot.Infrastructure.AdminAlerts.AlertTypes
  alias Tymeslot.Infrastructure.AdminAlerts.PIIScrubber
  alias Tymeslot.Test.LogCapture

  defmodule TestNotifier do
    @behaviour Tymeslot.Infrastructure.AdminAlerts

    @impl Tymeslot.Infrastructure.AdminAlerts
    def send_alert(type, metadata) do
      send(self(), {:alert_sent, type, metadata})
      :ok
    end
  end

  setup do
    with_scoped_config(:tymeslot, admin_alerts_impl: TestNotifier)
  end

  describe "report/2" do
    test "raises KeyError when :summary is missing" do
      assert_raise KeyError, fn ->
        AdminAlerts.report(:calendar_sync_error, context: %{meeting_id: 1})
      end
    end

    test "delegates to send_alert/2 with summary merged in" do
      AdminAlerts.report(:calendar_sync_error,
        summary: "Sync failed",
        context: %{meeting_id: 42}
      )

      assert_received {:alert_sent, :calendar_sync_error, metadata}
      assert metadata.summary == "Sync failed"
      assert metadata.meeting_id == 42
    end

    test "omits reason keys when :reason is nil" do
      AdminAlerts.report(:calendar_sync_error,
        summary: "Sync failed",
        reason: nil,
        context: %{meeting_id: 42}
      )

      assert_received {:alert_sent, :calendar_sync_error, metadata}
      refute Map.has_key?(metadata, :reason_code)
      refute Map.has_key?(metadata, :reason_message)
    end

    test "omits reason keys when :reason is not passed at all" do
      AdminAlerts.report(:calendar_sync_error, summary: "Sync failed")

      assert_received {:alert_sent, :calendar_sync_error, metadata}
      refute Map.has_key?(metadata, :reason_code)
      refute Map.has_key?(metadata, :reason_message)
    end

    test "merges normalised reason as flat reason_code/reason_message keys" do
      AdminAlerts.report(:calendar_sync_error,
        summary: "Sync failed",
        reason: {:api_error, "invalid_grant"}
      )

      assert_received {:alert_sent, :calendar_sync_error, metadata}
      assert metadata.reason_code == :api_error
      assert metadata.reason_message == "invalid_grant"
    end

    test "empty :context still dispatches with summary present" do
      AdminAlerts.report(:calendar_sync_error, summary: "Sync failed")

      assert_received {:alert_sent, :calendar_sync_error, %{summary: "Sync failed"}}
    end

    test "context keys that collide with summary lose to the explicit summary" do
      AdminAlerts.report(:calendar_sync_error,
        summary: "Explicit summary",
        context: %{summary: "should be overridden"}
      )

      assert_received {:alert_sent, :calendar_sync_error, %{summary: "Explicit summary"}}
    end
  end

  describe "report/2 headlines" do
    setup :capture_scoped_admin_alerts

    test ":dispute_created shows the Stripe dispute reason" do
      AdminAlerts.report(:dispute_created,
        summary: "New dispute created",
        reason: {:dispute_created, "fraudulent"},
        context: %{dispute_id: "dp_1"}
      )

      assert_receive {:send_alert, :dispute_created, metadata}
      message = AlertTypes.format_message(:dispute_created, metadata)
      assert message =~ "dp_1 (Reason: fraudulent)"
    end

    test ":calendar_sync_error shows the sync failure reason" do
      AdminAlerts.report(:calendar_sync_error,
        summary: "Calendar sync failed for meeting",
        reason: {:api_error, "invalid_grant"},
        context: %{owner_email: "owner@example.com"}
      )

      assert_receive {:send_alert, :calendar_sync_error, metadata}
      message = AlertTypes.format_message(:calendar_sync_error, PIIScrubber.scrub(metadata))
      assert message == "Calendar sync error for o***@example.com: invalid_grant"
    end
  end

  describe "send_alert/2 with an unregistered type" do
    # Nothing vets an unregistered type, so the warning must not hand the
    # JSON log encoder a raw term (a tuple does not encode) or an address.
    test "still sends, and logs the type formatted and masked" do
      LogCapture.attach(scope: :test)
      type = {:unregistered, "ops@example.com"}

      assert :ok = AdminAlerts.send_alert(type, %{})
      assert_received {:alert_sent, ^type, %{}}

      event = LogCapture.await_log("not registered in AlertTypes")
      alert_type = LogCapture.user_metadata(event).alert_type

      # `=~` raises on anything but a string.
      assert alert_type =~ "unregistered"
      refute alert_type =~ "ops@example.com"
    end
  end

  describe "check_config/0" do
    for {label, recipient} <- [nil: nil, malformed: "not-an-email"] do
      test "logs one error naming the fix when enabled with a #{label} recipient" do
        with_scoped_config(:tymeslot,
          admin_alerts_enabled: true,
          admin_alert_email: unquote(recipient)
        )

        assert [%{level: :error, msg: msg}] = check_config_events()
        assert LogCapture.message_text(msg) =~ "ADMIN_ALERT_EMAIL"
        assert LogCapture.message_text(msg) =~ "Admin alert recipient"
      end
    end

    test "logs nothing when alerts are disabled, even without a recipient" do
      with_scoped_config(:tymeslot, admin_alerts_enabled: false, admin_alert_email: nil)

      assert check_config_events() == []
    end

    test "logs nothing when enabled with a recipient that has no other job" do
      with_scoped_config(:tymeslot,
        admin_alerts_enabled: true,
        admin_alert_email: "ops@example.com",
        email: [from_email: "hello@example.com", contact_recipient: "support@example.com"]
      )

      assert check_config_events() == []
    end

    for {label, email, roles} <- [
          {"from address",
           [from_email: "hello@example.com", contact_recipient: "support@example.com"],
           ["email from address"]},
          {"contact recipient",
           [from_email: "noreply@example.com", contact_recipient: "hello@example.com"],
           ["contact recipient"]},
          {"from address and contact recipient",
           [from_email: "hello@example.com", contact_recipient: "hello@example.com"],
           ["email from address", "contact recipient"]}
        ] do
      test "warns when the recipient is also the #{label}" do
        with_scoped_config(:tymeslot,
          admin_alerts_enabled: true,
          admin_alert_email: " Hello@Example.com ",
          email: unquote(email)
        )

        assert [%{level: :warning, msg: msg}] = check_config_events()
        text = LogCapture.message_text(msg)
        assert text =~ "suppressing that address would also block the alert"
        assert text =~ "ADMIN_ALERT_EMAIL"
        for role <- unquote(roles), do: assert(text =~ role)
      end
    end

    test "does not warn about a shared recipient when alerts are disabled" do
      with_scoped_config(:tymeslot,
        admin_alerts_enabled: false,
        admin_alert_email: "hello@example.com",
        email: [from_email: "hello@example.com", contact_recipient: "hello@example.com"]
      )

      assert check_config_events() == []
    end
  end

  describe "the configured :admin_alerts_impl" do
    # The dispatcher has no fallback and rescues everything, so a config naming
    # a module that does not exist would compile and drop every alert.
    test "is a loaded module implementing send_alert/2" do
      assert {:ok, impl} = AppEnv.fetch_node_env(:tymeslot, :admin_alerts_impl)
      assert Code.ensure_loaded?(impl)
      assert function_exported?(impl, :send_alert, 2)
    end
  end

  defp check_config_events do
    LogCapture.with_capture([scope: :test], fn ->
      assert :ok = AdminAlerts.check_config()
      LogCapture.drain()
    end)
  end
end
