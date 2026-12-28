defmodule TymeslotWeb.Dashboard.FixedDatesRegistrationCloseTest do
  @moduledoc """
  Where the dashboard edits fixed dates and tells the host about their
  registration: moving a date, its length or its registration close in the
  meeting-type form, the meeting type card's next open date (or the lack of
  one), and the meetings list marking a session whose registration has
  closed. Driven through the pages' own controls.
  """

  use TymeslotWeb.LiveCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :meeting_types
  @moduletag :live

  import Phoenix.LiveViewTest
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  setup :setup_dashboard_user

  setup %{user: user, profile: profile} do
    TestMocks.setup_all_mocks()
    profile |> Changeset.change(timezone: "Etc/UTC") |> Repo.update!()
    venue = insert(:venue, user: user, name: "Main Hall")

    meeting_type =
      insert(:meeting_type,
        user: user,
        name: "Introduction to X",
        duration_minutes: 90,
        max_participants: 10,
        fixed_dates: true,
        locations: [in_person_location([venue])]
      )

    %{meeting_type: meeting_type}
  end

  defp at(days, time), do: Date.utc_today() |> Date.add(days) |> DateTime.new!(time, "Etc/UTC")

  defp local(datetime), do: Calendar.strftime(datetime, "%Y-%m-%dT%H:%M")

  defp edit(conn, meeting_type) do
    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")

    view
    |> element("button[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
    |> render_click()

    view |> element("#meeting-type-form-tabs-tab-booking") |> render_click()
    view
  end

  defp edit_date(view, session, fields) do
    view
    |> element("[data-testid='edit-session-button'][phx-value-id='#{session.id}']")
    |> render_click()

    for {field, value} <- fields do
      view
      |> element("input[name='session_edit[#{field}]']")
      |> render_change(%{"session_edit" => %{field => value}})
    end

    view |> element("[data-testid='save-session-edit']") |> render_click()
  end

  defp move_close(view, session, value), do: edit_date(view, session, %{"closes_at" => value})

  defp plan!(meeting_type, starts_at) do
    {:ok, session} = PlannedSessions.add(meeting_type, meeting_type.user_id, starts_at)
    session
  end

  defp listed?(%{meeting_type: %{id: id, user_id: user_id}}),
    do: Enum.any?(MeetingTypes.get_public_meeting_types(user_id), &(&1.id == id))

  describe "the meeting-type form" do
    test "moves a date's registration close, and closes it at once", ctx do
      {:ok, session} =
        PlannedSessions.add(ctx.meeting_type, ctx.meeting_type.user_id, at(10, ~T[18:00:00]),
          registration_closes_at: at(2, ~T[12:00:00])
        )

      view = edit(ctx.conn, ctx.meeting_type)

      move_close(view, session, local(at(9, ~T[20:00:00])))

      assert Repo.reload!(session).registration_closes_at == at(9, ~T[20:00:00])
      refute has_element?(view, "[data-testid='edit-session']")
      assert has_element?(view, "[data-testid='planned-session']", "registration until")

      move_close(view, session, local(at(-1, ~T[12:00:00])))

      refute PlannedSessions.open?(Repo.reload!(session))
      assert has_element?(view, "[data-testid='session-registration-closed']")
    end

    # The picker posts a date with no time as it stands; it used to post
    # nothing, and the date was planned with registration open to the start.
    test "refuses to plan a date whose close has a day and no time, and says so", ctx do
      view = edit(ctx.conn, ctx.meeting_type)
      day = Date.utc_today() |> Date.add(10) |> Date.to_iso8601()
      close_day = Date.utc_today() |> Date.add(8) |> Date.to_iso8601()

      for {field, value} <- [{"date", day}, {"time", "18:00"}, {"closes_at", close_day}] do
        view
        |> element("input[name='session[#{field}]']")
        |> render_change(%{"session" => %{field => value}})
      end

      view |> element("[data-testid='add-session']") |> render_click()

      assert view |> element("[id^='new-session-closes-'][id$='-error']") |> render() =~
               "Add a time"

      assert PlannedSessions.list(ctx.meeting_type) == []
    end

    test "refuses to move a close to a day with no time, and keeps the old close", ctx do
      {:ok, session} =
        PlannedSessions.add(ctx.meeting_type, ctx.meeting_type.user_id, at(10, ~T[18:00:00]),
          registration_closes_at: at(2, ~T[12:00:00])
        )

      view = edit(ctx.conn, ctx.meeting_type)

      move_close(view, session, Date.utc_today() |> Date.add(5) |> Date.to_iso8601())

      assert view |> element("#edit-session-closes_at-#{session.id}-error") |> render() =~
               "Add a time"

      assert Repo.reload!(session).registration_closes_at == at(2, ~T[12:00:00])
    end

    test "refuses a close after the start and says why", ctx do
      {:ok, session} =
        PlannedSessions.add(ctx.meeting_type, ctx.meeting_type.user_id, at(10, ~T[18:00:00]))

      view = edit(ctx.conn, ctx.meeting_type)

      move_close(view, session, local(at(11, ~T[12:00:00])))

      assert has_element?(view, "[data-testid='edit-session']", "no later than")
      assert Repo.reload!(session).registration_closes_at == nil
    end
  end

  describe "moving a date" do
    test "moves it with everyone booked on it, who are told", ctx do
      {:ok, session} =
        PlannedSessions.add(ctx.meeting_type, ctx.meeting_type.user_id, at(10, ~T[18:00:00]))

      participant = insert(:participant, meeting: session, name: "Ada Lovelace")
      view = edit(ctx.conn, ctx.meeting_type)

      edit_date(view, session, %{
        "date" => Date.to_iso8601(Date.add(Date.utc_today(), 12)),
        "time" => "09:30"
      })

      moved = Repo.reload!(session)
      assert moved.start_time == at(12, ~T[09:30:00])
      assert moved.end_time == at(12, ~T[11:00:00])
      refute has_element?(view, "[data-testid='edit-session']")

      assert_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{
          "action" => "send_seat_session_moved",
          "meeting_id" => session.id,
          "participant_id" => participant.id
        }
      )
    end

    test "says when the new time is no longer available", ctx do
      {:ok, session} =
        PlannedSessions.add(ctx.meeting_type, ctx.meeting_type.user_id, at(10, ~T[18:00:00]))

      {:ok, _other} =
        PlannedSessions.add(ctx.meeting_type, ctx.meeting_type.user_id, at(12, ~T[09:00:00]))

      view = edit(ctx.conn, ctx.meeting_type)

      edit_date(view, session, %{
        "date" => Date.to_iso8601(Date.add(Date.utc_today(), 12)),
        "time" => "09:30"
      })

      assert has_element?(
               view,
               "[data-testid='edit-session']",
               "This time is no longer available"
             )

      assert Repo.reload!(session).start_time == at(10, ~T[18:00:00])
    end
  end

  describe "changing a date's length" do
    setup ctx do
      {:ok, session} =
        PlannedSessions.add(ctx.meeting_type, ctx.meeting_type.user_id, at(10, ~T[18:00:00]),
          duration_minutes: 60
        )

      %{session: session, participant: insert(:participant, meeting: session)}
    end

    defp notices(session) do
      all_enqueued(
        worker: Tymeslot.Workers.EmailWorker,
        args: %{"action" => "send_seat_session_moved", "meeting_id" => session.id}
      )
    end

    test "starts from the date's own length and tells everyone booked", ctx do
      view = edit(ctx.conn, ctx.meeting_type)

      view
      |> element("[data-testid='edit-session-button'][phx-value-id='#{ctx.session.id}']")
      |> render_click()

      assert has_element?(view, "input[name='session_edit[length]'][value='60']")

      assert has_element?(
               view,
               "[data-testid='edit-session']",
               "Changing the date, time or length emails the 1 person booked on it."
             )

      view
      |> element("input[name='session_edit[length]']")
      |> render_change(%{"session_edit" => %{"length" => "120"}})

      view |> element("[data-testid='save-session-edit']") |> render_click()

      refute has_element?(view, "[data-testid='edit-session']")
      changed = Repo.reload!(ctx.session)

      assert {changed.start_time, changed.end_time} ==
               {at(10, ~T[18:00:00]), at(10, ~T[20:00:00])}

      participant_id = ctx.participant.id
      assert [%{args: %{"participant_id" => ^participant_id}}] = notices(ctx.session)
    end

    test "says which lengths a date takes, and changes nothing", ctx do
      view = edit(ctx.conn, ctx.meeting_type)

      for length <- ["47", "an hour"] do
        edit_date(view, ctx.session, %{"length" => length})
        assert has_element?(view, "[data-testid='edit-session']", "Enter a length from 5 to 1440")

        view |> element("button[phx-click='discard_session_edit']") |> render_click()
      end

      assert Repo.reload!(ctx.session).end_time == ctx.session.end_time
    end

    test "blames the length, not the time, when it runs into another date", ctx do
      {:ok, _next} =
        PlannedSessions.add(ctx.meeting_type, ctx.meeting_type.user_id, at(10, ~T[19:30:00]))

      view = edit(ctx.conn, ctx.meeting_type)
      edit_date(view, ctx.session, %{"length" => "180"})

      assert has_element?(
               view,
               "[data-testid='edit-session']",
               "This date can't last that long at this time."
             )

      refute has_element?(view, "[data-testid='edit-session']", "no longer available")
      assert Repo.reload!(ctx.session).end_time == ctx.session.end_time
      assert notices(ctx.session) == []
    end

    test "keeps it when the field is emptied, and tells nobody", ctx do
      view = edit(ctx.conn, ctx.meeting_type)

      edit_date(view, ctx.session, %{"length" => "", "closes_at" => local(at(9, ~T[12:00:00]))})

      stored = Repo.reload!(ctx.session)
      assert stored.end_time == ctx.session.end_time
      assert stored.registration_closes_at == at(9, ~T[12:00:00])
      assert notices(ctx.session) == []
    end
  end

  describe "the meeting type card" do
    test "names the next date open for registration", ctx do
      {:ok, _session} =
        PlannedSessions.add(ctx.meeting_type, ctx.meeting_type.user_id, at(10, ~T[18:00:00]))

      {:ok, view, _html} = live(ctx.conn, ~p"/dashboard/meeting-settings")

      assert has_element?(view, "[data-testid='next-fixed-date']", "Next date:")
      refute has_element?(view, "[data-testid='no-open-dates']")
    end

    test "says when no date is open for registration", ctx do
      {:ok, session} =
        PlannedSessions.add(ctx.meeting_type, ctx.meeting_type.user_id, at(10, ~T[18:00:00]))

      {:ok, _closed} =
        PlannedSessions.set_registration_close(
          session,
          session.organizer_user_id,
          at(-1, ~T[12:00:00])
        )

      {:ok, view, _html} = live(ctx.conn, ~p"/dashboard/meeting-settings")

      assert has_element?(view, "[data-testid='no-open-dates']", "No open dates")
      refute has_element?(view, "[data-testid='next-fixed-date']")
    end

    test "names the first date with a seat left, not a full one before it", ctx do
      full = plan!(ctx.meeting_type, at(10, ~T[18:00:00]))
      plan!(ctx.meeting_type, at(11, ~T[09:00:00]))
      insert_list(full.capacity, :participant, meeting: full)

      {:ok, view, _html} = live(ctx.conn, ~p"/dashboard/meeting-settings")

      assert has_element?(view, "[data-testid='next-fixed-date']", "9:00 AM")
      refute has_element?(view, "[data-testid='next-fixed-date']", "6:00 PM")
    end

    test "says no date is open once all are full, as the booking page leaves it out", ctx do
      session = plan!(ctx.meeting_type, at(10, ~T[18:00:00]))
      assert listed?(ctx)

      insert_list(session.capacity, :participant, meeting: session)
      refute listed?(ctx)

      {:ok, view, _html} = live(ctx.conn, ~p"/dashboard/meeting-settings")

      assert has_element?(view, "[data-testid='no-open-dates']", "No open dates")
      refute has_element?(view, "[data-testid='next-fixed-date']")
      assert render(view) =~ "open for registration with a seat left"
    end
  end

  describe "the meetings list" do
    test "offers no reschedule request for a session, which moves from its type", ctx do
      {:ok, session} =
        PlannedSessions.add(ctx.meeting_type, ctx.meeting_type.user_id, at(10, ~T[18:00:00]))

      insert(:participant, meeting: session, name: "Ada Lovelace")

      {:ok, view, _html} = live(ctx.conn, ~p"/dashboard/meetings")

      button = "button[id^='reschedule-meeting-'][aria-disabled='true']"
      assert has_element?(view, button)
      refute has_element?(view, "button[phx-click='show_reschedule_modal']")

      [describedby] =
        view
        |> element(button)
        |> render()
        |> Floki.parse_fragment!()
        |> Floki.attribute("aria-describedby")

      assert has_element?(
               view,
               "##{describedby}[role='tooltip']",
               "Move a fixed date from its meeting type"
             )
    end

    test "marks an upcoming session whose registration has closed", ctx do
      {:ok, session} =
        PlannedSessions.add(ctx.meeting_type, ctx.meeting_type.user_id, at(10, ~T[18:00:00]))

      insert(:participant, meeting: session, name: "Ada Lovelace")

      {:ok, view, _html} = live(ctx.conn, ~p"/dashboard/meetings")
      refute has_element?(view, "[data-testid='registration-closed-badge']")

      {:ok, _closed} =
        PlannedSessions.set_registration_close(
          session,
          session.organizer_user_id,
          at(-1, ~T[12:00:00])
        )

      {:ok, view, _html} = live(ctx.conn, ~p"/dashboard/meetings")

      assert has_element?(
               view,
               "[data-testid='registration-closed-badge']",
               "Registration closed"
             )
    end
  end
end
