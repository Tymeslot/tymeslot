defmodule Tymeslot.Webhooks.ChannelChangedTest do
  @moduledoc """
  A webhook being connected or switched off is reported, with the reason when
  the failure limit did it.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :security

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Webhooks
  alias Tymeslot.Webhooks.WebhookSchema

  setup do
    with_scoped_config(:tymeslot, feature_access_checker: Tymeslot.Features.DefaultAccessChecker)
    :ok
  end

  defp create_webhook(user_id, attrs),
    do: Webhooks.create_webhook(user_id, attrs, recent_auth(user_id))

  describe "channel_changed telemetry" do
    setup do
      user = insert(:user)

      %{
        user: user,
        ref: TelemetryCapture.attach([[:tymeslot, :automation, :channel_changed]])
      }
    end

    defp new_webhook(user, attrs \\ %{}) do
      {:ok, webhook} =
        create_webhook(
          user.id,
          Map.merge(
            %{name: "Hook", url: "https://example.com/hook", events: ["meeting.created"]},
            attrs
          )
        )

      webhook
    end

    test "a new webhook is connected", %{user: user, ref: ref} do
      new_webhook(user)

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :webhook, change: :connected, reason: :none}}
    end

    test "a webhook that fails validation reports nothing", %{user: user, ref: ref} do
      assert {:error, _changeset} = create_webhook(user.id, %{name: "No URL"})

      refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
    end

    test "the owner switching it off and on again is disabled, then connected",
         %{user: user, ref: ref} do
      webhook = new_webhook(user)
      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, _, %{change: :connected}}

      assert {:ok, %{is_active: false}} = Webhooks.set_webhook_active(user.id, webhook.id, false)

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :webhook, change: :disabled, reason: :none}}

      assert {:ok, %{is_active: true}} = Webhooks.set_webhook_active(user.id, webhook.id, true)

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :webhook, change: :connected, reason: :none}}
    end

    test "asking for the state it is in already reports nothing", %{user: user, ref: ref} do
      webhook = new_webhook(user)
      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, _, %{change: :connected}}

      assert {:ok, %{is_active: true}} = Webhooks.set_webhook_active(user.id, webhook.id, true)

      refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
    end

    test "deleting a webhook is removed", %{user: user, ref: ref} do
      webhook = new_webhook(user)
      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, _, %{change: :connected}}

      assert {:ok, _deleted} = Webhooks.delete_webhook(user.id, webhook.id)

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :webhook, change: :removed, reason: :none}}
    end

    test "deleting a webhook that is not the user's reports nothing", %{user: user, ref: ref} do
      webhook = new_webhook(user)
      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, _, %{change: :connected}}

      assert {:error, :not_found} = Webhooks.delete_webhook(insert(:user).id, webhook.id)

      refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
    end

    test "two deliveries failing for good at the limit disable it once", %{user: user, ref: ref} do
      webhook = insert(:webhook, user: user, failure_count: WebhookSchema.max_failure_count() - 1)

      assert {:ok, %{is_active: false}} = Webhooks.record_delivery_failure(webhook, "HTTP 500")
      assert {:ok, %{is_active: false}} = Webhooks.record_delivery_failure(webhook, "HTTP 502")

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, _,
                       %{change: :disabled, reason: :failure_limit}}

      refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
    end

    test "reaching the failure limit disables it for that reason, once", %{user: user, ref: ref} do
      webhook = new_webhook(user)
      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, _, %{change: :connected}}

      Enum.reduce(1..WebhookSchema.max_failure_count(), webhook, fn _attempt, acc ->
        assert {:ok, updated} = Webhooks.record_delivery_failure(acc, "HTTP 500")
        updated
      end)

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :webhook, change: :disabled, reason: :failure_limit}}

      refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
    end
  end
end
