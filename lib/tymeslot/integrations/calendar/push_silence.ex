defmodule Tymeslot.Integrations.Calendar.PushSilence do
  @moduledoc """
  Tells a push channel that has died from one with nothing to say.

  A Google push channel or Microsoft Graph subscription that stops
  delivering looks exactly like a quiet calendar, until a sync that no
  notification asked for (`FallbackSyncSweepWorker` runs one every 15
  minutes) finds a change the channel should have announced. Each delta read
  hands the modification times of what it returned to `observe/2`, which
  records when that first happened
  (`CalendarIntegrationSchema.unannounced_change_seen_at`). The next
  notification clears it, and so does a new channel. One still standing after
  an hour is what `Tymeslot.Workers.DeadChannelAlertWorker` reports.

  Only deltas are observed, and only of the calendar the channel watches: a
  full listing returns events that did not change, and nothing announces a
  change in another calendar. A Google channel watches the booking calendar;
  once bookings go to another one it counts as expired
  (`CalendarIntegrationSchema.changeset/2`), so nothing is held against it
  until its replacement is registered. Nor does a channel announce what
  changed before it was registered, which the first delta after a gap between
  two channels still returns.

  Google also changes events without announcing it, so its sync hands over
  only the changes a working channel announces
  (`Tymeslot.Integrations.Calendar.Google.AnnouncedChanges`).
  """

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationWebhookQueries

  # The provider stamps the change and this server the notification, and their
  # clocks may differ a little.
  @clock_skew_seconds 60

  @doc """
  Takes the modification times (ISO 8601, as the provider sent them) of the
  events a delta returned, and records the integration's channel as silent
  when it was there for the newest of them and has announced nothing since.
  Events without a readable time, such as Graph's removals, say nothing.
  """
  @spec observe(CalendarIntegrationSchema.t(), [term()]) :: :ok
  def observe(integration, modified_at) do
    case modified_at |> Enum.flat_map(&parse/1) |> Enum.max(DateTime, fn -> nil end) do
      nil ->
        :ok

      newest ->
        CalendarIntegrationWebhookQueries.record_unannounced_change(
          integration,
          DateTime.add(newest, -@clock_skew_seconds, :second)
        )
    end
  end

  defp parse(timestamp) when is_binary(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, datetime, _offset} -> [datetime]
      {:error, _reason} -> []
    end
  end

  defp parse(_missing), do: []
end
