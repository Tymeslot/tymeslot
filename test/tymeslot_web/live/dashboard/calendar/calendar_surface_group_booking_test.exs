defmodule TymeslotWeb.Dashboard.Calendar.CalendarSurfaceGroupBookingTest do
  @moduledoc """
  A group booking's preview on the calendar: how many of its seats are
  taken, counting a booker's guests as the meetings list does, beside why
  it cannot be changed from the calendar. A one-to-one booking counts none.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :calendar
  @moduletag :meetings
  @moduletag :live

  import Tymeslot.Factory
  import TymeslotWeb.CalendarSurfaceHelpers

  alias Tymeslot.Repo

  setup %{conn: conn}, do: owner(conn)

  defp open(lv, id),
    do: lv |> element("#calendar-canvas") |> render_hook("calendar:open", %{"id" => id})

  defp meeting(user, attrs),
    do:
      insert(
        :meeting,
        [
          organizer_user: user,
          organizer_user_id: user.id,
          start_time: ~U[2026-10-16 10:00:00Z],
          end_time: ~U[2026-10-16 11:00:00Z]
        ] ++ attrs
      )

  test "the preview says how many seats are taken, and why it is locked", %{
    conn: conn,
    user: user
  } do
    group = meeting(user, capacity: 3)
    insert(:participant, meeting: group)
    insert(:participant, meeting: group)

    {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
    open(lv, "booking-#{group.id}")

    assert has_element?(lv, "#calendar-preview-seats", "2/3 seats taken")
    assert has_element?(lv, "#calendar-preview-locked")
  end

  describe "a date of a package someone has booked" do
    @refusal "This date belongs to a package people have booked. Move it, or cancel each booking."
    @held "Someone is booking the package this date belongs to right now. Move it, or try again later."

    # Two dates, the second booked, or only held for someone still paying
    # with `:seat_hold`: `{empty, booked}`.
    defp booked_package(user, integration, seat \\ :participant) do
      type =
        insert(:meeting_type,
          user: user,
          max_participants: 3,
          fixed_dates: true,
          series_mode: :package
        )

      [empty, booked] =
        for day <- [16, 17] do
          start_time = DateTime.new!(Date.new!(2026, 10, day), ~T[10:00:00])

          insert(:group_meeting,
            organizer_user: user,
            meeting_type_ref: type,
            planned: true,
            start_time: start_time,
            end_time: DateTime.add(start_time, 1, :hour),
            calendar_integration_id: integration.id,
            provider_event_id: "package-date-#{day}"
          )
        end

      insert(seat, meeting: booked)
      {empty, booked}
    end

    test "opens no cancel dialog from the preview, and says why", ctx do
      {_empty, booked} = booked_package(ctx.user, ctx.integration)
      {:ok, lv, _html} = live(ctx.conn, ~p"/dashboard/calendar")
      open(lv, "booking-#{booked.id}")
      lv |> element("#calendar-preview-cancel") |> render_click()

      assert render(lv) =~ @refusal
      refute has_element?(lv, "#cancel-meeting-modal form")
      assert Repo.reload!(booked).status == :confirmed
    end

    test "says someone is booking it while they are only paying", ctx do
      {_empty, held} = booked_package(ctx.user, ctx.integration, :seat_hold)
      {:ok, lv, _html} = live(ctx.conn, ~p"/dashboard/calendar")
      open(lv, "booking-#{held.id}")
      lv |> element("#calendar-preview-cancel") |> render_click()

      assert render(lv) =~ @held
      refute render(lv) =~ @refusal
      refute has_element?(lv, "#cancel-meeting-modal form")
    end

    # The grid shows a date as the booking, not its calendar event, so only
    # a grid loaded before the event was known as the date's can ask.
    for {seat, words} <- [participant: @refusal, seat_hold: @held] do
      test "is not deleted by its calendar event either, with a #{seat}", ctx do
        copy =
          event(ctx.integration, "work", "Pottery", ~U[2026-10-16 10:00:00Z], 60,
            provider_event_id: "package-date-16"
          )

        {:ok, lv, _html} = live(ctx.conn, ~p"/dashboard/calendar")
        {empty, _booked} = booked_package(ctx.user, ctx.integration, unquote(seat))

        lv
        |> element("#calendar-canvas")
        |> render_hook("calendar:delete", %{"id" => "event-#{copy.id}"})

        if has_element?(lv, "#calendar-delete-notify"),
          do: lv |> element("#calendar-delete-notify") |> render_click()

        assert render(lv) =~ unquote(words)
        refute has_element?(lv, "#calendar-undo")
        assert Repo.reload!(empty).status == :confirmed
      end
    end
  end

  test "a one-to-one booking has no seat count", %{conn: conn, user: user} do
    solo = meeting(user, [])

    {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
    open(lv, "booking-#{solo.id}")

    assert has_element?(lv, "#calendar-preview")
    refute has_element?(lv, "#calendar-preview-seats")
    refute has_element?(lv, "#calendar-preview-people")
  end

  test "a one-to-one booking says how many people it is for", %{conn: conn, user: user} do
    solo = meeting(user, unnamed_guests: 3)

    {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
    open(lv, "booking-#{solo.id}")

    assert has_element?(lv, "#calendar-preview-people", "4 people")
  end
end
