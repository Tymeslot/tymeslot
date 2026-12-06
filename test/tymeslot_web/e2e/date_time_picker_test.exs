defmodule TymeslotWeb.E2E.DateTimePickerTest do
  @moduledoc """
  The date and time pickers in a real browser: the keyboard model, the focus
  they move, the `input` event LiveView's `phx-change` listens for, and a panel
  that stays inside a phone-width embed. LiveViewTest cannot see any of those:
  it never runs the hook, and the panels only exist once the hook draws them.

  A booking page's Date question and the calendar side panel's Starts and
  Ends are the two journeys; the rest pins what went wrong in the review of
  `<.select>`.
  """
  use TymeslotWeb.BrowserCase, async: false

  import Ecto.Query, only: [where: 3]
  import Tymeslot.TestHelpers.Eventually
  import TymeslotWeb.E2E.BookerSteps

  alias Ecto.Changeset
  alias Tymeslot.CalendarMock
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.Slugs
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias TymeslotWeb.Endpoint

  @moduletag :e2e
  @moduletag :ui
  @moduletag sync: :browser

  @question "cf-start"

  describe "the event panel's Starts and Ends" do
    setup do
      TestMocks.stub_no_calendar_events()
      AvailabilityCache.clear_all()
      test_pid = self()

      Mox.stub(CalendarMock, :update_event, fn uid, _payload, _context ->
        send(test_pid, {:updated, uid})
        :ok
      end)

      :ok
    end

    test "dates and times chosen by keyboard, by mouse and by typing reach the server", %{
      conn: conn
    } do
      {conn, row} = open_event_panel(conn)
      day = DateTime.to_date(row.start_at)
      next_day = day |> Date.add(1) |> Date.to_iso8601()

      # Keyboard: open the end date's calendar, one day on, Enter.
      conn
      |> click("#calendar-panel-end-date-trigger")
      |> assert_open("calendar-panel-end-date")
      |> assert_active_date(Date.to_iso8601(day))
      |> press_key("ArrowRight")
      |> press_key("Enter")
      |> assert_closed("calendar-panel-end-date")
      |> assert_active_element("calendar-panel-end-date-trigger")
      |> assert_hidden("end_date", next_day)

      # Mouse: the time list, then the half-past option.
      conn
      |> click("#calendar-panel-start-time-trigger")
      |> assert_has("#calendar-panel-start-time-time-panel [role='option']", count: 96)
      |> click("#calendar-panel-start-time-time-panel [role='option']", "10:30 AM")
      |> assert_closed("calendar-panel-start-time")
      |> assert_hidden("start_time", "10:30")

      # Typing: a 12-hour time in a field showing either clock, committed by Tab.
      conn
      |> press("#calendar-panel-end-time", "Control+a")
      |> type("#calendar-panel-end-time", "3:45 pm")
      |> press_key("Tab")
      |> assert_hidden("end_time", "15:45")

      # The server has written all three: the panel re-renders from the saved
      # event, and the row carries them.
      assert_hidden(conn, "end_date", next_day)
      assert_hidden(conn, "start_time", "10:30")
      assert_text_value(conn, "calendar-panel-start-time", "10:30 AM")

      eventually(
        fn ->
          saved = Repo.reload!(row)

          assert DateTime.compare(saved.start_at, DateTime.new!(day, ~T[10:30:00], "Etc/UTC")) ==
                   :eq

          assert DateTime.compare(
                   saved.end_at,
                   DateTime.new!(Date.add(day, 1), ~T[15:45:00], "Etc/UTC")
                 ) == :eq
        end,
        timeout: 5000
      )
    end

    test "Escape closes the calendar and leaves the panel open", %{conn: conn} do
      {conn, _row} = open_event_panel(conn)

      conn
      |> click("#calendar-panel-start-date-trigger")
      |> assert_open("calendar-panel-start-date")
      |> press_key("Escape")
      |> assert_closed("calendar-panel-start-date")
      |> assert_has("#calendar-panel-timing")
    end

    test "pressing the button of an open calendar closes it", %{conn: conn} do
      {conn, _row} = open_event_panel(conn)

      conn
      |> click("#calendar-panel-start-date-trigger")
      |> assert_open("calendar-panel-start-date")
      |> click("#calendar-panel-start-date-trigger")
      |> assert_closed("calendar-panel-start-date")

      assert [false] =
               evaluate_script(conn, """
               return [document.getElementById("calendar-panel-start-date-date-panel").matches(":popover-open")];
               """)
    end

    test "a field out of view opens nothing and leaves Escape to the page", %{conn: conn} do
      {conn, _row} = open_event_panel(conn)

      # A short viewport puts the field below the fold, as a phone's keyboard
      # or a tall panel does. No pointer can reach it there, so the trigger is
      # activated from script.
      conn = resize_window(conn, 1280, 150)

      assert [true] =
               evaluate_script(conn, """
               const control = document.querySelector("#calendar-panel-start-date-field [data-picker-part]");
               return [control.getBoundingClientRect().top > window.innerHeight];
               """)

      execute_script(
        conn,
        ~s|document.getElementById("calendar-panel-start-date-trigger").click();|
      )

      assert ["false", false] =
               evaluate_script(conn, """
               const trigger = document.getElementById("calendar-panel-start-date-trigger");
               const panel = document.getElementById("calendar-panel-start-date-date-panel");
               return [trigger.getAttribute("aria-expanded"), panel.matches(":popover-open")];
               """)

      # Nothing is left swallowing Escape: it reaches the page's own listener,
      # which closes the side panel.
      conn
      |> press_key("Escape")
      |> refute_has("#calendar-panel-timing")
    end

    test "a browser without popovers shows the native control and no panel", %{conn: conn} do
      {conn, _row} = open_event_panel(conn)

      assert ["none", "none", "block"] =
               conn
               |> execute_script("""
               document.getElementById("calendar-panel-start-date-field").dataset.pickerForceNative = "";
               """)
               |> evaluate_script("""
               const field = document.getElementById("calendar-panel-start-date-field");
               const display = (selector) => getComputedStyle(field.querySelector(selector)).display;
               return [display("[data-picker-part]"), getComputedStyle(document.getElementById("calendar-panel-start-date-date-panel")).display, display("[data-picker-native]")];
               """)
    end
  end

  describe "a question's limits in the question editor" do
    test "switching the question from Date to Time gives the limit a time list", %{conn: conn} do
      {conn, user} = log_in_via_browser(conn)
      meeting_type = insert(:meeting_type, user: user)

      conn =
        conn
        |> visit("/dashboard/meeting-settings")
        |> wait_for_live()
        |> click("[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
        |> click("[role='tab']", "Questions")
        |> click("button", "Add question")
        |> assert_has("#definition_type-trigger")
        |> choose_type("Date")
        |> assert_has("#definition_max-field[data-picker-kind='date']")
        |> choose_type("Time")
        |> assert_has("#definition_max-field[data-picker-kind='time']")
        |> click("#definition_max-trigger")
        |> assert_open("definition_max")
        |> click("#definition_max-time-panel [role='option']", "3:45 PM")

      eventually(
        fn ->
          assert ["15:45"] =
                   evaluate_script(conn, """
                   return [document.querySelector("#definition_max-field [data-picker-value]").value];
                   """)
        end,
        timeout: 3000
      )
    end
  end

  describe "a booking page's Date question" do
    test "a day chosen in the panel answers the question and the booking goes through", %{
      conn: conn
    } do
      {profile, slug} = organiser_with_date_question()
      tomorrow = Date.utc_today() |> Date.add(1) |> Date.to_iso8601()

      conn =
        conn
        |> visit("/#{profile.username}/#{slug}?theme=1")
        |> wait_for_live()
        |> pick_first_slot()
        |> assert_has("#cq-input-#{@question}-trigger")
        |> click("#cq-input-#{@question}-trigger")
        |> assert_open("cq-input-#{@question}")
        |> click("#cq-input-#{@question}-date-panel [data-date='#{tomorrow}']")
        |> assert_closed("cq-input-#{@question}")

      assert [^tomorrow] =
               evaluate_script(conn, """
               return [document.querySelector("#cq-input-#{@question}-field [data-picker-value]").value];
               """)

      # A validation re-render on the way must not cost the visible value.
      eventually(
        fn ->
          assert [text] =
                   evaluate_script(conn, """
                   return [document.getElementById("cq-input-#{@question}").value];
                   """)

          assert text != ""
        end,
        timeout: 3000
      )

      conn
      |> click("[data-intent='continue']")
      |> submit_booking_form()

      assert_answer_stored(profile, tomorrow)
    end

    test "typing the date also answers, and Enter moves on", %{conn: conn} do
      {profile, slug} = organiser_with_date_question()
      date = Date.add(Date.utc_today(), 2)

      conn
      |> visit("/#{profile.username}/#{slug}?theme=2")
      |> wait_for_live()
      |> pick_first_slot()
      |> assert_has("#cq-input-#{@question}")
      |> type("#cq-input-#{@question}", Date.to_iso8601(date))
      |> press("#cq-input-#{@question}", "Enter")
      |> assert_has("[data-testid='booking-form']")
    end

    test "the panel stays inside a phone-width embed iframe", %{conn: conn} do
      {profile, slug} = organiser_with_date_question()

      profile =
        profile
        |> Changeset.change(allowed_embed_domains: [URI.parse(Endpoint.url()).host])
        |> Repo.update!()

      frame =
        conn
        |> visit("/#{profile.username}/#{slug}?theme=1")
        |> wait_for_live()
        |> execute_script(
          """
          const frame = document.createElement("iframe");
          frame.id = "embed-frame";
          frame.referrerPolicy = "no-referrer";
          frame.style.width = "360px";
          frame.style.height = "640px";
          frame.src = arguments[0];
          document.body.replaceChildren(frame);
          """,
          ["/#{profile.username}/#{slug}?theme=2&embed=1&parent-origin=#{Endpoint.url()}"]
        )
        |> frame_session("#embed-frame")
        |> wait_for_live()
        |> pick_first_slot()
        |> assert_has("#cq-input-#{@question}-trigger")
        |> click("#cq-input-#{@question}-trigger")
        |> assert_open("cq-input-#{@question}")

      [rect] =
        evaluate_script(frame, """
        const r = document.getElementById("cq-input-#{@question}-date-panel").getBoundingClientRect();
        return [{top: r.top, bottom: r.bottom, left: r.left, right: r.right,
                 width: document.documentElement.clientWidth,
                 height: document.documentElement.clientHeight}];
        """)

      assert rect["top"] >= 0 and rect["left"] >= 0
      assert rect["right"] <= rect["width"]
      assert rect["bottom"] <= rect["height"]
      assert rect["bottom"] > rect["top"]
    end
  end

  defp choose_type(conn, label) do
    conn
    |> click("#definition_type-trigger")
    |> click("#definition_type-panel [role='option']", label)
  end

  # An organiser in UTC (so a date is the same day on the server, in the
  # browser and in the test) with one writable Google calendar holding an
  # hour-long event at 11:00 a week ahead, opened in the side panel the way
  # an organiser reaches it: the event's preview, then Edit.
  defp open_event_panel(conn) do
    {conn, user} =
      log_in_via_browser(conn, %{dashboard_tour_seen_at: DateTime.utc_now(:second)})

    {:ok, profile} = Profiles.get_or_create_profile(user.id)
    {:ok, _profile} = Profiles.update_timezone(profile, "Etc/UTC")

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "google",
        is_active: true,
        calendar_list: [%{"id" => "work", "name" => "Work", "selected" => true}]
      )

    day = Date.add(Date.utc_today(), 7)
    start_at = DateTime.new!(day, ~T[11:00:00], "Etc/UTC")

    row =
      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider: "google",
        provider_calendar_id: "work",
        summary: "Picker lunch",
        start_at: start_at,
        end_at: DateTime.add(start_at, 60, :minute),
        all_day: false,
        sync_state: "synced"
      )

    conn =
      conn
      |> resize_window(1280, 800)
      |> visit("/dashboard/calendar?view=day&date=#{Date.to_iso8601(day)}")
      |> wait_for_live()
      |> assert_has("#calendar-canvas[aria-busy='false']")
      |> click(".cal-col .cal-ev", "Picker lunch")
      |> click("#calendar-preview-edit")
      |> assert_has("#calendar-panel-start-date-field")

    {conn, row}
  end

  defp hidden_value(conn, name) do
    [value] =
      evaluate_script(conn, """
      return [document.querySelector("#calendar-panel-timing [name='#{name}']").value];
      """)

    value
  end

  defp assert_hidden(conn, name, value) do
    eventually(fn -> assert hidden_value(conn, name) == value end, timeout: 3000)
    conn
  end

  defp assert_text_value(conn, id, value) do
    eventually(
      fn ->
        assert [^value] =
                 evaluate_script(conn, "return [document.getElementById('#{id}').value];")
      end,
      timeout: 3000
    )

    conn
  end

  defp assert_open(conn, id) do
    assert_has(
      conn,
      "##{id}-date-panel [data-date], ##{id}-time-panel [role='option']"
    )

    assert_has(conn, "##{id}-trigger[aria-expanded='true']")
  end

  defp assert_closed(conn, id) do
    assert_has(conn, "##{id}-trigger[aria-expanded='false']")
  end

  defp assert_active_date(conn, iso) do
    eventually(
      fn ->
        assert [^iso] = evaluate_script(conn, "return [document.activeElement.dataset.date];")
      end,
      timeout: 3000
    )

    conn
  end

  defp assert_active_element(conn, id) do
    eventually(
      fn ->
        assert [^id] = evaluate_script(conn, "return [document.activeElement.id];")
      end,
      timeout: 3000
    )

    conn
  end

  defp organiser_with_date_question do
    user = create_onboarded_user()
    profile = Profiles.get_profile(user.id)

    insert(:calendar_integration, user: user, user_id: user.id, is_active: true)

    meeting_type =
      insert(:meeting_type,
        user: user,
        name: "Date Chat",
        duration_minutes: 30,
        is_active: true
      )

    {:ok, _meeting_type} =
      MeetingTypes.update_meeting_type(meeting_type, %{
        "custom_fields" => [
          %{
            "id" => @question,
            "type" => "date",
            "label" => "Start date",
            "required" => true,
            "position" => 0
          }
        ]
      })

    {profile, Slugs.to_slug(meeting_type)}
  end

  defp assert_answer_stored(profile, iso) do
    eventually(
      fn ->
        answers =
          MeetingSchema
          |> where([m], m.organizer_user_id == ^profile.user_id)
          |> Repo.all()
          |> Enum.flat_map(&Map.values(&1.custom_field_answers))

        assert iso in answers
      end,
      timeout: 3000
    )
  end
end
