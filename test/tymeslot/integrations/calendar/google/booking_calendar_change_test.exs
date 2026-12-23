defmodule Tymeslot.Integrations.Calendar.Google.BookingCalendarChangeTest do
  @moduledoc """
  What an owner choosing another booking calendar does to a Google
  integration's sync: its push channel and its sync token both belong to the
  calendar bookings went to before, so the channel is replaced by one that
  watches the new calendar and the token is dropped.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries
  alias Tymeslot.Integrations.Calendar.Google.CalendarAPI
  alias Tymeslot.Integrations.Calendar.Google.SyncCycle
  alias Tymeslot.Integrations.Calendar.PushSilence
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.RenewWebhookChannelsWorker

  @google "https://www.googleapis.com/calendar/v3"

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot, :webhook_base_url, "https://tymeslot.example")
    stub(GoogleCalendarAPIMock, :register_push_channel, &CalendarAPI.register_push_channel/1)
    :ok
  end

  defp integration(attrs \\ []) do
    inserted =
      insert(
        :calendar_integration,
        Keyword.merge(
          [
            provider: "google",
            default_booking_calendar_id: "work",
            calendar_list: [
              %{id: "work", name: "Work", selected: true, primary: true},
              %{id: "team", name: "Team", selected: true}
            ],
            google_sync_token: "work-token",
            google_channel_id: "work-channel-#{System.unique_integer([:positive])}",
            google_channel_resource_id: "work-resource",
            google_channel_expires_at: DateTime.add(DateTime.utc_now(:second), 6, :day),
            access_token_encrypted: Encryption.encrypt("valid_token"),
            token_expires_at: DateTime.add(DateTime.utc_now(), 3600)
          ],
          attrs
        )
      )

    {:ok, integration} = CalendarIntegrationQueries.get(inserted.id)
    integration
  end

  defp stored(integration), do: Repo.get!(CalendarIntegrationSchema, integration.id)

  defp renewal(integration),
    do: %{"calendar_integration_id" => integration.id, "provider" => "google"}

  # Google, answering a watch with a resource named after the calendar watched,
  # after `on_watch` has run. Reports each request to the test.
  defp serve_google(on_watch \\ fn _calendar_id -> :ok end) do
    test_pid = self()

    stub(Tymeslot.HTTPClientMock, :request, fn :post, @google <> path, body, _headers, _opts ->
      case String.split(path, "/", trim: true) do
        ["calendars", calendar_id, "events", "watch"] ->
          on_watch.(calendar_id)
          send(test_pid, {:watched, calendar_id})
          answer = Jason.encode!(%{"resourceId" => "#{calendar_id}-resource"})
          {:ok, %Req.Response{status: 200, body: answer}}

        ["channels", "stop"] ->
          send(test_pid, {:stopped, Jason.decode!(body)["resourceId"]})
          {:ok, %Req.Response{status: 204, body: ""}}
      end
    end)
  end

  test "the channel is replaced by one watching the new calendar, and the old one stopped" do
    integration = integration()
    assert {:ok, _updated} = Blocking.choose_default_booking_calendar(integration, "team")

    # Google is asked by the job, not by the owner's choice.
    assert_enqueued(worker: RenewWebhookChannelsWorker, args: renewal(integration))

    serve_google()
    assert :ok = perform_job(RenewWebhookChannelsWorker, renewal(integration))

    assert_received {:watched, "team"}
    assert_received {:stopped, "work-resource"}

    renewed = stored(integration)
    assert renewed.google_channel_resource_id == "team-resource"
    assert DateTime.after?(renewed.google_channel_expires_at, DateTime.utc_now())
  end

  test "the old channel is not reported as dead for a change in the new calendar" do
    integration = integration()
    {:ok, updated} = Blocking.choose_default_booking_calendar(integration, "team")

    changed = DateTime.utc_now() |> DateTime.add(-10, :minute) |> DateTime.to_iso8601()
    PushSilence.observe(updated, [changed])

    assert stored(integration).unannounced_change_seen_at == nil
  end

  test "the next sync reads the new calendar in full rather than from the old one's token" do
    integration = integration()
    {:ok, _updated} = Blocking.choose_default_booking_calendar(integration, "team")

    assert %{google_sync_token: nil, default_booking_calendar_id: "team"} = stored(integration)
  end

  test "a sync of the old calendar still running does not leave its token behind" do
    integration = integration()

    stub(GoogleCalendarAPIMock, :list_events, fn _integration, _id, _from, _to -> {:ok, []} end)

    expect(GoogleCalendarAPIMock, :list_events_incremental, fn _integration ->
      {:ok, _updated} = Blocking.choose_default_booking_calendar(integration, "team")
      {:ok, %{events: [], next_sync_token: "work-token-2"}}
    end)

    assert :ok = SyncCycle.run(integration)
    assert stored(integration).google_sync_token == nil
  end

  test "a registration still running when the calendar changes watches the new one in the end" do
    integration = integration()

    serve_google(fn
      "work" -> {:ok, _updated} = Blocking.choose_default_booking_calendar(integration, "team")
      "team" -> :ok
    end)

    assert {:ok, updated} = CalendarAPI.register_push_channel(integration)

    assert_received {:watched, "work"}
    assert_received {:watched, "team"}
    assert_received {:stopped, "work-resource"}
    assert_received {:stopped, "work-resource"}
    refute_received {:stopped, "team-resource"}

    assert %{google_channel_resource_id: "team-resource", google_channel_id: channel_id} =
             stored(integration)

    assert channel_id == updated.google_channel_id
  end

  test "changing back and forth asks for the renewal again once the last one has run" do
    integration = integration()
    renewal = renewal(integration)

    # The daily run's own job, done with for today.
    {:ok, done} = Oban.insert(RenewWebhookChannelsWorker.new(renewal))
    done |> Changeset.change(state: "completed") |> Repo.update!()

    {:ok, _updated} = Blocking.choose_default_booking_calendar(integration, "team")
    assert [_one] = all_enqueued(worker: RenewWebhookChannelsWorker, args: renewal)

    # One waiting job is enough: it reads the calendar as it is when it runs.
    {:ok, _updated} = Blocking.choose_default_booking_calendar(integration, "work")
    assert [_same] = all_enqueued(worker: RenewWebhookChannelsWorker, args: renewal)
  end

  test "the choice stands when the renewal cannot be queued, and the daily run makes it" do
    integration = integration()
    JobRefusal.refuse_inserts(JobRefusal.worker(RenewWebhookChannelsWorker))

    assert {:ok, %{default_booking_calendar_id: "team"}} =
             Blocking.choose_default_booking_calendar(integration, "team")

    assert stored(integration).default_booking_calendar_id == "team"

    assert integration.id in Enum.map(
             CalendarIntegrationWebhookQueries.list_expiring_google_channels(48),
             & &1.id
           )
  end

  test "choosing the calendar bookings already go to changes nothing" do
    integration = integration()
    assert {:ok, _same} = Blocking.choose_default_booking_calendar(integration, "work")

    refute_enqueued(worker: RenewWebhookChannelsWorker)
    assert stored(integration).google_sync_token == "work-token"
    assert stored(integration).google_channel_expires_at == integration.google_channel_expires_at
  end

  test "nothing is registered where there is no channel, or the owner has to reconnect first" do
    for attrs <- [[google_channel_id: nil], [needs_reauth: true], [is_active: false]] do
      integration = integration(attrs)

      assert {:ok, %{google_sync_token: nil}} =
               Blocking.set_default_booking_calendar(integration, "team")
    end

    refute_enqueued(worker: RenewWebhookChannelsWorker)
  end

  test "another provider's subscription is left alone" do
    expires_at = DateTime.add(DateTime.utc_now(:second), 2, :day)

    integration =
      integration(
        provider: "outlook",
        google_channel_id: nil,
        google_channel_expires_at: nil,
        graph_subscription_id: "subscription-#{System.unique_integer([:positive])}",
        graph_subscription_expires_at: expires_at
      )

    assert {:ok, %{graph_subscription_expires_at: ^expires_at}} =
             Blocking.set_default_booking_calendar(integration, "team")

    refute_enqueued(worker: RenewWebhookChannelsWorker)
  end
end
