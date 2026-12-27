defmodule TymeslotWeb.Dashboard.Calendar.CalendarSurfaceRewrittenSeriesTest do
  @moduledoc """
  The side panel open on a date of a series whose cached rows a write to the
  whole series has dropped. A sync brings the series back with its dates under
  new uids, and after a move by a day the uid the panel's date had is the next
  date's. The panel changes nothing until it has found its own date again, says
  why, and then goes on from that date.
  """

  use TymeslotWeb.LiveCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :live

  import Ecto.Query
  import Mox
  import Phoenix.LiveView, only: [send_update: 3]
  import Tymeslot.Factory, only: [insert: 2]
  import Tymeslot.TestHelpers.Eventually
  import TymeslotWeb.CalendarSurfaceHelpers

  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesEntries
  alias Tymeslot.Meetings.AttendeeNotifications.SeriesIdentity
  alias Tymeslot.Repo
  alias Tymeslot.Workers.CalendarEventDeleteWorker
  alias Tymeslot.Workers.EmailWorker
  alias TymeslotWeb.Dashboard.Calendar.CalendarSurface

  @not_found "could not be matched to its series"

  setup %{conn: conn} do
    context = owner(conn)
    test_pid = self()

    stub(Tymeslot.CalendarMock, :update_event, fn uid, payload, _context ->
      send(test_pid, {:written, uid, payload})
      :ok
    end)

    insert(:video_integration, user: context.user, name: "MiroTalk", is_active: true)
    [_wednesday, thursday, friday] = cache_days(context.integration, 14..16)
    {:ok, lv, _html} = live(context.conn, ~p"/dashboard/calendar")
    canvas_push(lv, "calendar:edit", %{"id" => "event-#{thursday.id}"})

    Map.merge(context, %{lv: lv, thursday: thursday, friday: friday})
  end

  # The daily standup on these days of October, at 09:30 in London, as a sync
  # caches it.
  defp cache_days(integration, days, series \\ "standup") do
    for day <- days do
      start = DateTime.new!(Date.new!(2026, 10, day), ~T[08:30:00])
      stamp = Calendar.strftime(start, "%Y%m%dT%H%M%SZ")

      event(integration, "work", "Standup", start, 15,
        uid: "#{series}@google.com_#{stamp}",
        provider_event_id: "#{series}_#{stamp}",
        recurring_event_id: series,
        recurrence_rule: "FREQ=DAILY",
        provider_metadata: %{"iCalUID" => "#{series}@google.com"},
        attendees: [%{"email" => "ada@example.com"}]
      )
    end
  end

  defp move_to_friday(lv, scope) do
    lv
    |> element("#calendar-panel-timing")
    |> render_change(%{
      "_target" => ["start_date"],
      "start_date" => "2026-10-16",
      "start_time" => "09:30",
      "end_date" => "2026-10-15",
      "end_time" => "09:45"
    })

    lv |> element("#calendar-scope-#{scope}") |> render_click()
    assert_receive {:written, _uid, _payload}, 5_000
    eventually(fn -> assert lv |> element("#calendar-panel-status") |> render() =~ "Saved" end)
  end

  defp split_series_on_write do
    test_pid = self()

    stub(Tymeslot.CalendarMock, :update_event, fn uid, payload, _context ->
      send(test_pid, {:written, uid, payload})
      {:ok, %{tail: %{uid: "tail@google.com", id: "tail"}}}
    end)
  end

  defp sync(lv, integration, days, series \\ "standup") do
    rows = cache_days(integration, days, series)
    synced = [action: :integration_synced, integration_id: integration.id]
    send_update(lv.pid, CalendarSurface, [id: "calendar"] ++ synced)
    reload(lv)
    rows
  end

  # What a provider's notification about one event brings: no sync has run.
  defp reload(lv) do
    send_update(lv.pid, CalendarSurface, id: "calendar", action: :events_updated)
    send_update(lv.pid, CalendarSurface, id: "calendar", action: :reload)
    render(lv)
  end

  defp delete_this_event(lv) do
    lv |> element("#calendar-panel-delete") |> render_click()
    lv |> element("#calendar-scope-occurrence") |> render_click()
    lv |> element("#calendar-delete-quietly") |> render_click()
  end

  test "a delete after the series moved by a day takes the date the panel shows", %{
    lv: lv,
    integration: integration
  } do
    move_to_friday(lv, "all")
    [thursday, friday] = sync(lv, integration, 15..16)

    delete_this_event(lv)

    assert [%{args: %{"uid" => uid}}] = all_enqueued(worker: CalendarEventDeleteWorker)
    assert uid == friday.uid
    refute uid == thursday.uid
  end

  test "a later change of time is measured from the date the panel shows", %{
    lv: lv,
    integration: integration
  } do
    move_to_friday(lv, "all")
    [_thursday, friday] = sync(lv, integration, 15..16)

    lv
    |> element("#calendar-panel-location")
    |> render_keydown(%{"key" => "Enter", "value" => "Room 4"})

    assert_receive {:written, uid, %{occurrence: occurrence}}, 5_000
    assert uid == friday.uid
    assert DateTime.compare(occurrence.start, friday.start_at) == :eq
  end

  test "guests are still told of the move once the series is back", %{
    lv: lv,
    integration: integration,
    thursday: thursday
  } do
    move_to_friday(lv, "all")
    sync(lv, integration, 15..16)

    lv |> element("#calendar-panel-tell-guests") |> render_click()

    assert_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_event_update_notification", "ical_uid" => thursday.uid}
    )
  end

  test "a guest taken off the date is told of the ones they are still on", ctx do
    %{lv: lv, thursday: thursday, friday: friday} = ctx

    :ok =
      SeriesEntries.record(
        friday,
        [SeriesIdentity.sent_entry(friday, friday.uid, 1)],
        {:sent, ["ada@example.com"]}
      )

    lv
    |> element(~s|#calendar-panel-guests button[phx-value-email="ada@example.com"]|)
    |> render_click()

    lv |> element("#calendar-remove-guest-confirm") |> render_click()
    assert_receive {:written, _uid, %{attendees: []}}, 5_000

    move_to_friday(lv, "all")
    lv |> element("#calendar-panel-tell-guests") |> render_click()

    assert [%{args: args}] =
             Enum.filter(
               all_enqueued(worker: EmailWorker),
               &(&1.args["action"] == "send_event_update_notification")
             )

    assert %{"ical_uid" => uid, "attendee_emails" => ["ada@example.com"]} = args
    assert uid == friday.uid
    refute thursday.uid in Enum.map(args["other_entries"], & &1["uid"])
  end

  test "the entry the guests hold survives an invitation to the one date", %{
    lv: lv,
    integration: integration,
    thursday: thursday
  } do
    move_to_friday(lv, "all")
    [_thursday, friday] = sync(lv, integration, 15..16)

    lv |> form("#calendar-panel-guest-form") |> render_submit(%{"email" => "grace@example.com"})
    assert_receive {:written, uid, %{attendees: [_ada, _grace]}}, 5_000
    assert uid == friday.uid
    eventually(fn -> assert has_element?(lv, "#calendar-toast", "Invited grace@example.com.") end)

    lv |> element("#calendar-panel-tell-guests") |> render_click()

    assert_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_event_update_notification", "ical_uid" => thursday.uid}
    )
  end

  test "a split told of once the series is back changes the later dates' entries too", %{
    lv: lv,
    integration: integration,
    thursday: thursday,
    friday: friday
  } do
    :ok =
      SeriesEntries.record(
        friday,
        [SeriesIdentity.sent_entry(friday, friday.uid, 1)],
        {:sent, ["ada@example.com"]}
      )

    split_series_on_write()
    move_to_friday(lv, "following")
    sync(lv, integration, 16..17, "tail")

    lv |> element("#calendar-panel-tell-guests") |> render_click()

    assert [%{args: %{"ical_uid" => uid, "other_entries" => [later]}}] =
             all_enqueued(worker: EmailWorker)

    assert uid == thursday.uid
    assert %{"uid" => later_uid, "start" => "2026-10-17T08:30:00" <> _utc} = later
    assert later_uid == friday.uid
  end

  test "a delete while the series is not back yet is refused, saying why", %{lv: lv} do
    move_to_friday(lv, "all")

    lv |> element("#calendar-panel-delete") |> render_click()

    assert has_element?(lv, "#app-flash-group", @not_found)
    refute has_element?(lv, "#calendar-series-scope")
    refute_enqueued(worker: CalendarEventDeleteWorker)
  end

  test "the panel follows its date into the series a split made", %{
    lv: lv,
    integration: integration
  } do
    split_series_on_write()
    move_to_friday(lv, "following")
    cache_days(integration, [14])
    [friday] = sync(lv, integration, [16], "tail")

    delete_this_event(lv)

    assert [%{args: %{"uid" => uid}}] = all_enqueued(worker: CalendarEventDeleteWorker)
    assert uid == friday.uid
  end

  describe "when the panel's date is dragged on the grid, with every later one" do
    setup %{lv: lv, thursday: thursday} do
      canvas_push(lv, "calendar:move", %{
        "id" => "event-#{thursday.id}",
        "start" => "2026-10-16T09:30",
        "end" => "2026-10-16T09:45"
      })

      :ok
    end

    test "the panel follows it into the series the split made", %{
      lv: lv,
      integration: integration
    } do
      split_series_on_write()
      lv |> element("#calendar-scope-following") |> render_click()
      assert_receive {:written, _uid, _payload}, 5_000
      eventually(fn -> assert cached_uids(integration) == [] end)
      cache_days(integration, [14])
      [friday] = sync(lv, integration, [16], "tail")

      delete_this_event(lv)

      assert [%{args: %{"uid" => uid}}] = all_enqueued(worker: CalendarEventDeleteWorker)
      assert uid == friday.uid
    end

    test "the panel follows it when the sync is quicker than the answer", %{
      lv: lv,
      integration: integration
    } do
      writer = hold_split()
      lv |> element("#calendar-scope-following") |> render_click()
      assert_receive {:held, ^writer, task}, 5_000

      # The answer reaches a page whose series are both back already.
      :sys.suspend(lv.pid)
      done = Process.monitor(task)
      send(task, :answer)
      assert_receive {:DOWN, ^done, :process, ^task, _reason}, 5_000
      cache_days(integration, [14])
      [friday] = cache_days(integration, [16], "tail")
      :sys.resume(lv.pid)
      reload(lv)

      delete_this_event(lv)

      assert [%{args: %{"uid" => uid}}] = all_enqueued(worker: CalendarEventDeleteWorker)
      assert uid == friday.uid
    end

    test "a window loaded before the answer does not put it on another date", %{
      lv: lv,
      integration: integration,
      thursday: thursday
    } do
      writer = hold_split()
      lv |> element("#calendar-scope-following") |> render_click()
      assert_receive {:held, ^writer, task}, 5_000
      # Friday's own row is still there, at the time Thursday's is going to.
      Repo.delete!(thursday)
      reload(lv)
      lv |> element("#calendar-panel-delete") |> render_click()
      refute has_element?(lv, "#calendar-series-scope")

      send(task, :answer)
      eventually(fn -> assert cached_uids(integration) == [] end)
      [friday] = sync(lv, integration, [16], "tail")
      delete_this_event(lv)

      assert [%{args: %{"uid" => uid}}] = all_enqueued(worker: CalendarEventDeleteWorker)
      assert uid == friday.uid
    end
  end

  test "the panel closes, saying why, once its series is back without its date", %{
    lv: lv,
    integration: integration
  } do
    lv |> element("#calendar-panel-delete") |> render_click()
    drop_rows(integration)
    reload(lv)
    assert has_element?(lv, "#calendar-panel")

    # Split at an earlier date in another tab, which moved the later ones.
    sync(lv, integration, [14])

    refute has_element?(lv, "#calendar-panel")
    refute has_element?(lv, "#calendar-series-scope")
    assert has_element?(lv, "#app-flash-group", "Open the event again to keep editing it.")
  end

  test "the panel waits for the sync when a notification brings a part of the series first", %{
    lv: lv,
    integration: integration
  } do
    move_to_friday(lv, "all")

    # The series' own row, at the time of the panel's date, and one more date.
    event(integration, "work", "Standup", ~U[2026-10-16 08:30:00Z], 15,
      uid: "standup@google.com",
      provider_event_id: "standup",
      recurrence_rule: "FREQ=DAILY"
    )

    reload(lv)
    assert_waiting(lv)
    cache_days(integration, [14])
    reload(lv)
    assert_waiting(lv)

    [friday] = sync(lv, integration, [16])
    delete_this_event(lv)

    assert [%{args: %{"uid" => uid}}] = all_enqueued(worker: CalendarEventDeleteWorker)
    assert uid == friday.uid
  end

  test "a sync that completed before the series came back does not close the panel", %{
    lv: lv,
    integration: integration
  } do
    move_to_friday(lv, "all")
    sync(lv, integration, [])
    cache_days(integration, [14])
    reload(lv)

    assert_waiting(lv)
  end

  test "a series question left open answers for the date the panel shows", %{
    lv: lv,
    integration: integration,
    thursday: thursday
  } do
    lv |> element("#calendar-panel-delete") |> render_click()
    drop_rows(integration)
    reload(lv)
    [again] = sync(lv, integration, [15])
    assert again.uid == thursday.uid
    refute again.id == thursday.id

    lv |> element("#calendar-scope-occurrence") |> render_click()
    lv |> element("#calendar-delete-quietly") |> render_click()

    refute has_element?(lv, "#calendar-panel")
    assert [_delete] = all_enqueued(worker: CalendarEventDeleteWorker)
  end

  test "a question answered while the series is gone changes nothing", %{
    lv: lv,
    integration: integration
  } do
    lv
    |> element("#calendar-panel-location")
    |> render_keydown(%{"key" => "Enter", "value" => "Room 4"})

    drop_rows(integration)
    reload(lv)
    lv |> element("#calendar-scope-this_only") |> render_click()

    eventually(fn -> assert has_element?(lv, "#app-flash-group", @not_found) end)
    refute_received {:written, _uid, _payload}
  end

  describe "right after a write to the whole series, before the sync" do
    test "inviting a guest is refused, saying why", %{lv: lv} do
      move_to_friday(lv, "all")

      lv |> form("#calendar-panel-guest-form") |> render_submit(%{"email" => "grace@example.com"})

      assert has_element?(lv, "#app-flash-group", @not_found)
      nothing_written_or_sent()
    end

    test "asking to remove a guest is refused, saying why", %{lv: lv} do
      move_to_friday(lv, "all")

      ask_to_remove_ada(lv)

      assert has_element?(lv, "#app-flash-group", @not_found)
      refute has_element?(lv, "#calendar-remove-guest")
    end

    test "a removal asked about before it is refused, saying why", %{
      lv: lv,
      integration: integration
    } do
      ask_to_remove_ada(lv)
      drop_rows(integration)
      reload(lv)

      lv |> element("#calendar-remove-guest-confirm") |> render_click()

      assert has_element?(lv, "#app-flash-group", @not_found)
      assert has_element?(lv, "#calendar-panel-guests li", "ada@example.com")
      nothing_written_or_sent()
    end

    test "adding a video call is refused, saying why", %{lv: lv} do
      move_to_friday(lv, "all")

      lv |> element("#calendar-panel-video-add") |> render_click()

      assert has_element?(lv, "#app-flash-group", @not_found)
      nothing_written_or_sent()
    end
  end

  test "a removal asked about before the series was written removes the guest once it is back", %{
    lv: lv,
    integration: integration
  } do
    ask_to_remove_ada(lv)
    drop_rows(integration)
    reload(lv)
    [again] = sync(lv, integration, [15])

    lv |> element("#calendar-remove-guest-confirm") |> render_click()

    assert_receive {:written, uid, %{attendees: []}}, 5_000
    assert uid == again.uid
  end

  # Still open, and refusing to change anything.
  defp assert_waiting(lv) do
    assert has_element?(lv, "#calendar-panel")
    refute has_element?(lv, "#app-flash-group", "Open the event again to keep editing it.")
    lv |> element("#calendar-panel-delete") |> render_click()
    refute has_element?(lv, "#calendar-series-scope")
    refute_enqueued(worker: CalendarEventDeleteWorker)
  end

  defp ask_to_remove_ada(lv) do
    lv
    |> element(~s|#calendar-panel-guests button[phx-value-email="ada@example.com"]|)
    |> render_click()
  end

  defp nothing_written_or_sent do
    refute_receive {:written, _uid, _payload}, 100
    refute_enqueued(worker: EmailWorker)
  end

  # A split whose answer waits for `:answer`.
  defp hold_split do
    test_pid = self()
    ref = make_ref()

    stub(Tymeslot.CalendarMock, :update_event, fn _uid, _payload, _context ->
      send(test_pid, {:held, ref, self()})

      receive do
        :answer -> {:ok, %{tail: %{uid: "tail@google.com", id: "tail"}}}
      end
    end)

    ref
  end

  defp cached_uids(integration) do
    Repo.all(
      from(e in ProviderCalendarEventSchema,
        where: e.calendar_integration_id == ^integration.id,
        select: e.uid
      )
    )
  end

  # A write to the whole series from another tab.
  defp drop_rows(integration) do
    Repo.delete_all(
      from(e in ProviderCalendarEventSchema, where: e.calendar_integration_id == ^integration.id)
    )
  end
end
