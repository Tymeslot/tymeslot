defmodule TymeslotWeb.BookingPageReturnLinksTest do
  @moduledoc """
  A guest who booked through one of the host's booking pages is sent back
  to that page from the meeting's pages, as the meeting's emails send them:
  after cancelling, after keeping the meeting, and to pick a new time. A
  guest has no session, so "/" would land them on the host's sign-in page.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :scheduling
  @moduletag :bookings
  @moduletag :integration

  import Mox
  import Phoenix.LiveViewTest
  import Tymeslot.Factory
  import TymeslotWeb.LiveNavigationHelpers, only: [live_targets: 1]

  alias Ecto.Changeset
  alias Ecto.UUID
  alias Tymeslot.BookingPages
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()

    user = insert(:user)
    profile = insert(:profile, user: user, username: "ben", timezone: "Etc/UTC")
    listed = insert(:meeting_type, user: user, name: "Beratung")

    %{user: user, profile: profile, listed: listed}
  end

  # The page `theme_id` draws, listing `listed`, and a meeting booked
  # through it.
  defp booked_through_page(%{user: user, profile: profile, listed: listed}, theme_id) do
    page = insert(:booking_page, profile: profile, slug: "espanol", booking_theme: theme_id)
    :ok = BookingPages.set_meeting_type(page, listed.id, true)

    meeting =
      insert(:meeting,
        organizer_user: user,
        organizer_user_id: user.id,
        organizer_name: user.name,
        attendee_timezone: "Etc/UTC",
        status: :confirmed,
        booking_page_id: page.id
      )

    {page, meeting}
  end

  # A meeting of a private type, booked at the type's own address in the look
  # of `theme_id`.
  defp booked_privately(%{user: user, profile: profile}, theme_id) do
    profile |> Changeset.change(booking_theme: theme_id) |> Repo.update!()
    private = insert(:meeting_type, user: user, name: "Coaching", is_private: true)

    insert(:meeting,
      organizer_user: user,
      organizer_user_id: user.id,
      organizer_name: user.name,
      attendee_timezone: "Etc/UTC",
      status: :confirmed,
      meeting_type_id: private.id
    )
  end

  # Each theme words and marks its link its own way; all of them carry the
  # meeting being moved in the path they lead to.
  @choose_new_time "a[href*='reschedule_meeting_uid']"

  # A plain link: the meeting pages and the booking pages are in different
  # live sessions, which live navigation cannot cross.
  defp click_navigation(view, selector, text \\ nil) do
    assert {:error, {:redirect, %{to: to}}} =
             view |> element(selector, text) |> render_click()

    to
  end

  # Quill, Rhythm, and the fixture theme drawn by the shared default pages.
  for theme_id <- ["1", "2", "99"] do
    describe "on theme #{theme_id}" do
      @describetag theme_id: theme_id

      @tag :capture_log
      test "after cancelling, \"Schedule a New Meeting\" leads back to the booking page",
           %{conn: conn, theme_id: theme_id} = context do
        {_page, meeting} = booked_through_page(context, theme_id)

        {:ok, view, _html} = live(conn, ~p"/ben/meeting/#{meeting.uid}/cancel")

        assert {:error, {:redirect, %{to: confirmed_path}}} =
                 view |> element("[data-testid='cancel-meeting']") |> render_click()

        assert Repo.get!(MeetingSchema, meeting.id).status == :cancelled

        {:ok, confirmed, _html} = live(conn, confirmed_path)

        assert click_navigation(confirmed, "a", "Schedule a New Meeting") == "/ben/espanol"
      end

      @tag :capture_log
      test "after keeping the meeting, \"Done\" leads back to the booking page",
           %{conn: conn, theme_id: theme_id} = context do
        {_page, meeting} = booked_through_page(context, theme_id)

        {:ok, view, _html} = live(conn, ~p"/ben/meeting/#{meeting.uid}/cancel")
        view |> element("[data-testid='keep-meeting']") |> render_click()

        assert click_navigation(view, "a", "Done") == "/ben/espanol"
      end

      @tag :capture_log
      test "rescheduling restarts the booking on the booking page",
           %{conn: conn, theme_id: theme_id} = context do
        {_page, meeting} = booked_through_page(context, theme_id)

        {:ok, view, _html} = live(conn, ~p"/ben/meeting/#{meeting.uid}/reschedule")

        assert click_navigation(view, @choose_new_time) ==
                 "/ben/espanol?locale=en&reschedule_meeting_uid=#{meeting.uid}"
      end

      # The host's own page does not list a private type.
      @tag :capture_log
      test "a private type's guest is sent back to its own address",
           %{conn: conn, theme_id: theme_id} = context do
        meeting = booked_privately(context, theme_id)

        {:ok, cancel, _html} = live(conn, ~p"/ben/meeting/#{meeting.uid}/cancel")
        cancel |> element("[data-testid='keep-meeting']") |> render_click()
        assert click_navigation(cancel, "a", "Done") == "/ben/coaching"

        {:ok, cancel, _html} = live(conn, ~p"/ben/meeting/#{meeting.uid}/cancel")

        assert {:error, {:redirect, %{to: confirmed_path}}} =
                 cancel |> element("[data-testid='cancel-meeting']") |> render_click()

        {:ok, confirmed, _html} = live(conn, confirmed_path)

        assert click_navigation(confirmed, "a", "Schedule a New Meeting") == "/ben/coaching"
      end

      # LiveView writes the whole target of a live link it cannot follow to
      # the log, and a reschedule link carries the uid that moves the meeting.
      @tag :capture_log
      test "no meeting page holds a live link out of its live session",
           %{conn: conn, theme_id: theme_id} = context do
        {_page, meeting} = booked_through_page(context, theme_id)

        {:ok, _view, reschedule} = live(conn, ~p"/ben/meeting/#{meeting.uid}/reschedule")
        assert reschedule =~ "reschedule_meeting_uid"

        {:ok, view, cancel} = live(conn, ~p"/ben/meeting/#{meeting.uid}/cancel")
        kept = view |> element("[data-testid='keep-meeting']") |> render_click()

        {:ok, view, _html} = live(conn, ~p"/ben/meeting/#{meeting.uid}/cancel")

        assert {:error, {:redirect, %{to: confirmed_path}}} =
                 view |> element("[data-testid='cancel-meeting']") |> render_click()

        {:ok, _view, confirmed} = live(conn, confirmed_path)

        assert Enum.flat_map([reschedule, cancel, kept, confirmed], &live_targets/1) == []
      end
    end
  end

  # A page that lists nothing is a draft: no guest can book there, so the
  # buttons lead to the host's own page, as the emails do.
  @tag :capture_log
  test "a draft booking page sends the guest to the host's own page instead",
       %{conn: conn, listed: listed} = context do
    {page, meeting} = booked_through_page(context, "1")
    :ok = BookingPages.set_meeting_type(page, listed.id, false)

    {:ok, view, _html} = live(conn, ~p"/ben/meeting/#{meeting.uid}/reschedule")

    assert click_navigation(view, @choose_new_time) ==
             "/ben?locale=en&reschedule_meeting_uid=#{meeting.uid}"

    {:ok, cancel, _html} = live(conn, ~p"/ben/meeting/#{meeting.uid}/cancel")
    cancel |> element("[data-testid='keep-meeting']") |> render_click()

    assert click_navigation(cancel, "a", "Done") == "/ben"
  end

  test "an unknown meeting sends the guest to the host's booking page", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/ben", flash: %{"error" => _message}}}} =
             live(conn, ~p"/ben/meeting/#{UUID.generate()}/cancel-confirmed")
  end
end
