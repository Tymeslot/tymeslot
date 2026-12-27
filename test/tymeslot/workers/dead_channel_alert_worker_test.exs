defmodule Tymeslot.Workers.DeadChannelAlertWorkerTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :calendar

  import Tymeslot.AdminAlertsCaptureHelpers
  import Tymeslot.Factory

  alias Tymeslot.Infrastructure.AdminAlerts.AlertTypes
  alias Tymeslot.Integrations.Calendar.WriteRefusal
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Workers.DeadChannelAlertWorker

  @warning "Calendar push channel silent"

  setup :capture_scoped_admin_alerts

  defp run do
    LogCapture.with_capture([scope: :test], fn ->
      assert :ok = perform_job(DeadChannelAlertWorker, %{})
    end)

    for %{msg: msg, meta: meta} <- LogCapture.drain(),
        LogCapture.message_text(msg) =~ @warning,
        do: meta.calendar_integration_id
  end

  defp google(overrides \\ []) do
    defaults = [
      provider: "google",
      google_channel_id: "channel-#{System.unique_integer([:positive])}",
      google_channel_expires_at: from_now(7, :day),
      last_google_notification_at: from_now(-2, :day),
      unannounced_change_seen_at: from_now(-2, :hour)
    ]

    insert(:calendar_integration, Keyword.merge(defaults, overrides))
  end

  defp outlook(overrides \\ []) do
    defaults = [
      provider: "outlook",
      graph_subscription_id: "subscription-#{System.unique_integer([:positive])}",
      graph_subscription_expires_at: from_now(2, :day),
      last_outlook_notification_at: nil,
      unannounced_change_seen_at: from_now(-2, :hour)
    ]

    insert(:calendar_integration, Keyword.merge(defaults, overrides))
  end

  defp from_now(amount, unit), do: DateTime.add(DateTime.utc_now(:second), amount, unit)

  test "one alert names every silent channel, Google's and Outlook's" do
    google = google()
    outlook = outlook()
    ids = Enum.sort([google.id, outlook.id])

    assert Enum.sort(run()) == ids

    assert_received {:send_alert, :calendar_channels_silent, payload}
    assert payload.calendar_integration_ids == ids
    assert payload.providers == %{"google" => 1, "outlook" => 1}
    refute_received {:send_alert, _type, _payload}

    assert AlertTypes.format_message(:calendar_channels_silent, payload) ==
             "2 calendar push channel(s) stopped announcing changes (1 google, 1 outlook), so " <>
               "those calendars update up to 15 minutes late: integrations #{Enum.join(ids, ", ")}"
  end

  test "a calendar that is merely quiet is no news" do
    google(unannounced_change_seen_at: nil, last_google_notification_at: from_now(-60, :day))
    outlook(unannounced_change_seen_at: nil)

    assert run() == []
    refute_received {:send_alert, _type, _payload}
  end

  test "a notification is given an hour to arrive" do
    google(unannounced_change_seen_at: from_now(-50, :minute))

    assert run() == []
    refute_received {:send_alert, _type, _payload}
  end

  test "leaves out integrations without a live channel, paused or awaiting reauthorisation" do
    google(google_channel_id: nil)
    google(google_channel_expires_at: from_now(-1, :hour))
    google(is_active: false)
    google(needs_reauth: true)
    outlook(graph_subscription_id: nil)

    assert run() == []
    refute_received {:send_alert, _type, _payload}
  end

  test "counts one of a calendar that only refuses bookings, which goes on syncing" do
    refusing = outlook()
    {:ok, _flagged, :new_flag} = WriteRefusal.flag(refusing)

    assert run() == [refusing.id]
  end

  test "a channel still silent stays in the alert, but is logged only once" do
    lasting = google(unannounced_change_seen_at: from_now(-8, :hour))

    assert run() == []
    assert_received {:send_alert, :calendar_channels_silent, first}
    assert run() == []
    assert_received {:send_alert, :calendar_channels_silent, second}

    another = outlook()
    assert run() == [another.id]
    assert_received {:send_alert, :calendar_channels_silent, grown}

    key = &AlertTypes.dedup_key(:calendar_channels_silent, &1)
    assert first.calendar_integration_ids == [lasting.id]
    assert key.(first) == key.(second)
    refute key.(first) == key.(grown)
  end
end
