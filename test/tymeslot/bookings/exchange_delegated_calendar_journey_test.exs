defmodule Tymeslot.Bookings.ExchangeDelegatedCalendarJourneyTest do
  @moduledoc """
  A booking made into the calendar of another person's mailbox an Exchange
  login can open, from the offer to the cancellation.

  Alex's busy time is read from Alex's mailbox and cached under Alex's
  calendar, apart from the login's own. The booking is written to Alex's
  calendar folder, and once a sync has read it back, Alex's busy time at the
  booking's hour has to be recognised as the booking's own, as the login's
  own is (`Exchange.IntervalItemQueries`), or the booking would stand in its
  own way. Runs against a stateful mailbox (`Tymeslot.ExchangeMailbox`).
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :integration

  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.ExchangeSyncStubs, only: [run: 1]

  alias Ecto.Changeset
  alias Tymeslot.Availability.Offer
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.ExchangeCase
  alias Tymeslot.ExchangeMailbox
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.Meetings.CalendarEventSync
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.TestMocks

  @timezone "Etc/UTC"
  @alex "alex@example.com"
  @alex_calendar "alex-cal"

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

    exchange =
      ExchangeMailbox.share(mailbox, ExchangeMailbox.integration(user), @alex, @alex_calendar)

    profile =
      profile
      |> Changeset.change(primary_calendar_integration_id: exchange.id)
      |> Repo.update!()

    meeting_type =
      insert(:meeting_type,
        user: user,
        duration_minutes: 30,
        calendar_integration_id: exchange.id,
        target_calendar_id: @alex_calendar
      )

    ctx = %{
      user: user,
      profile: profile,
      mailbox: mailbox,
      exchange: exchange,
      meeting_type: meeting_type,
      date: Date.add(Date.utc_today(), 5)
    }

    # Alex's dentist, and an hour of the login's own.
    put_item(ctx, ~T[13:00:00], ~T[13:30:00], @alex_calendar)
    put_item(ctx, ~T[07:00:00], ~T[07:30:00], "main-folder")
    sync(ctx)
    ctx
  end

  test "a time busy in the delegated calendar is not offered", ctx do
    offered = slots(ctx)
    assert "10:00 AM" in offered
    refute "1:00 PM" in offered
    assert {:error, :slot_taken} = book(ctx, "13:00", "first@example.com")
  end

  describe "a booking in the delegated calendar" do
    setup ctx do
      {:ok, meeting} = book(ctx, "10:00", "first@example.com")
      :ok = CalendarEventSync.create(meeting.id, 1)
      {:ok, meeting} = MeetingQueries.get_meeting(meeting.id)
      %{meeting: meeting}
    end

    test "is written to that calendar's folder and recorded there", ctx do
      assert [created] = ExchangeMailbox.requests(ctx.mailbox, "CreateItem")

      assert [_match, @alex_calendar] =
               Regex.run(~r/<m:SavedItemFolderId>\s*<t:FolderId Id="([^"]+)"/, created)

      assert ctx.meeting.calendar_path == @alex_calendar
      assert ctx.meeting.provider_event_id

      assert ExchangeMailbox.items(ctx.mailbox)[ctx.meeting.provider_event_id].folder ==
               @alex_calendar
    end

    test "a just-made booking in a delegated calendar blocks before the next sync", ctx do
      refute "10:00 AM" in slots(ctx)
      assert {:error, :slot_taken} = book(ctx, "10:00", "second@example.com")
    end

    test "is moved with its item", ctx do
      sync(ctx)
      assert {:ok, moved} = reschedule(ctx, "2:00 PM")
      assert :ok = CalendarEventSync.update(moved.id, 1)

      assert [updated] = ExchangeMailbox.requests(ctx.mailbox, "UpdateItem")
      assert updated =~ ~s(<t:ItemId Id="#{ctx.meeting.provider_event_id}")

      assert ExchangeMailbox.items(ctx.mailbox)[ctx.meeting.provider_event_id]["Start"] ==
               ctx |> at(~T[14:00:00]) |> DateTime.to_iso8601()
    end

    test "rescheduling a booking in a delegated calendar does not conflict with itself", ctx do
      sync(ctx)

      assert "10:30 AM" in slots(ctx, reschedule_uid: ctx.meeting.uid)
      assert {:ok, moved} = reschedule(ctx, "10:30 AM")
      assert moved.start_time == at(ctx, ~T[10:30:00])
    end

    test "is removed with its item when cancelled", ctx do
      sync(ctx)
      ctx.meeting |> Changeset.change(status: :cancelled) |> Repo.update!()

      assert :ok = CalendarEventSync.delete(ctx.meeting.id, 1)

      assert [deleted] = ExchangeMailbox.requests(ctx.mailbox, "DeleteItem")
      assert deleted =~ ~s(<t:ItemId Id="#{ctx.meeting.provider_event_id}")
      refute Map.has_key?(ExchangeMailbox.items(ctx.mailbox), ctx.meeting.provider_event_id)

      sync(ctx)
      assert "10:00 AM" in slots(ctx)
    end
  end

  defp book(ctx, time, email) do
    Create.execute(
      meeting_params(ctx, time),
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

  defp slots(ctx, extra \\ []) do
    AvailabilityCache.invalidate_for_user(ctx.user.id)

    request =
      Map.merge(
        %{profile: ctx.profile, user_timezone: @timezone, meeting_type: ctx.meeting_type},
        Map.new(extra)
      )

    {:ok, slots} = Offer.slots_for_date(request, Date.to_iso8601(ctx.date), 30)

    Enum.map(slots, fn
      %{time: time} -> time
      time -> time
    end)
  end

  defp put_item(ctx, from, to, folder) do
    ExchangeMailbox.put(
      ctx.mailbox,
      %{
        "Subject" => "Busy",
        "Start" => ctx |> at(from) |> DateTime.to_iso8601(),
        "End" => ctx |> at(to) |> DateTime.to_iso8601()
      },
      folder
    )
  end

  defp sync(ctx), do: :ok = ctx.exchange |> Repo.reload!() |> run()
  defp at(ctx, time), do: DateTime.new!(ctx.date, time, @timezone)
end
