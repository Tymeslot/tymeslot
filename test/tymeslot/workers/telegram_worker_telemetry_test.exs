defmodule Tymeslot.Workers.TelegramWorkerTelemetryTest do
  @moduledoc """
  What a Telegram delivery job reports: how each run ended, and the channel
  being switched off when the job is what disabled it.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :telegram

  use Oban.Testing, repo: Tymeslot.Repo
  import Mox
  import Tymeslot.AdminAlertsCaptureHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.WorkerTestHelpers

  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.Workers.TelegramWorker

  setup :verify_on_exit!
  setup :capture_scoped_admin_alerts

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      telegram_notifications_allowed: true,
      telegram_shared_bot: false,
      environment: :test
    )

    :ok
  end

  describe "perform/1 - telemetry" do
    setup do
      user = insert(:user)

      %{
        user: user,
        meeting: insert(:meeting, organizer_user_id: user.id),
        ref:
          TelemetryCapture.attach([
            [:tymeslot, :automation, :delivery],
            [:tymeslot, :automation, :channel_changed]
          ])
      }
    end

    defp deliver(integration, meeting, opts \\ []) do
      perform_job(
        TelegramWorker,
        %{
          "integration_id" => integration.id,
          "event_type" => "meeting.rescheduled",
          "meeting_id" => meeting.id
        },
        opts
      )
    end

    test "a delivered message is counted by channel and event",
         %{user: user, meeting: meeting, ref: ref} do
      integration = insert(:telegram_integration, user: user)
      expect_http_success()

      assert :ok = deliver(integration, meeting)

      assert_received {[:tymeslot, :automation, :delivery], ^ref, %{count: 1},
                       %{
                         channel: :telegram,
                         event_type: "meeting.rescheduled",
                         result: :delivered
                       }}

      refute_received {[:tymeslot, :automation, :channel_changed], ^ref, _, _}
    end

    test "a server error with attempts left is a retry",
         %{user: user, meeting: meeting, ref: ref} do
      integration = insert(:telegram_integration, user: user)

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %{status: 500, body: "Internal Server Error"}}
      end)

      assert {:error, {:http_error, 500}} = deliver(integration, meeting)

      assert_received {[:tymeslot, :automation, :delivery], ^ref, %{count: 1},
                       %{channel: :telegram, result: :retrying}}
    end

    test "a rate limit is a retry", %{user: user, meeting: meeting, ref: ref} do
      integration = insert(:telegram_integration, user: user)

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok,
         %{
           status: 429,
           body:
             ~s({"ok":false,"description":"Too Many Requests","parameters":{"retry_after":10}})
         }}
      end)

      assert {:snooze, 10} = deliver(integration, meeting)

      assert_received {[:tymeslot, :automation, :delivery], ^ref, %{count: 1},
                       %{channel: :telegram, result: :retrying}}
    end

    test "a blocked bot is discarded and disables the channel",
         %{user: user, meeting: meeting, ref: ref} do
      integration = insert(:telegram_integration, user: user)

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok,
         %{
           status: 403,
           body: ~s({"ok":false,"description":"Forbidden: bot was blocked by the user"})
         }}
      end)

      assert {:discard, "Bot blocked"} = deliver(integration, meeting)

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :telegram, change: :disabled, reason: :bot_blocked}}

      assert_received {[:tymeslot, :automation, :delivery], ^ref, %{count: 1},
                       %{channel: :telegram, result: :discarded}}
    end

    test "the failure that reaches the limit on the last attempt disables the channel",
         %{user: user, meeting: meeting, ref: ref} do
      integration = insert(:telegram_integration, [user: user] ++ one_failure_from_switch_off())

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %{status: 500, body: "Internal Server Error"}}
      end)

      assert {:error, {:http_error, 500}} = deliver(integration, meeting, attempt: 5)

      assert_received {[:tymeslot, :automation, :channel_changed], ^ref, %{count: 1},
                       %{channel: :telegram, change: :disabled, reason: :failure_limit}}

      assert_received {[:tymeslot, :automation, :delivery], ^ref, %{count: 1},
                       %{channel: :telegram, result: :discarded}}
    end
  end
end
