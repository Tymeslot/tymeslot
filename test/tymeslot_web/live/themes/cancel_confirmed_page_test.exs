defmodule TymeslotWeb.Live.Themes.CancelConfirmedPageTest do
  @moduledoc """
  The page a booker lands on after cancelling says the meeting is cancelled,
  so it opens only for a meeting that is. Its address opened for any other
  meeting leads to that meeting's cancel page, which offers the cancellation
  or says why there is none.
  """
  use TymeslotWeb.LiveCase, async: true

  @moduletag :bookings
  @moduletag :themes
  @moduletag :integration

  import Tymeslot.Factory

  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  setup do
    TestMocks.setup_all_mocks()

    user = insert(:user)
    insert(:profile, user: user, username: "cancel-host", booking_theme: "1")
    %{user: user}
  end

  defp meeting(user, attrs) do
    start = DateTime.add(DateTime.utc_now(:second), 3, :day)

    defaults = [
      organizer_user: user,
      organizer_user_id: user.id,
      start_time: start,
      end_time: DateTime.add(start, 30, :minute),
      duration: 30
    ]

    insert(:meeting, Keyword.merge(defaults, attrs))
  end

  defp page(meeting, action), do: "/cancel-host/meeting/#{meeting.uid}/#{action}"

  defp mount_redirect(conn, path) do
    assert {:error, {:redirect, %{to: to}}} = live(conn, path)
    to
  end

  describe "for a meeting that is not cancelled" do
    for status <- [:confirmed, :pending] do
      @tag :capture_log
      test "a #{status} one leads to its cancel page", %{conn: conn, user: user} do
        meeting = meeting(user, status: unquote(status))

        assert mount_redirect(conn, page(meeting, "cancel-confirmed")) == page(meeting, "cancel")

        {:ok, view, _html} = live(conn, page(meeting, "cancel"))
        assert has_element?(view, "[data-testid='cancel-meeting']")
        assert Repo.reload!(meeting).status == unquote(status)
      end
    end

    test "one that has taken place leads on to the host's page with the reason", %{
      conn: conn,
      user: user
    } do
      start = DateTime.add(DateTime.utc_now(:second), -2, :day)

      meeting =
        meeting(user,
          status: :confirmed,
          start_time: start,
          end_time: DateTime.add(start, 30, :minute)
        )

      cancel_page = mount_redirect(conn, page(meeting, "cancel-confirmed"))

      assert {:error, {:redirect, %{to: "/cancel-host", flash: flash}}} = live(conn, cancel_page)
      assert flash["error"] =~ "occurred"
    end
  end

  describe "straight after cancelling" do
    @tag :capture_log
    test "a booking is shown as cancelled", %{conn: conn, user: user} do
      cancel_and_follow(conn, meeting(user, status: :confirmed))
    end

    @tag :capture_log
    test "a withdrawn request is shown as cancelled", %{conn: conn, user: user} do
      cancel_and_follow(
        conn,
        meeting(user,
          status: :pending,
          approval_requested_at: DateTime.utc_now(:second),
          approval_deadline_at: DateTime.add(DateTime.utc_now(:second), 1, :day)
        )
      )
    end

    @tag :capture_log
    test "one session of a series is shown as cancelled, and the rest stand", %{
      conn: conn,
      user: user
    } do
      series = insert(:booking_series, organizer_user: user)

      [first, second] =
        for position <- 1..2 do
          start = DateTime.add(DateTime.utc_now(:second), 7 * position, :day)

          meeting(user,
            status: :confirmed,
            series_id: series.id,
            series_position: position,
            start_time: start,
            end_time: DateTime.add(start, 30, :minute)
          )
        end

      cancel_and_follow(conn, first)
      assert Repo.reload!(second).status == :confirmed
    end
  end

  defp cancel_and_follow(conn, %MeetingSchema{} = meeting) do
    {:ok, view, _html} = live(conn, page(meeting, "cancel"))

    assert {:error, {:redirect, %{to: to}}} =
             view |> element("[data-testid='cancel-meeting']") |> render_click()

    assert to == page(meeting, "cancel-confirmed")

    {:ok, confirmed, _html} = live(conn, to)
    assert has_element?(confirmed, "h1", "Meeting Cancelled")
    assert Repo.reload!(meeting).status == :cancelled
  end
end
