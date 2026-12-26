defmodule Tymeslot.Slack.DisableReasonTest do
  use Tymeslot.DataCase, async: true

  @moduletag :slack
  @moduletag :automation

  import Tymeslot.Factory

  alias Tymeslot.Slack
  alias Tymeslot.Slack.DisableReason

  describe "kind/1" do
    test "reads the failure-limit text by its prefix, whatever error is appended" do
      assert DisableReason.kind("Too many consecutive failures: HTTP 503") == :failure_limit
      assert DisableReason.kind("Too many consecutive failures: timeout") == :failure_limit
    end

    test "reads each Slack error code the delivery worker stores" do
      assert DisableReason.kind("token_revoked") == :token_revoked
      assert DisableReason.kind("account_inactive") == :account_inactive
      assert DisableReason.kind("channel_not_found") == :channel_not_found
      assert DisableReason.kind("webhook_url_revoked") == :webhook_url_revoked
    end

    test "anything else is unknown" do
      assert DisableReason.kind("Too many failures") == :unknown
      assert DisableReason.kind("ratelimited") == :unknown
      assert DisableReason.kind(nil) == :unknown
    end
  end

  # The writer and the reader must agree: the reason `record_failure/2`
  # stores at the limit is read back as the failure limit, and keeps the
  # English text rows already hold.
  test "the reason record_failure/2 stores at the limit reads back as the failure limit" do
    integration = insert(:slack_integration, one_failure_from_switch_off())

    assert {:ok, disabled} = Slack.record_failure(integration, "HTTP 503")

    refute disabled.is_active
    assert disabled.disabled_reason == "Too many consecutive failures: HTTP 503"
    assert DisableReason.kind(disabled.disabled_reason) == :failure_limit
  end
end
