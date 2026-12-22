defmodule Tymeslot.Integrations.Calendar.PushSilenceTest do
  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations

  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries
  alias Tymeslot.Integrations.Calendar.PushSilence
  alias Tymeslot.Repo

  defp google(overrides \\ []) do
    defaults = [
      provider: "google",
      google_channel_id: "channel-#{System.unique_integer([:positive])}",
      google_channel_expires_at: from_now(7, :day),
      last_google_notification_at: from_now(-2, :hour)
    ]

    insert(:calendar_integration, Keyword.merge(defaults, overrides))
  end

  defp outlook(overrides \\ []) do
    defaults = [
      provider: "outlook",
      graph_subscription_id: "subscription-#{System.unique_integer([:positive])}",
      graph_subscription_expires_at: from_now(2, :day),
      last_outlook_notification_at: from_now(-2, :hour)
    ]

    insert(:calendar_integration, Keyword.merge(defaults, overrides))
  end

  defp from_now(amount, unit), do: DateTime.add(DateTime.utc_now(:second), amount, unit)
  defp iso(amount, unit), do: DateTime.to_iso8601(from_now(amount, unit))

  defp seen_at(integration),
    do: Repo.get!(CalendarIntegrationSchema, integration.id).unannounced_change_seen_at

  describe "observe/2" do
    test "records a change newer than the last notification, for either provider" do
      for integration <- [google(), outlook()] do
        assert :ok = PushSilence.observe(integration, [iso(-3, :day), iso(-10, :minute)])

        assert DateTime.diff(DateTime.utc_now(), seen_at(integration)) in 0..5
      end
    end

    test "records a change on a channel that has never announced anything" do
      integration = google(last_google_notification_at: nil)

      PushSilence.observe(integration, [iso(-10, :minute)])

      assert seen_at(integration)
    end

    test "says nothing of a change the channel announced" do
      integration = google(last_google_notification_at: from_now(-5, :minute))

      PushSilence.observe(integration, [iso(-10, :minute)])

      assert seen_at(integration) == nil
    end

    test "allows for the provider's clock running a little ahead" do
      integration = google(last_google_notification_at: from_now(-10, :minute))

      PushSilence.observe(integration, [iso(-570, :second)])
      assert seen_at(integration) == nil

      PushSilence.observe(integration, [iso(-8, :minute)])
      assert seen_at(integration)
    end

    test "keeps the first time while the channel stays silent" do
      first = from_now(-5, :hour)
      integration = google(unannounced_change_seen_at: first)

      PushSilence.observe(integration, [iso(-10, :minute)])

      assert seen_at(integration) == first
    end

    test "says nothing without a live channel, or for a provider that has none" do
      integrations = [
        google(google_channel_id: nil),
        google(google_channel_expires_at: from_now(-1, :hour)),
        outlook(graph_subscription_id: nil),
        insert(:calendar_integration, provider: "caldav")
      ]

      Enum.each(integrations, &PushSilence.observe(&1, [iso(-10, :minute)]))

      assert Enum.map(integrations, &seen_at/1) == [nil, nil, nil, nil]
    end

    test "says nothing of events without a readable modification time" do
      integration = google()

      assert :ok = PushSilence.observe(integration, [])
      assert :ok = PushSilence.observe(integration, [nil, "yesterday", 7])

      assert seen_at(integration) == nil
    end
  end

  describe "a channel that is registered again" do
    # The struct in hand was read before the sync recorded the change.
    test "starts with nothing held against it" do
      google = google()
      outlook = outlook()
      Enum.each([google, outlook], &PushSilence.observe(&1, [iso(-10, :minute)]))

      {:ok, _updated} =
        CalendarIntegrationWebhookQueries.update_push_channel(google, %{google_channel_id: "new"})

      {:ok, _updated} =
        CalendarIntegrationWebhookQueries.update_graph_subscription(outlook, %{
          graph_subscription_id: "new"
        })

      assert Enum.map([google, outlook], &seen_at/1) == [nil, nil]
    end

    test "is not blamed for a change made before it existed, only for later ones" do
      {:ok, google} =
        CalendarIntegrationWebhookQueries.update_push_channel(google(), %{
          google_channel_id: "new-#{System.unique_integer([:positive])}"
        })

      {:ok, outlook} =
        CalendarIntegrationWebhookQueries.update_graph_subscription(outlook(), %{
          graph_subscription_id: "new-#{System.unique_integer([:positive])}"
        })

      Enum.each([google, outlook], &PushSilence.observe(&1, [iso(-10, :minute)]))
      assert Enum.map([google, outlook], &seen_at/1) == [nil, nil]

      Enum.each([google, outlook], &PushSilence.observe(&1, [iso(10, :minute)]))
      assert [%DateTime{}, %DateTime{}] = Enum.map([google, outlook], &seen_at/1)
    end

    test "but a renewed subscription is still the silent one" do
      integration = outlook()
      PushSilence.observe(integration, [iso(-10, :minute)])

      {:ok, _updated} =
        CalendarIntegrationWebhookQueries.update_graph_subscription(integration, %{
          graph_subscription_expires_at: from_now(3, :day)
        })

      assert seen_at(integration)
      assert Repo.reload!(integration).push_channel_registered_at == nil
    end
  end
end
