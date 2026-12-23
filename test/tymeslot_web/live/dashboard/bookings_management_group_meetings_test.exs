defmodule TymeslotWeb.Dashboard.BookingsManagementGroupMeetingsTest do
  @moduledoc """
  LiveView coverage for group-meeting participants on the dashboard meetings
  list — the organiser-facing "N/M seats taken" badge and the Participants
  panel, split out from `BookingsManagementTest` to keep that module under
  the large-module line limit.
  """

  use TymeslotWeb.LiveCase, async: true
  @moduletag :meetings
  @moduletag :live

  import Tymeslot.Factory
  import Tymeslot.AuthTestHelpers

  alias Plug.Test
  alias Tymeslot.Emails.AppointmentBuilder
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.GuestSchema
  alias Tymeslot.Repo

  setup %{conn: conn} do
    user = insert(:user, onboarding_completed_at: DateTime.utc_now())
    profile = insert(:profile, user: user)

    conn = conn |> Test.init_test_session(%{}) |> fetch_session()
    conn = log_in_user(conn, user)
    {:ok, conn: conn, user: user, profile: profile}
  end

  describe "Group meetings" do
    test "shows the seats-taken badge and live participants only",
         %{conn: conn, user: user} do
      meeting_type = insert(:meeting_type, user: user, max_participants: 10)

      meeting =
        insert(:meeting,
          organizer_user: user,
          organizer_email: user.email,
          meeting_type_ref: meeting_type,
          capacity: 10
        )

      insert(:participant,
        meeting: meeting,
        name: "Ada Lovelace",
        email: "ada@example.com"
      )

      insert(:participant,
        meeting: meeting,
        name: "Grace Hopper",
        email: "grace@example.com"
      )

      insert(:participant,
        meeting: meeting,
        name: "Left Early",
        email: "left@example.com",
        cancelled_at: DateTime.utc_now(:second)
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")

      html = render(view)
      assert html =~ "2/10 seats taken"
      assert html =~ "Ada Lovelace"
      assert html =~ "ada@example.com"
      assert html =~ "Grace Hopper"
      refute html =~ "Left Early"
    end

    test "counts a booker's guests as seats, matching the public booking page",
         %{conn: conn, user: user} do
      meeting_type = insert(:meeting_type, user: user, max_participants: 10)

      meeting =
        insert(:meeting,
          organizer_user: user,
          organizer_email: user.email,
          meeting_type_ref: meeting_type,
          capacity: 10
        )

      booker = insert(:participant, meeting: meeting, name: "Ada Lovelace")
      {:ok, _guests} = Guests.create_for_participant(meeting.id, booker.id, ["plus-one@e.com"])

      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")

      # One booker who brought a guest occupies two of the ten seats.
      assert render(view) =~ "2/10 seats taken"
    end

    test "says how many people a booker brings by number, and counts them as seats",
         %{conn: conn, user: user} do
      meeting_type =
        insert(:meeting_type, user: user, max_participants: 10, guest_mode: :number)

      meeting =
        insert(:meeting,
          organizer_user: user,
          organizer_email: user.email,
          meeting_type_ref: meeting_type,
          capacity: 10
        )

      insert(:participant, meeting: meeting, name: "Ada Lovelace", unnamed_guests: 3)
      insert(:participant, meeting: meeting, name: "Grace Hopper")

      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")

      assert render(view) =~ "5/10 seats taken"

      # Only the booker with companions gets a pill.
      assert view |> element(~s([data-testid="participant-people"])) |> render() =~ "4 people"
    end

    test "the cancel and reschedule dialogs count the people booked, as the emails do",
         %{conn: conn, user: user} do
      meeting_type =
        insert(:meeting_type, user: user, max_participants: 10, guest_mode: :number)

      meeting =
        insert(:meeting,
          organizer_user: user,
          organizer_email: user.email,
          meeting_type_ref: meeting_type,
          capacity: 10
        )

      # One booking for four people by number, one for two by address, and one
      # given up, which counts for nobody.
      insert(:participant, meeting: meeting, name: "Ada Lovelace", unnamed_guests: 3)
      booker = insert(:participant, meeting: meeting, name: "Grace Hopper")
      {:ok, _guests} = Guests.create_for_participant(meeting.id, booker.id, ["plus-one@e.com"])

      insert(:participant,
        meeting: meeting,
        unnamed_guests: 2,
        cancelled_at: DateTime.utc_now(:second)
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")

      view |> element("button[phx-click*='show_cancel_modal']") |> render_click()
      assert render(view) =~ "cancel this group meeting with 6 participants"

      assert %{attendee_name: "6 participants"} =
               AppointmentBuilder.for_organizer_of_group(meeting)

      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")
      view |> element("button[phx-click*='show_reschedule_modal']") |> render_click()
      assert render(view) =~ "request to the 6 participants of this group meeting"
    end

    test "hides the guests of a booker who gave up their seat", %{conn: conn, user: user} do
      meeting_type = insert(:meeting_type, user: user, max_participants: 10)

      meeting =
        insert(:meeting,
          organizer_user: user,
          organizer_email: user.email,
          meeting_type_ref: meeting_type,
          capacity: 10
        )

      stayer = insert(:participant, meeting: meeting, name: "Ada Lovelace")

      {:ok, _kept} =
        Guests.create_for_participant(meeting.id, stayer.id, ["still-coming@example.com"])

      leaver =
        insert(:participant,
          meeting: meeting,
          name: "Left Early",
          cancelled_at: DateTime.utc_now(:second)
        )

      {:ok, _gone} =
        Guests.create_for_participant(meeting.id, leaver.id, ["not-coming@example.com"])

      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")

      html = render(view)
      assert html =~ "still-coming@example.com"
      refute html =~ "not-coming@example.com"
      assert html =~ "2/10 seats taken"
    end

    test "names the card after the meeting type and omits the empty attendee email",
         %{conn: conn, user: user} do
      meeting_type =
        insert(:meeting_type, user: user, max_participants: 4, name: "Group Workshop")

      meeting =
        insert(:meeting,
          organizer_user: user,
          organizer_email: user.email,
          meeting_type_ref: meeting_type,
          capacity: 4,
          # Snapshotted onto the meeting row at booking time, like `capacity`
          # — see `create_group.ex`'s `group_meeting_attrs/2`.
          title: meeting_type.name,
          attendee_name: nil,
          attendee_email: nil
        )

      insert(:participant, meeting: meeting, name: "Ada Lovelace", email: "ada@example.com")

      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")

      html = render(view)
      assert html =~ "Group Workshop"
      refute html =~ "Attendee Email"
    end

    test "renders the snapshotted capacity, not the meeting type, when the meeting type was deleted",
         %{conn: conn, user: user} do
      meeting_type = insert(:meeting_type, user: user, max_participants: 10)

      meeting =
        insert(:meeting,
          organizer_user: user,
          organizer_email: user.email,
          meeting_type_ref: meeting_type,
          capacity: 4,
          title: meeting_type.name,
          attendee_name: nil,
          attendee_email: nil
        )

      # meetings.meeting_type_id is on_delete: :nilify_all — deleting the
      # meeting type must not take the dashboard list down with it.
      Repo.delete!(meeting_type)

      insert(:participant, meeting: meeting, name: "Ada Lovelace", email: "ada@example.com")

      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")

      html = render(view)
      assert html =~ "1/4 seats taken"
      assert html =~ meeting.title
    end

    test "solo meetings show neither badge nor participant list", %{conn: conn, user: user} do
      insert(:meeting,
        organizer_user: user,
        organizer_email: user.email,
        attendee_name: "Solo Booker"
      )

      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")

      html = render(view)
      assert html =~ "Solo Booker"
      refute html =~ "participants"
      refute html =~ "Participants"
    end

    test "a group card keeps the time range on one line",
         %{conn: conn, user: user} do
      meeting_type = insert(:meeting_type, user: user, max_participants: 3)

      meeting =
        insert(:meeting,
          organizer_user: user,
          organizer_email: user.email,
          meeting_type_ref: meeting_type,
          capacity: 3
        )

      insert(:participant, meeting: meeting, name: "Ada Lovelace")

      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")

      # The range is joined with non-breaking spaces, so it never wraps
      # mid-range however narrow the date tile is.
      assert has_element?(view, "[data-testid='meeting-date-time']", "\u00A0– ")
    end
  end

  describe "Cancelled group meetings" do
    setup %{user: user} do
      meeting_type = insert(:meeting_type, user: user, max_participants: 3)
      cancelled_at = DateTime.utc_now(:second)

      meeting =
        insert(:meeting,
          organizer_user: user,
          organizer_email: user.email,
          meeting_type_ref: meeting_type,
          capacity: 3,
          status: :cancelled,
          cancelled_at: cancelled_at
        )

      {:ok, meeting: meeting, cancelled_at: cancelled_at}
    end

    defp cancelled_tab(conn) do
      {:ok, view, _html} = live(conn, ~p"/dashboard/meetings")
      view |> element("button[phx-value-filter='cancelled']") |> render_click()
      view
    end

    test "say who was still booked, and who had released their spot",
         %{conn: conn, meeting: meeting, cancelled_at: cancelled_at} do
      insert(:participant, meeting: meeting, name: "Ada Lovelace")
      insert(:participant, meeting: meeting, name: "Grace Hopper")

      insert(:participant,
        meeting: meeting,
        name: "Left Early",
        cancelled_at: DateTime.add(cancelled_at, -3600)
      )

      view = cancelled_tab(conn)

      badge = view |> element("[data-testid='group-seats-badge']") |> render()
      assert badge =~ "2 people were booked"
      refute badge =~ "seats taken"

      assert render(view) =~ "Ada Lovelace"
      assert render(view) =~ "Grace Hopper"
      assert view |> element("li", "Left Early") |> render() =~ "Left this slot"
      refute view |> element("li", "Ada Lovelace") |> render() =~ "Left this slot"
    end

    test "count the guests who were coming, not those of a released spot",
         %{conn: conn, meeting: meeting, cancelled_at: cancelled_at} do
      insert(:participant, meeting: meeting, name: "Ada Lovelace", unnamed_guests: 3)

      left =
        insert(:participant,
          meeting: meeting,
          name: "Left Early",
          unnamed_guests: 2,
          cancelled_at: DateTime.add(cancelled_at, -3600)
        )

      Repo.insert!(%GuestSchema{
        meeting_id: meeting.id,
        participant_id: left.id,
        email: "left-guest@example.com",
        invited_by: :booker
      })

      view = cancelled_tab(conn)

      assert view |> element("[data-testid='group-seats-badge']") |> render() =~
               "4 people were booked"
    end

    test "say so when every spot had been released", %{conn: conn, meeting: meeting} do
      insert(:participant,
        meeting: meeting,
        name: "Erin",
        cancelled_at: DateTime.utc_now(:second)
      )

      view = cancelled_tab(conn)

      assert view |> element("[data-testid='group-seats-badge']") |> render() =~
               "Every spot was released"

      assert has_element?(view, "[data-testid='participant-released']")
    end
  end
end
