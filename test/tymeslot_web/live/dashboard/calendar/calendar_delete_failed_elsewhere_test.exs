defmodule TymeslotWeb.Dashboard.Calendar.CalendarDeleteFailedElsewhereTest do
  @moduledoc """
  A delete made on the calendar runs in a job, by when the organiser may have
  left the calendar. One that fails, or leaves something behind, is told on
  the page they are on now, whichever that is
  (`Tymeslot.CalendarGrid.WriteReports`), and shown there once.
  """

  use TymeslotWeb.LiveCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :live

  import Tymeslot.Factory, only: [insert: 2]
  import Tymeslot.TestHelpers.Eventually
  import TymeslotWeb.CalendarSurfaceHelpers
  import TymeslotWeb.CalendarSurfaceWriteHelpers, only: [kill: 1, settled: 1]

  alias Tymeslot.CalendarMock
  alias Tymeslot.Workers.CalendarEventDeleteWorker

  @failed "Failed to delete event"
  @queued "Delete failed - queued to retry on next sync"
  @not_told "Attendees have not been notified."

  setup %{conn: conn} do
    context = owner(conn)

    dentist =
      event(context.integration, "work", "Dentist", ~U[2026-10-15 14:00:00Z], 30,
        attendees: [%{"email" => "ada@example.com"}]
      )

    {:ok, lv, _html} = live(context.conn, ~p"/dashboard/calendar")
    Map.merge(context, %{lv: lv, dentist: dentist})
  end

  # Deletes the event, telling its guest or not.
  defp delete_event(lv, dentist, button) do
    lv
    |> element("#calendar-canvas")
    |> render_hook("calendar:delete", %{"id" => "event-#{dentist.id}"})

    lv |> element(button) |> render_click()
  end

  defp run_delete(answer) do
    Mox.stub(CalendarMock, :delete_event, fn _uid, _context, _opts -> answer end)

    [job] = all_enqueued(worker: CalendarEventDeleteWorker)
    assert CalendarEventDeleteWorker.perform(job) == :ok
  end

  defp times_told(lv, text) do
    settled(lv)
    lv |> render() |> String.split(text) |> length() |> Kernel.-(1)
  end

  describe "a delete the calendar refuses after the organiser moved on" do
    for path <- ["/dashboard/analytics", "/dashboard/account", "/dashboard/calendar"] do
      test "is told once on #{path}, opened since", %{conn: conn, lv: lv, dentist: dentist} do
        delete_event(lv, dentist, "#calendar-delete-quietly")
        kill(lv)
        {:ok, page, _html} = live(conn, unquote(path))
        assert times_told(page, @failed) == 0

        run_delete({:error, :unauthorized})

        assert times_told(page, @failed) == 1
      end
    end

    test "is told once on another section of the dashboard, and on no other page", %{
      conn: conn,
      lv: lv,
      dentist: dentist
    } do
      delete_event(lv, dentist, "#calendar-delete-quietly")
      render_patch(lv, ~p"/dashboard/overview")
      {:ok, other_tab, _html} = live(conn, ~p"/dashboard/account")

      run_delete({:error, :unauthorized})

      assert times_told(lv, @failed) == 1
      assert times_told(other_tab, @failed) == 0
    end

    test "waits for the next page when none is open yet", %{conn: conn, lv: lv, dentist: dentist} do
      delete_event(lv, dentist, "#calendar-delete-quietly")
      kill(lv)
      run_delete({:error, :unauthorized})

      {:ok, page, _html} = live(conn, ~p"/dashboard/account")

      eventually(fn -> assert times_told(page, @failed) == 1 end)
    end
  end

  # Only a CalDAV calendar's refused delete is queued for its next sync.
  describe "a delete queued for the next sync after the organiser moved on" do
    setup %{conn: conn, user: user} do
      caldav =
        insert(:calendar_integration,
          user: user,
          provider: "caldav",
          is_active: true,
          calendar_paths: ["/cal/"],
          calendar_list: [
            %{"id" => "/cal/", "path" => "/cal/", "name" => "Cal", "selected" => true}
          ]
        )

      review =
        event(caldav, "/cal/", "Review", ~U[2026-10-15 16:00:00Z], 30,
          provider: "caldav",
          provider_event_id: "/cal/review.ics",
          attendees: [%{"email" => "ada@example.com"}]
        )

      {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
      %{lv: lv, review: review}
    end

    test "says its guests have not been told", %{conn: conn, lv: lv, review: review} do
      delete_event(lv, review, "#calendar-delete-notify")
      kill(lv)
      {:ok, page, _html} = live(conn, ~p"/dashboard/account")

      run_delete({:error, :forbidden})

      assert times_told(page, "#{@queued}. #{@not_told}") == 1
    end

    test "does not mention the guests when it was to tell nobody", %{
      conn: conn,
      lv: lv,
      review: review
    } do
      delete_event(lv, review, "#calendar-delete-quietly")
      kill(lv)
      {:ok, page, _html} = live(conn, ~p"/dashboard/account")

      run_delete({:error, :forbidden})

      assert times_told(page, @queued) == 1
      assert times_told(page, @not_told) == 0
    end
  end

  test "a delete that lands after the organiser moved on says nothing", %{
    conn: conn,
    lv: lv,
    dentist: dentist
  } do
    delete_event(lv, dentist, "#calendar-delete-quietly")
    kill(lv)
    {:ok, page, _html} = live(conn, ~p"/dashboard/account")

    run_delete(:ok)

    settled(page)
    refute has_element?(page, "#app-flash-group-error")
    refute has_element?(page, "#app-flash-group-warning")
    refute has_element?(page, "#app-flash-group-info")
  end

  test "a delete refused while its calendar is on screen is told there alone", %{
    conn: conn,
    lv: lv,
    dentist: dentist
  } do
    {:ok, other_tab, _html} = live(conn, ~p"/dashboard/account")
    delete_event(lv, dentist, "#calendar-delete-quietly")

    run_delete({:error, :unauthorized})

    assert times_told(lv, @failed) == 1
    assert times_told(other_tab, @failed) == 0
  end
end
