defmodule Tymeslot.Workers.SlackWorkerWebhookUrlTest do
  @moduledoc """
  `SlackWorker` posting to an Incoming Webhook URL, where Slack answers with
  a status and a word rather than the API's JSON.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :slack

  use Oban.Testing, repo: Tymeslot.Repo
  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Security.Encryption
  alias Tymeslot.Slack.{SlackDeliverySchema, SlackIntegrationSchema}
  alias Tymeslot.Workers.SlackWorker

  @webhook_url "https://hooks.slack.com/services/T/B/abc"

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      slack_notifications_allowed: true,
      http_client_module: Tymeslot.HTTPClientMock,
      environment: :test
    )

    user = insert(:user)

    integration =
      insert(:slack_integration,
        user: user,
        app_mode: :webhook_url,
        channel_id: nil,
        bot_token_encrypted: nil,
        webhook_url_encrypted: Encryption.encrypt(@webhook_url)
      )

    meeting = insert(:meeting, organizer_user_id: user.id)

    args = %{
      "integration_id" => integration.id,
      "event_type" => "meeting.created",
      "meeting_id" => meeting.id
    }

    %{integration: integration, args: args}
  end

  test "delivers to the webhook URL", %{args: args} do
    expect(Tymeslot.HTTPClientMock, :post, fn @webhook_url, _body, _headers, _opts ->
      {:ok, %{status: 200, body: "ok"}}
    end)

    assert :ok = perform_job(SlackWorker, args)
  end

  test "switches the integration off when Slack answers 404 (webhook URL revoked)", %{
    integration: integration,
    args: args
  } do
    expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
      {:ok, %{status: 404, body: "no_service"}}
    end)

    assert {:discard, "webhook_url_revoked"} = perform_job(SlackWorker, args)

    updated = Repo.get(SlackIntegrationSchema, integration.id)
    refute updated.is_active
    assert updated.disabled_at
    assert updated.disabled_reason == "webhook_url_revoked"

    delivery = Repo.one(SlackDeliverySchema)
    assert delivery.integration_id == integration.id
    assert delivery.error_message =~ "webhook_url_revoked"
  end

  for {status, body} <- [
        {400, "invalid_payload"},
        {403, "action_prohibited"},
        {410, "channel_is_archived"}
      ] do
    test "retries a #{status}, records each refusal, and counts one failure once given up", %{
      integration: integration,
      args: args
    } do
      expect(Tymeslot.HTTPClientMock, :post, 2, fn _url, _body, _headers, _opts ->
        {:ok, %{status: unquote(status), body: unquote(body)}}
      end)

      assert {:error, {:webhook_error, unquote(status)}} = perform_job(SlackWorker, args)

      assert [delivery] = Repo.all(SlackDeliverySchema)
      assert delivery.integration_id == integration.id
      assert delivery.error_message == "webhook_#{unquote(status)}"
      assert delivery.response_body == unquote(body)
      refute delivery.delivered_at
      assert Repo.get(SlackIntegrationSchema, integration.id).failure_count == 0

      assert {:error, {:webhook_error, unquote(status)}} =
               perform_job(SlackWorker, args, attempt: 5)

      assert [_first, _last] = Repo.all(SlackDeliverySchema)

      assert %{failure_count: 1, is_active: true} =
               Repo.get(SlackIntegrationSchema, integration.id)
    end
  end

  test "snoozes on a 429 without counting a failure", %{integration: integration, args: args} do
    expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
      {:ok, %{status: 429, body: "rate limited", headers: %{"retry-after" => ["9"]}}}
    end)

    assert {:snooze, 9} = perform_job(SlackWorker, args)
    assert Repo.get(SlackIntegrationSchema, integration.id).failure_count == 0
  end
end
