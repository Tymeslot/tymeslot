defmodule Tymeslot.Integrations.Calendar.SlowCalendarServerTest do
  @moduledoc """
  A feed or Exchange server that answers and then trickles is given up on, so
  its sync gives back the queue slot it shares with the calendar writes of
  every other host.
  """
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Integrations.Calendar.Exchange.Client
  alias Tymeslot.Integrations.Calendar.Exchange.ClientConfig
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.TricklingServer
  alias Tymeslot.Workers.SyncIcsCalendarWorker

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :capture_log

  setup do
    with_scoped_config(:tymeslot,
      environment: :test,
      http_client_module: Tymeslot.Infrastructure.HTTPClient,
      req_test_plug: nil
    )

    :ok
  end

  describe "a subscribed feed" do
    setup do
      with_scoped_config(:tymeslot, :ics_feed_timeout_ms, 300)
    end

    test "that trickles its calendar fails the sync as unreachable and keeps the cache" do
      url = TricklingServer.start(body: "BEGIN:VCALENDAR\nVERSION:2.0\nEND:VCALENDAR\n")
      integration = subscription(url)
      event = insert(:provider_calendar_event, calendar_integration: integration)

      assert {:error, {:transport, %Req.TransportError{reason: :timeout}}} = sync(integration)

      assert Repo.reload!(integration).sync_error ==
               "Could not reach the calendar feed. Check the URL and try again."

      assert Repo.get(ProviderCalendarEventSchema, event.id)
    end

    test "is held to one deadline across its redirects" do
      integration = subscription(TricklingServer.start(redirect: true, delay_ms: 200))

      assert {:error, {:transport, %Req.TransportError{reason: :timeout}}} = sync(integration)
    end
  end

  test "an Exchange server that trickles its answer is a timeout" do
    config =
      ClientConfig.new(%{
        base_url: TricklingServer.start(body: "<Envelope/>"),
        username: "host@example.com",
        password: "secret",
        request_timeout: 300,
        skip_breaker: true
      })

    assert {:error, :timeout} = Client.call(config, "<m:FindFolder/>")
  end

  defp subscription(url) do
    insert(:calendar_integration,
      provider: "ics_url",
      base_url: url,
      username_encrypted: nil,
      password_encrypted: nil,
      subscription_url_encrypted: Encryption.encrypt(url)
    )
  end

  defp sync(integration),
    do: perform_job(SyncIcsCalendarWorker, %{"calendar_integration_id" => integration.id})
end
