defmodule Tymeslot.Workers.WebhookWorkerCircuitBreakerTest do
  @moduledoc """
  When failed webhook deliveries count towards the failure limit that
  switches a webhook off, and what a successful delivery or a plan change
  does to that count.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :webhooks

  use Oban.Testing, repo: Tymeslot.Repo
  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.WorkerTestHelpers

  alias Tymeslot.Test.ProcessAccessChecker
  alias Tymeslot.Webhooks.WebhookSchema
  alias Tymeslot.Workers.WebhookWorker

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      environment: :test
    )

    :ok
  end

  describe "perform/1 - circuit breaker" do
    test "records a retried failure as the last status without counting it" do
      meeting = insert(:meeting)
      webhook = insert(:webhook, failure_count: 0)

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %{status: 500, body: "Internal Server Error"}}
      end)

      assert {:error, {:http_error, 500}} =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })

      updated_webhook = Repo.get(WebhookSchema, webhook.id)
      assert updated_webhook.failure_count == 0
      assert updated_webhook.last_status == "failed: HTTP 500"
    end

    test "counts a delivery that fails on its last attempt" do
      meeting = insert(:meeting)
      webhook = insert(:webhook, failure_count: 0)

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %{status: 500, body: "Internal Server Error"}}
      end)

      assert {:error, {:http_error, 500}} =
               perform_job(
                 WebhookWorker,
                 %{
                   "webhook_id" => webhook.id,
                   "event_type" => "meeting.created",
                   "meeting_id" => meeting.id
                 },
                 attempt: 8
               )

      updated_webhook = Repo.get(WebhookSchema, webhook.id)
      assert updated_webhook.failure_count == 1
      assert updated_webhook.last_status == "failed: HTTP 500"
    end

    test "counts a transport error only on the last attempt" do
      meeting = insert(:meeting)
      webhook = insert(:webhook, failure_count: 0)

      args = %{
        "webhook_id" => webhook.id,
        "event_type" => "meeting.created",
        "meeting_id" => meeting.id
      }

      expect(Tymeslot.HTTPClientMock, :post, 2, fn _url, _body, _headers, _opts ->
        {:error, %Req.TransportError{reason: :econnrefused}}
      end)

      assert {:error, _reason} = perform_job(WebhookWorker, args, attempt: 1)
      assert Repo.get(WebhookSchema, webhook.id).failure_count == 0

      assert {:error, _reason} = perform_job(WebhookWorker, args, attempt: 8)
      assert Repo.get(WebhookSchema, webhook.id).failure_count == 1
    end

    test "resets failure count to zero on a successful delivery" do
      meeting = insert(:meeting)
      webhook = insert(:webhook, failure_count: 5)

      expect_http_success()

      assert :ok =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })

      updated_webhook = Repo.get(WebhookSchema, webhook.id)
      assert updated_webhook.failure_count == 0
      assert updated_webhook.last_status == "success"
    end

    test "automatically disables the webhook after 10 consecutive failed deliveries" do
      meeting = insert(:meeting)
      # Webhook already has 9 failed deliveries; this one fails on its last
      # attempt and is the 10th
      webhook = insert(:webhook, failure_count: 9)

      expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok, %{status: 500, body: "Persistent failure"}}
      end)

      assert {:error, {:http_error, 500}} =
               perform_job(
                 WebhookWorker,
                 %{
                   "webhook_id" => webhook.id,
                   "event_type" => "meeting.created",
                   "meeting_id" => meeting.id
                 },
                 attempt: 8
               )

      updated_webhook = Repo.get(WebhookSchema, webhook.id)
      assert updated_webhook.failure_count == 10
      refute updated_webhook.is_active
      assert updated_webhook.disabled_at
      assert updated_webhook.disabled_reason =~ "Too many consecutive failures"
    end

    test "discards the job when feature access is revoked between scheduling and execution" do
      meeting = insert(:meeting)
      webhook = insert(:webhook)

      # Simulate the user's plan being revoked after the job was scheduled
      with_scoped_config(:tymeslot, :feature_access_checker, ProcessAccessChecker)
      ProcessAccessChecker.answer({:error, :insufficient_plan})

      # HTTP client must not be called; the job should be discarded before reaching delivery
      expect(Tymeslot.HTTPClientMock, :post, 0, fn _url, _body, _headers, _opts ->
        flunk("HTTP client should not be called when access is revoked")
      end)

      assert {:discard, "Insufficient plan"} =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })

      # Like the chat channels, the webhook is left on, to resume with the plan.
      assert %{is_active: true, disabled_at: nil, disabled_reason: nil} =
               Repo.get!(WebhookSchema, webhook.id)
    end

    test "discards the job when automations are switched off for the instance" do
      meeting = insert(:meeting)
      webhook = insert(:webhook)

      with_scoped_config(:tymeslot, :feature_access_checker, ProcessAccessChecker)
      ProcessAccessChecker.answer({:error, :feature_disabled})

      expect(Tymeslot.HTTPClientMock, :post, 0, fn _url, _body, _headers, _opts -> :unused end)

      assert {:discard, "Automations are switched off"} =
               perform_job(WebhookWorker, %{
                 "webhook_id" => webhook.id,
                 "event_type" => "meeting.created",
                 "meeting_id" => meeting.id
               })

      assert Repo.get!(WebhookSchema, webhook.id).is_active
    end
  end
end
