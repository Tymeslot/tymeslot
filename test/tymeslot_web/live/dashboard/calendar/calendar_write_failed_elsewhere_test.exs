defmodule TymeslotWeb.Dashboard.Calendar.CalendarWriteFailedElsewhereTest do
  @moduledoc """
  A calendar write that fails once the organiser has left for a page with a
  LiveView of its own (Analytics, Account), or reloaded, is told on the page
  they are on now (`Tymeslot.CalendarGrid.WriteReports`): once, whatever else
  they have open, and never while the calendar that made it is there to say
  so itself.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :calendar
  @moduletag :live

  import Tymeslot.Factory, only: [insert: 2]
  import Tymeslot.TestHelpers.Eventually
  import TymeslotWeb.CalendarSurfaceHelpers
  import TymeslotWeb.CalendarSurfaceWriteHelpers

  alias Tymeslot.CalendarGrid.WriteGuardian
  alias Tymeslot.CalendarGrid.WriteQueue
  alias Tymeslot.CalendarGrid.WriteReports
  alias Tymeslot.CalendarMock
  alias Tymeslot.Integrations.Calendar.CreatedEvent

  # Each write runs in a task the test waits to hear from; on a loaded machine
  # that can take longer than a second.
  @write_timeout 5_000

  # Without its "Couldn't", whose apostrophe the page escapes.
  @not_added "add “Lunch”."

  setup %{conn: conn} do
    context = owner(conn)
    hold_creates()
    hold_writes()

    standup = event(context.integration, "work", "Team Standup", ~U[2026-10-14 09:00:00Z])

    {:ok, lv, _html} = live(context.conn, ~p"/dashboard/calendar")
    Map.merge(context, %{lv: lv, standup: standup, work: "#{context.integration.id}:work"})
  end

  defp hold_creates do
    test_pid = self()

    Mox.stub(CalendarMock, :create_event, fn event_data, _context ->
      send(test_pid, {:create_started, self(), event_data})

      receive do
        {:answer, answer} -> answer
      end
    end)
  end

  # Saves the draft "Lunch", and answers the task writing it.
  defp start_create(lv, work) do
    canvas_push(lv, "calendar:create", %{
      "draft" => "d1",
      "title" => "Lunch",
      "start" => "2026-10-15T13:00",
      "end" => "2026-10-15T14:00",
      "all_day" => false,
      "calendar" => work,
      "free" => false,
      "guests" => []
    })

    assert_reply(lv, %{accepted: true})
    assert_receive {:create_started, task, _event_data}, @write_timeout
    task
  end

  defp told?(lv, text), do: render(lv) =~ text

  describe "a create that fails after the organiser moved on" do
    for path <- ["/dashboard/analytics", "/dashboard/account"] do
      test "is told on #{path}", %{conn: conn, lv: lv, work: work} do
        task = start_create(lv, work)
        kill(lv)
        {:ok, page, _html} = live(conn, unquote(path))
        refute told?(page, @not_added)

        answer(task, {:error, :forbidden})

        assert told?(page, @not_added)
      end
    end

    test "is told on another section of the dashboard, reloaded", %{
      conn: conn,
      lv: lv,
      work: work
    } do
      task = start_create(lv, work)
      kill(lv)
      {:ok, page, _html} = live(conn, ~p"/dashboard/meetings")

      answer(task, {:error, :forbidden})

      assert told?(page, @not_added)
    end

    test "waits for the next page when none is open yet", %{conn: conn, lv: lv, work: work} do
      task = start_create(lv, work)
      kill(lv)
      send(task, {:answer, {:error, :forbidden}})

      {:ok, page, _html} = live(conn, ~p"/dashboard/account")

      eventually(fn -> assert told?(page, @not_added) end)
    end

    test "is told on the page opened last alone", %{conn: conn, lv: lv, work: work} do
      {:ok, older_tab, _html} = live(conn, ~p"/dashboard/analytics")
      task = start_create(lv, work)
      kill(lv)
      {:ok, page, _html} = live(conn, ~p"/dashboard/account")

      answer(task, {:error, :forbidden})

      assert told?(page, @not_added)
      refute told?(older_tab, @not_added)
    end

    test "leaves a draft of the same id alone on a calendar opened since", %{
      conn: conn,
      lv: lv,
      work: work
    } do
      task = start_create(lv, work)
      kill(lv)
      {:ok, reloaded, _html} = live(conn, ~p"/dashboard/calendar")
      own_task = start_create(reloaded, work)

      answer(task, {:error, :forbidden})
      assert told?(reloaded, @not_added)
      refute_push_event(reloaded, "calendar:draft-cleared", %{draft: "d1"}, 100)

      answer(own_task, {:ok, CreatedEvent.new("lunch-2")})
      settled(reloaded)
      assert has_element?(reloaded, "#calendar-toast", "Added")
    end
  end

  test "a create that lands after the organiser moved on says nothing", %{
    conn: conn,
    lv: lv,
    work: work
  } do
    task = start_create(lv, work)
    kill(lv)
    {:ok, page, _html} = live(conn, ~p"/dashboard/account")

    answer(task, {:ok, CreatedEvent.new("lunch-1")})

    refute told?(page, "Lunch")
  end

  test "writes ending close together are all told", %{conn: conn, lv: lv, work: work} do
    task = start_create(lv, work)
    kill(lv)
    {:ok, page, _html} = live(conn, ~p"/dashboard/account")
    answer(task, {:error, :forbidden})

    moved = {:event_move_result, {:error, [reason: :forbidden]}}
    for _twice <- 1..2, do: send(page.pid, {:calendar_write_report, moved})

    text = page |> element("#app-flash-group-error") |> render()
    assert text =~ @not_added
    assert [_before, _after] = String.split(text, "Could not move the event")
  end

  test "a move that left its original behind is told", %{conn: conn, user: user, lv: lv} do
    kill(lv)
    {:ok, page, _html} = live(conn, ~p"/dashboard/account")
    gone = spawn(fn -> :ok end)
    ref = Process.monitor(gone)
    assert_receive {:DOWN, ^ref, :process, ^gone, _reason}

    WriteReports.deliver(gone, user.id, {:event_move_result, {:ok, [source: :left_behind]}})

    assert told?(page, "the original could not be removed")
  end

  test "a failure while the calendar is open is told there alone", %{
    conn: conn,
    lv: lv,
    work: work
  } do
    {:ok, other_tab, _html} = live(conn, ~p"/dashboard/account")
    task = start_create(lv, work)

    answer(task, {:error, :forbidden})
    settled(lv)

    assert has_element?(lv, "#calendar-toast", @not_added)
    refute told?(other_tab, @not_added)
  end

  test "a failed move to another calendar is told", %{
    conn: conn,
    user: user,
    lv: lv,
    standup: standup
  } do
    other =
      insert(:calendar_integration,
        user: user,
        name: "Private account",
        provider: "google",
        is_active: true,
        calendar_list: [%{"id" => "private", "name" => "Private", "selected" => true}]
      )

    kill(lv)
    lv = open_event(conn, standup)

    lv
    |> form("#calendar-panel-calendar-form")
    |> render_change(%{"calendar" => "#{other.id}:private"})

    assert_receive {:create_started, task, _event_data}, @write_timeout
    kill(lv)
    {:ok, page, _html} = live(conn, ~p"/dashboard/account")

    answer(task, {:error, :forbidden})

    assert told?(page, "Could not move the event. It is still on its original calendar.")
  end

  # The queue's writes go through the LiveView's write guardian, which makes
  # the waiting ones once it is gone.
  describe "edits of an event queued when the organiser moved on" do
    test "are told when they fail, the waiting one included", %{
      conn: conn,
      lv: lv,
      standup: standup
    } do
      open_panel(lv, standup)
      rename(lv, "First title")
      relocate(lv, "Room 9")
      assert_receive {:write_started, first, _uid, _payload}, @write_timeout

      kill(lv)
      answer(first, :ok)
      assert_receive {:write_started, second, _uid, _payload}, @write_timeout

      {:ok, page, _html} = live(conn, ~p"/dashboard/account")
      refute told?(page, "Failed to update event")
      answer(second, {:error, :forbidden})

      assert told?(page, "Failed to update event")
    end

    test "are told when the series changed under them and they were dropped", %{
      conn: conn,
      user: user,
      lv: lv,
      standup: standup
    } do
      kill(lv)

      # Another LiveView of the organiser is writing the event.
      {queue, _effects} = WriteQueue.update(WriteQueue.new(), standup, %{}, [], nil)
      :ok = WriteGuardian.mirror(queue, user.id)
      lender = WriteGuardian.whereis(self())

      lv = open_event(conn, standup)
      rename(lv, "Kept back")
      guardian = WriteGuardian.whereis(lv.pid)
      kill(lv)

      {:ok, page, _html} = live(conn, ~p"/dashboard/analytics")
      release = {lender, WriteQueue.key(standup), :series_changed}
      send(guardian, {:event_writes_released, release})

      eventually(fn ->
        assert told?(page, "a change you made while it was saving was not applied")
      end)
    end

    test "are told on another section of the dashboard, once the calendar is left", %{
      conn: conn,
      user: user,
      lv: lv,
      standup: standup
    } do
      kill(lv)
      {queue, _effects} = WriteQueue.update(WriteQueue.new(), standup, %{}, [], nil)
      :ok = WriteGuardian.mirror(queue, user.id)
      lender = WriteGuardian.whereis(self())

      lv = open_event(conn, standup)
      rename(lv, "Kept back")
      render_patch(lv, ~p"/dashboard/overview")
      refute told?(lv, "was not applied")

      release = {lender, WriteQueue.key(standup), :series_changed}
      send(WriteGuardian.whereis(lv.pid), {:event_writes_released, release})

      eventually(fn ->
        assert told?(lv, "a change you made while it was saving was not applied")
      end)
    end
  end
end
