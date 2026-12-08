defmodule Tymeslot.Bookings.ExchangeCalendarCheckTest do
  @moduledoc """
  A booking in an Exchange calendar, once a sync has read it back: its group
  slot can still be joined, it can be moved to a time its own buffer reaches, and
  a time it leaves is asked to be freed.

  Exchange answers busy times without saying whose they are, so the booking's
  own has to be recognised (`Exchange.IntervalItemQueries`), and nobody else's
  mistaken for it. Runs against a stateful mailbox (`Tymeslot.ExchangeMailbox`).
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :integration

  import Ecto.Query, only: [where: 3]
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.ExchangeSyncStubs, only: [run: 1, age_last_full_sync: 1]

  alias Ecto.Changeset
  alias Tymeslot.Availability.Offer
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.ExchangeCase
  alias Tymeslot.ExchangeMailbox
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.Integrations.Calendar.Events
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Meetings.CalendarEventSync
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.SyncExchangeCalendarWorker

  @timezone "Etc/UTC"

  setup do
    TestMocks.setup_all_mocks()
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)

    with_scoped_config(
      :tymeslot,
      :calendar_module,
      Tymeslot.Integrations.Calendar.Runtime.Operations
    )

    ExchangeCase.reset_breaker()

    %{user: user, profile: profile} = create_always_bookable_profile(timezone: @timezone)
    mailbox = ExchangeMailbox.start()
    exchange = ExchangeMailbox.integration(user)

    profile =
      profile
      |> Changeset.change(primary_calendar_integration_id: exchange.id)
      |> Repo.update!()

    ctx = %{
      user: user,
      profile: profile,
      mailbox: mailbox,
      exchange: exchange,
      date: Date.add(Date.utc_today(), 5)
    }

    # A mailbox's first read may not come back empty over a populated cache.
    put_item(ctx, ~T[07:00:00], ~T[07:30:00])
    :ok = run(exchange)
    ctx
  end

  describe "a group booking with seats left" do
    setup ctx, do: booked(ctx, max_participants: 3)

    test "is still offered and can be joined", ctx do
      assert %{seats_left: 2} = slot(ctx, "10:00 AM")
      assert {:ok, joined} = book(ctx, "second@example.com")
      assert joined.id == ctx.meeting.id
    end

    test "is closed by another event at the same time", ctx do
      put_item(ctx, ~T[10:00:00], ~T[10:30:00])
      sync(ctx)
      assert_closed(ctx)
    end

    # As an older grommunio leaves out a series' later occurrences.
    test "is closed by another event the mailbox does not list", ctx do
      id = put_item(ctx, ~T[10:00:00], ~T[10:30:00])
      sync(ctx)
      drop_cached(&where(&1, [e], e.provider_event_id == ^id))
      assert_closed(ctx)
    end

    test "is closed by a shorter event answered as part of its busy time", ctx do
      put_item(ctx, ~T[10:10:00], ~T[10:20:00])
      sync(ctx)
      starts_at = at(ctx, ~T[10:10:00])
      drop_cached(&where(&1, [e], e.role == "busy_only" and e.start_at == ^starts_at))
      assert_closed(ctx)
    end

    test "does not take an unlisted event for its own, which is free", ctx do
      change_own(ctx, %{"LegacyFreeBusyStatus" => "Free"})
      id = put_item(ctx, ~T[10:00:00], ~T[10:30:00])
      sync(ctx)
      drop_cached(&where(&1, [e], e.provider_event_id == ^id))
      assert_closed(ctx)
    end

    test "does not take an unlisted event for its own, in a second calendar", ctx do
      change_own(ctx, %{folder: "second-folder"})
      id = put_item(ctx, ~T[10:00:00], ~T[10:30:00])
      ctx.exchange |> Repo.reload!() |> age_last_full_sync() |> run()
      drop_cached(&where(&1, [e], e.provider_event_id == ^id))
      assert_closed(ctx)
    end
  end

  describe "a one-to-one booking" do
    setup ctx, do: booked(ctx, [])

    test "blocks its time for everyone else", ctx do
      assert slot(ctx, "10:00 AM") == nil
      assert {:error, :slot_taken} = book(ctx, "second@example.com")
    end

    test "can be moved to a time its own buffer reaches", ctx do
      assert "10:30 AM" in slots(ctx, reschedule_uid: ctx.meeting.uid)
      assert {:ok, moved} = reschedule(ctx, "10:30 AM")
      assert moved.start_time == at(ctx, ~T[10:30:00])
    end

    test "cannot be moved onto another event", ctx do
      put_item(ctx, ~T[10:40:00], ~T[11:00:00])
      sync(ctx)

      refute "10:30 AM" in slots(ctx, reschedule_uid: ctx.meeting.uid)
      assert {:error, :slot_taken} = reschedule(ctx, "10:30 AM")
    end

    test "frees its old time with a sync it asks for when moved", ctx do
      Repo.delete_all(Oban.Job)
      assert :ok = CalendarEventSync.update(ctx.meeting.id, 1)
      refute_enqueued(worker: SyncExchangeCalendarWorker)

      assert {:ok, _moved} = reschedule(ctx, "2:00 PM")
      assert :ok = CalendarEventSync.update(ctx.meeting.id, 1)
      assert_freed_by_sync(ctx, [~T[07:00:00], ~T[14:00:00]])
    end

    test "frees its time with a sync it asks for when cancelled", ctx do
      Repo.delete_all(Oban.Job)
      ctx.meeting |> Changeset.change(status: :cancelled) |> Repo.update!()

      assert :ok = CalendarEventSync.delete(ctx.meeting.id, 1)
      assert_freed_by_sync(ctx, [~T[07:00:00]])
    end
  end

  # Booked through the page, written to the mailbox, and read back by a sync.
  defp booked(ctx, type_attrs) do
    meeting_type = insert(:meeting_type, [user: ctx.user, duration_minutes: 30] ++ type_attrs)
    ctx = Map.put(ctx, :meeting_type, meeting_type)

    {:ok, meeting} = book(ctx, "first@example.com")
    :ok = CalendarEventSync.create(meeting.id, 1)
    sync(ctx)

    {:ok, meeting} = MeetingQueries.get_meeting(meeting.id)
    assert meeting.provider_event_id
    %{meeting_type: meeting_type, meeting: meeting}
  end

  defp book(ctx, email) do
    Create.execute(
      meeting_params(ctx, "10:00"),
      %{"name" => "Booker", "email" => email, "message" => "hello"}
    )
  end

  defp reschedule(ctx, time) do
    params = %{meeting_params(ctx, time) | date: Date.to_iso8601(ctx.date)}
    Reschedule.execute(ctx.meeting.uid, params, ctx.user.id)
  end

  defp meeting_params(ctx, time) do
    %{
      date: ctx.date,
      time: time,
      duration: "30min",
      user_timezone: @timezone,
      organizer_user_id: ctx.user.id,
      meeting_type_id: ctx.meeting_type.id
    }
  end

  defp assert_closed(ctx) do
    assert slot(ctx, "10:00 AM") == nil
    assert {:error, :slot_taken} = book(ctx, "second@example.com")
  end

  defp slot(ctx, time), do: Enum.find(slots(ctx), &(&1 == time or match?(%{time: ^time}, &1)))

  defp slots(ctx, extra \\ []) do
    AvailabilityCache.invalidate_for_user(ctx.user.id)

    request =
      Map.merge(
        %{profile: ctx.profile, user_timezone: @timezone, meeting_type: ctx.meeting_type},
        Map.new(extra)
      )

    {:ok, slots} = Offer.slots_for_date(request, Date.to_iso8601(ctx.date), 30)
    slots
  end

  defp assert_freed_by_sync(ctx, busy) do
    assert_enqueued(
      worker: SyncExchangeCalendarWorker,
      args: %{calendar_integration_id: ctx.exchange.id}
    )

    sync(ctx)
    {:ok, events} = Events.get_events_for_range_fresh(ctx.user.id, ctx.date, ctx.date)

    assert events |> Enum.map(&DateTime.to_unix(&1.start_time)) |> Enum.sort() ==
             Enum.map(busy, &DateTime.to_unix(at(ctx, &1)))
  end

  defp put_item(ctx, from, to) do
    ExchangeMailbox.put(ctx.mailbox, %{
      "Subject" => "Other",
      "Start" => ctx |> at(from) |> DateTime.to_iso8601(),
      "End" => ctx |> at(to) |> DateTime.to_iso8601()
    })
  end

  defp change_own(ctx, fields),
    do: ExchangeMailbox.change(ctx.mailbox, ctx.meeting.provider_event_id, fields)

  defp drop_cached(filter),
    do: assert({1, _rows} = ProviderCalendarEventSchema |> filter.() |> Repo.delete_all())

  defp sync(ctx), do: :ok = ctx.exchange |> Repo.reload!() |> run()
  defp at(ctx, time), do: DateTime.new!(ctx.date, time, @timezone)
end
