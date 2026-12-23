defmodule Tymeslot.Integrations.Calendar.Ics.SeriesBookingTest do
  @moduledoc """
  A booking series against a subscribed feed, whose cached events are all that
  blocks a session: its first session may be booked a year ahead and its last
  a year after that, so the feed must block that far too.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :bookings
  @moduletag :integration

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.BookingSeries
  alias Tymeslot.CalendarMock
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Ics.SyncCycle
  alias Tymeslot.Integrations.Calendar.Runtime.EventFetcher
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)

    stub(
      CalendarMock,
      :get_events_for_range_fresh,
      &EventFetcher.get_events_for_range_fresh/3
    )

    host = create_always_bookable_profile(timezone: "Etc/UTC")
    host.schedule |> Changeset.change(advance_booking_days: 365) |> Repo.update!()

    type =
      insert(:meeting_type,
        user: host.user,
        duration_minutes: 30,
        series_mode: :flexible,
        series_min_occurrences: 2,
        series_max_occurrences: 26
      )

    inserted =
      insert(:calendar_integration,
        user: host.user,
        provider: "ics_url",
        base_url: "https://feeds.example.com",
        username_encrypted: nil,
        password_encrypted: nil,
        subscription_url_encrypted: Encryption.encrypt("https://feeds.example.com/series.ics")
      )

    {:ok, integration} = CalendarIntegrationQueries.get(inserted.id)
    %{type: type, integration: integration, today: DateTime.to_date(DateTime.utc_now())}
  end

  # 10:00 UTC, `days` from `today`.
  defp at(today, days), do: today |> Date.add(days) |> DateTime.new!(~T[10:00:00], "Etc/UTC")

  defp sync_feed(integration, start, extra \\ "") do
    stamp = &Calendar.strftime(&1, "%Y%m%dT%H%M%SZ")

    body = """
    BEGIN:VCALENDAR
    VERSION:2.0
    PRODID:-//Test//EN
    BEGIN:VEVENT
    UID:busy@example.com
    DTSTART:#{stamp.(start)}
    DTEND:#{stamp.(DateTime.add(start, 1, :hour))}
    SUMMARY:Busy
    #{extra}
    END:VEVENT
    END:VCALENDAR
    """

    ReqTest.stub(:tymeslot_http, fn conn ->
      conn
      |> Conn.put_resp_header("content-type", "text/calendar")
      |> Conn.send_resp(200, body)
    end)

    assert :ok = SyncCycle.run(integration)
  end

  defp statuses(type, starts) do
    {:ok, occurrences} = BookingSeries.preview(type, starts, now: DateTime.utc_now(:second))
    Enum.map(occurrences, & &1.status)
  end

  test "an event over a year ahead takes the session it falls on", ctx do
    %{type: type, integration: integration, today: today} = ctx
    sync_feed(integration, at(today, 400))

    assert [:available, {:unavailable, :calendar_busy}, :available] =
             statuses(type, [at(today, 360), at(today, 400), at(today, 721)])
  end

  test "a recurring event takes the last session a series can reach", ctx do
    %{type: type, integration: integration, today: today} = ctx
    # Of the sessions, only the last is a whole number of weeks from today.
    sync_feed(integration, at(today, 7), "RRULE:FREQ=WEEKLY")

    assert [:available, :available, {:unavailable, :calendar_busy}] =
             statuses(type, [at(today, 360), at(today, 400), at(today, 721)])
  end
end
