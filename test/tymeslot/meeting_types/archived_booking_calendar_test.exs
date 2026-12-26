defmodule Tymeslot.MeetingTypes.ArchivedBookingCalendarTest do
  @moduledoc """
  A finished one-off event takes no bookings, so its host may stop using the
  calendar it booked into. A session planned on the event again brings that
  calendar back with it: it is used, and it blocks.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :meeting_types
  @moduletag :calendar

  import Mox
  import Tymeslot.AvailabilityTestHelpers

  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.Integrations.Calendar.OwnerActions
  alias Tymeslot.Integrations.Calendar.Runtime.EventFetcher
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.OneOffEvents
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  setup do
    TestMocks.setup_all_mocks()
    %{user: user, profile: profile} = create_bookable_profile(timezone: "Etc/UTC")

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "google",
        is_active: true,
        oauth_scope: "https://www.googleapis.com/auth/calendar",
        default_booking_calendar_id: "work",
        calendar_list: [
          %{id: "work", name: "Work", selected: true, primary: true},
          %{id: "events", name: "Events", selected: true}
        ]
      )

    {:ok, %{meeting_type: event}} =
      OneOffEvents.create(%{
        user_id: user.id,
        name: "Introduction to X",
        starts_at: starts_at(5),
        duration_minutes: 90,
        max_participants: 20,
        location: {:venue, insert(:venue, user: user, name: "Town Hall").id},
        calendar_integration_id: integration.id,
        target_calendar_id: "events"
      })

    %{user: user, profile: profile, integration: integration, event: event}
  end

  defp starts_at(days),
    do: Date.utc_today() |> Date.add(days) |> DateTime.new!(~T[18:00:00], "Etc/UTC")

  defp archive_event, do: assert(OneOffEvents.archive_finished(starts_at(6)) == 1)

  defp set_state(ctx, state),
    do: OwnerActions.set_calendar_state(ctx.user.id, ctx.integration.id, "events", state)

  defp state(ctx) do
    ctx.integration
    |> Repo.reload!()
    |> Map.fetch!(:calendar_list)
    |> Enum.find(&(&1.id == "events"))
    |> Blocking.state()
  end

  test "an archived event leaves its calendar free to be switched off", ctx do
    assert {:error, :booking_calendar} = set_state(ctx, :off)

    archive_event()

    assert {:ok, _updated} = set_state(ctx, :off)
    assert state(ctx) == :off
  end

  test "the calendars page marks no calendar of an archived event as booked into", ctx do
    marked = fn ->
      ctx.user.id
      |> Blocking.booking_calendar_ids_by_integration([ctx.integration])
      |> Map.fetch!(ctx.integration.id)
    end

    assert Enum.sort(marked.()) == ["events", "work"]
    archive_event()
    assert marked.() == ["work"]
  end

  for state <- [:off, :show] do
    test "a session planned on the event again makes a calendar set to #{state} block", ctx do
      archive_event()
      {:ok, _updated} = set_state(ctx, unquote(state))

      assert {:ok, _session} = PlannedSessions.add(ctx.event, ctx.user.id, starts_at(20))

      assert state(ctx) == :block
    end

    test "an archived type saved as unarchived makes a calendar set to #{state} block", ctx do
      archive_event()
      {:ok, _updated} = set_state(ctx, unquote(state))

      assert {:ok, _type} =
               ctx.event
               |> Repo.reload!()
               |> MeetingTypes.update_meeting_type(%{is_archived: false})

      assert state(ctx) == :block
    end
  end

  test "a session that cannot be planned leaves event and calendar as they were", ctx do
    archive_event()
    {:ok, _updated} = set_state(ctx, :off)

    insert(:meeting,
      organizer_user_id: ctx.user.id,
      start_time: starts_at(20),
      end_time: DateTime.add(starts_at(20), 3600)
    )

    assert {:error, :time_conflict} = PlannedSessions.add(ctx.event, ctx.user.id, starts_at(20))

    assert Repo.reload!(ctx.event).is_archived
    assert state(ctx) == :off
  end

  test "the booking page takes the calendar's events into account at once", ctx do
    date = next_bookable_weekday()
    busy_at_two(date)
    archive_event()
    {:ok, _updated} = set_state(ctx, :off)
    assert "2:00 PM" in offered(ctx.profile, date, "30min")

    assert {:ok, _session} = PlannedSessions.add(ctx.event, ctx.user.id, starts_at(30))

    refute "2:00 PM" in offered(ctx.profile, date, "30min")
  end

  # The events calendar holds one appointment, at 2 PM.
  defp busy_at_two(date) do
    stub(
      Tymeslot.CalendarMock,
      :get_events_for_range_fresh,
      &EventFetcher.get_events_for_range_fresh/3
    )

    start = DateTime.new!(date, ~T[14:00:00], "Etc/UTC")

    appointment = %{
      "id" => "appointment",
      "status" => "confirmed",
      "start" => %{"dateTime" => DateTime.to_iso8601(start)},
      "end" => %{"dateTime" => start |> DateTime.add(1800) |> DateTime.to_iso8601()}
    }

    stub(GoogleCalendarAPIMock, :list_events, fn
      _integration, "events", _from, _to -> {:ok, [appointment]}
      _integration, "work", _from, _to -> {:ok, []}
    end)
  end
end
