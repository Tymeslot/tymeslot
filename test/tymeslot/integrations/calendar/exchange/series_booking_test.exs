defmodule Tymeslot.Integrations.Calendar.Exchange.SeriesBookingTest do
  @moduledoc """
  A booking series against an Exchange mailbox, whose cached busy times are all
  that blocks a session: its first session may be booked a year ahead and its
  last a year after that, so the mailbox must block that far too, and a session
  that far ahead must still be recognised as its own.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :bookings
  @moduletag :integration

  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.BookingSeries
  alias Tymeslot.ExchangeCase
  alias Tymeslot.ExchangeMailbox
  alias Tymeslot.Integrations.Calendar.Exchange.SyncCycle
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Meetings.CalendarEventSync
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  setup do
    TestMocks.setup_all_mocks()
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :calendar_module, Operations)
    ExchangeCase.reset_breaker()

    host = create_always_bookable_profile(timezone: "Etc/UTC")
    host.schedule |> Changeset.change(advance_booking_days: 365) |> Repo.update!()
    mailbox = ExchangeMailbox.start()
    exchange = ExchangeMailbox.integration(host.user)

    host.profile
    |> Changeset.change(primary_calendar_integration_id: exchange.id)
    |> Repo.update!()

    %{host: host, mailbox: mailbox, exchange: exchange, today: Date.utc_today()}
  end

  test "events over a year ahead take the sessions they fall on", ctx do
    put_event(ctx, 400)
    put_event(ctx, 721)
    sync(ctx)

    assert [:available, {:unavailable, :calendar_busy}, {:unavailable, :calendar_busy}] =
             ctx |> preview(series_type(ctx), [360, 400, 721]) |> Enum.map(& &1.status)
  end

  test "a group session over a year ahead can still be joined once a sync has read it", ctx do
    type = series_type(ctx, max_participants: 3)
    # A mailbox's first read may not come back empty over a populated cache.
    put_event(ctx, 5)
    sync(ctx)

    assert {:ok, %{meetings: [_first, _second] = meetings}} = book(ctx, type, [360, 400])
    for meeting <- meetings, do: assert(:ok = CalendarEventSync.create(meeting.id, 1))
    # The change feed brings the new items, and then a full read keeps them.
    sync(ctx)
    assert_joinable(ctx, type)

    ctx.exchange |> Repo.reload!() |> Changeset.change(last_full_sync_at: nil) |> Repo.update!()
    sync(ctx)
    assert_joinable(ctx, type)
  end

  # A server refuses a `CalendarView` over two years long.
  test "the items are read in views a server accepts, as far as the busy times are", ctx do
    put_event(ctx, 400)
    sync(ctx)

    views =
      for body <- ExchangeMailbox.requests(ctx.mailbox, "FindItem"), body =~ "main-folder" do
        [_match, from, to] =
          Regex.run(~r/<m:CalendarView StartDate="([^"]+)" EndDate="([^"]+)"/, body)

        {instant(from), instant(to)}
      end

    busy =
      for body <- ExchangeMailbox.requests(ctx.mailbox, "GetUserAvailabilityRequest"),
          do: ExchangeCase.requested_availability_window(body)

    assert [{from, joint}, {joint, to}] = views
    assert DateTime.diff(joint, from, :day) <= 730
    assert {^from, _end} = hd(busy)
    assert {_start, ^to} = List.last(busy)
  end

  defp assert_joinable(ctx, type) do
    assert [{:available, 2}, {:available, 2}] =
             ctx |> preview(type, [360, 400]) |> Enum.map(&{&1.status, &1.seats_left})
  end

  defp series_type(ctx, attrs \\ []) do
    insert(
      :meeting_type,
      [
        user: ctx.host.user,
        duration_minutes: 30,
        series_mode: :flexible,
        series_min_occurrences: 2,
        series_max_occurrences: 26
      ] ++ attrs
    )
  end

  defp preview(ctx, type, days) do
    {:ok, occurrences} = BookingSeries.preview(type, Enum.map(days, &at(ctx, &1)))
    occurrences
  end

  defp book(ctx, type, days) do
    BookingSeries.book(
      %{
        duration: 30,
        user_timezone: "Etc/UTC",
        organizer_user_id: ctx.host.user.id,
        meeting_type_id: type.id,
        series: %{mode: :flexible, starts: Enum.map(days, &at(ctx, &1))}
      },
      %{"name" => "Ada Lovelace", "email" => "ada@example.com", "message" => ""}
    )
  end

  defp put_event(ctx, days) do
    start = at(ctx, days)

    ExchangeMailbox.put(ctx.mailbox, %{
      "Subject" => "Busy",
      "Start" => DateTime.to_iso8601(start),
      "End" => start |> DateTime.add(1, :hour) |> DateTime.to_iso8601()
    })
  end

  defp sync(ctx), do: assert(:ok = ctx.exchange |> Repo.reload!() |> SyncCycle.run())

  # 10:00 UTC, `days` from today.
  defp at(ctx, days), do: ctx.today |> Date.add(days) |> DateTime.new!(~T[10:00:00])

  defp instant(value) do
    {:ok, instant, 0} = DateTime.from_iso8601(value)
    instant
  end
end
