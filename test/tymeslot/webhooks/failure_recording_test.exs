defmodule Tymeslot.Webhooks.FailureRecordingTest do
  @moduledoc """
  How a failed webhook delivery is recorded: a delivery that ended in failure
  counts towards the failure limit and switches the webhook off at it, while
  an attempt that will be retried only shows as the last status.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :webhooks

  import Tymeslot.Factory

  alias Tymeslot.Webhooks
  alias Tymeslot.Webhooks.WebhookSchema

  describe "record_delivery_failure/2" do
    test "increments failure_count by 1" do
      user = insert(:user)
      webhook = insert(:webhook, user: user, failure_count: 0)

      assert {:ok, updated} = Webhooks.record_delivery_failure(webhook, "timeout")
      assert updated.failure_count == 1
    end

    test "auto-disables webhook on the 10th failure" do
      user = insert(:user)
      webhook = insert(:webhook, user: user, failure_count: 9)

      assert {:ok, updated} = Webhooks.record_delivery_failure(webhook, "timeout")
      assert updated.is_active == false
      assert %DateTime{} = updated.disabled_at
      assert updated.disabled_reason == "Too many consecutive failures: timeout"
    end

    test "returns {:error, :not_found} for non-existent webhook" do
      fake_webhook = %WebhookSchema{id: -1}

      assert {:error, :not_found} = Webhooks.record_delivery_failure(fake_webhook, "timeout")
    end
  end

  describe "record_failed_attempt/2" do
    test "records the reason as the last status without counting it" do
      webhook = insert(:webhook, failure_count: 9)

      assert {:ok, updated} = Webhooks.record_failed_attempt(webhook, "HTTP 503")
      assert updated.last_status == "failed: HTTP 503"
      assert updated.failure_count == 9
      assert updated.is_active
    end

    test "returns {:error, :not_found} for non-existent webhook" do
      fake_webhook = %WebhookSchema{id: -1}

      assert {:error, :not_found} = Webhooks.record_failed_attempt(fake_webhook, "HTTP 503")
    end
  end
end
