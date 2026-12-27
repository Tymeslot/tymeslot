defmodule Tymeslot.Workers.WebhookWorkerSlowReceiverTest do
  @moduledoc """
  A receiver that never finishes answering gives its queue slot back: the
  delivery ends at its deadline, redirects included, and is recorded and
  retried as any other timeout.
  """
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.WorkerTestHelpers

  alias Tymeslot.Jobs.DeliveryClaims
  alias Tymeslot.Test.TricklingServer
  alias Tymeslot.Webhooks.WebhookDeliverySchema
  alias Tymeslot.Workers.WebhookWorker

  @moduletag :workers
  @moduletag :webhooks
  @moduletag :capture_log

  setup do
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      environment: :test,
      http_client_module: Tymeslot.Infrastructure.HTTPClient,
      req_test_plug: nil,
      webhook_delivery_timeout_ms: 300
    )

    :ok
  end

  test "a 200 that trickles on is cut off, recorded as a timeout and tried again" do
    job = delivery_to(TricklingServer.start())

    assert {:error, :timeout} = WebhookWorker.perform(job)

    assert [%{error_message: ":timeout", response_status: nil, delivered_at: nil}] =
             Repo.all(WebhookDeliverySchema)

    # The claim is released, so the retry posts again rather than skipping.
    refute DeliveryClaims.claimed?(job.id, "webhook")
    assert {:error, :timeout} = WebhookWorker.perform(%{job | attempt: 2})
    assert Repo.aggregate(WebhookDeliverySchema, :count) == 2
  end

  test "the deadline covers every redirect together, not each one" do
    job = delivery_to(TricklingServer.start(redirect: true, delay_ms: 120))

    assert {:error, :timeout} = WebhookWorker.perform(job)
    assert [%{error_message: ":timeout"}] = Repo.all(WebhookDeliverySchema)
  end

  defp delivery_to(url) do
    persisted_job(WebhookWorker, %{
      "webhook_id" => insert(:webhook, url: url).id,
      "event_type" => "meeting.created",
      "meeting_id" => insert(:meeting).id
    })
  end
end
