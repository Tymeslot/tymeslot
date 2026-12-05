defmodule TymeslotWeb.E2E.PaperWeekBookingTest do
  @moduledoc """
  Bookings through Paper's week view (its calendar view option set to
  `week`) in a real browser, where the grid loads its week by itself: on a
  phone, where three days are in view and the rest scroll sideways, and
  framed in an inline embed in the column layout, where all seven days sit
  side by side under the compact details. Picking a time opens the details
  below the week on the same screen, and the embed's frame grows to show
  their submit button. The embed is framed through the embed token
  (`?embed=1` with `parent-origin`) on a same-origin host page, with the
  host page's own origin as the parent origin so that the heights the frame
  posts reach it. Each journey ends in the database, at the day and time the
  visitor clicked.
  """
  use TymeslotWeb.BrowserCase, async: false

  alias Ecto.Changeset
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias TymeslotWeb.Endpoint

  @moduletag :e2e
  @moduletag :themes
  @moduletag sync: :browser

  @free_slot "[data-testid='week-slot']:not([disabled])"

  test "a visitor books through Paper's week view on a phone", %{conn: conn} do
    profile = create_paper_week_profile()

    conn =
      conn
      |> resize_window(390, 844)
      |> visit("/#{profile.username}")
      |> wait_for_live()
      |> advance_to_schedule()
      |> assert_has(@free_slot)
      |> assert_no_horizontal_overflow("Paper week view at 390px")

    assert page_scroll_width(conn) <= 390
    assert days_in_view(conn) == 3
    assert details_above_week?(conn)
    assert truncated_slots(conn) == 0

    {date, time} = book(conn, "paper-phone@example.com")

    assert_booked_at("paper-phone@example.com", date, time)
  end

  test "a visitor books through Paper's week view framed in an inline embed", %{conn: conn} do
    profile = create_paper_week_profile()

    path =
      "/#{profile.username}?" <>
        URI.encode_query(%{
          "embed" => "1",
          "parent-origin" => host_origin(),
          "theme" => "3",
          "layout" => "column"
        })

    host =
      conn
      |> resize_window(1280, 900)
      |> visit("/#{profile.username}")
      |> add_frame(path, "1000px")

    frame =
      host
      |> frame_session("#embed-frame")
      |> wait_for_live()
      |> assert_has("html[data-embedded][data-embed-layout='column']")
      |> advance_to_schedule()
      |> assert_has(@free_slot)
      |> assert_no_horizontal_overflow("Paper week view in a 1000px embed")

    assert page_scroll_width(frame) <= 1000
    assert days_in_view(frame) == 7
    assert details_above_week?(frame)
    assert truncated_slots(frame) == 0

    {date, time} =
      book(frame, "paper-embed@example.com", &assert_posted_height_covers_submit(host, &1))

    assert_booked_at("paper-embed@example.com", date, time)
  end

  # ── Setup ──────────────────────────────────────────────────────────────

  defp create_paper_week_profile do
    user = create_onboarded_user()
    insert(:calendar_integration, user_id: user.id, user: user)

    {:ok, _meeting_type} =
      MeetingTypes.create_meeting_type(%{
        user_id: user.id,
        name: "Paper Intro Call",
        duration_minutes: 30,
        is_active: true
      })

    profile =
      user.id
      |> Profiles.get_profile()
      |> Changeset.change(
        booking_theme: "3",
        allowed_embed_domains: [URI.parse(host_origin()).host]
      )
      |> Repo.update!()

    insert(:theme_customization,
      profile: profile,
      theme_id: "3",
      settings: %{"calendar_view" => "week"}
    )

    profile
  end

  # ── Navigation ─────────────────────────────────────────────────────────

  defp advance_to_schedule(page) do
    page
    |> click("css=[data-testid='duration-option'] >> visible=true >> nth=0")
    |> assert_has("[data-testid='paper-schedule'][data-calendar-view='week']")
    |> assert_has("[data-testid='paper-week'] [data-testid='week-grid']")
  end

  # Picks the first free time on screen, checks the actions bar names it and
  # the details open below with no Next, runs `after_pick` there, and books
  # it. Returns the day and the time the clicked slot carries,
  # `{iso_date, time}`.
  defp book(page, email, after_pick \\ fn _page -> :ok end) do
    [date, time, label] =
      evaluate_script(
        page,
        """
        const slot = [...document.querySelectorAll(arguments[0])]
          .find((el) => el.getClientRects().length > 0);
        return [slot.dataset.date, slot.dataset.time, slot.innerText.trim()];
        """,
        [@free_slot]
      )

    click(page, "#{@free_slot}[data-date='#{date}'][data-time='#{time}']")

    page
    |> assert_has("[data-testid='paper-selection'] .paper-selection__time", text: label)
    |> assert_has("[data-testid='paper-book'] [data-testid='booking-form']")

    refute_attached(page, "[data-testid='next-step']")

    after_pick.(page)

    # The details open with the focus on their heading, so Change time is what
    # has to move it back to the chosen time.
    assert evaluate_script(
             page,
             "return document.activeElement !== null && document.activeElement.id === \"paper-book-heading\""
           ),
           "The details did not take the focus on opening"

    click(page, "[data-testid='paper-change-time']")

    assert evaluate_script(
             page,
             "return document.activeElement !== null && document.activeElement.matches(\"[data-fact='slot'][aria-pressed='true']\")"
           ),
           "Change time left the focus off the chosen time"

    # Enter in the email field submits: the field sends its value only on
    # blur, and implicit submission must not wait for the server to see it.
    page
    |> type("input[name='booking[name]']", "Paper Booker")
    |> type("input[name='booking[email]']", email)
    |> press("input[name='booking[email]']", "Enter")
    |> assert_has("[data-testid='paper-confirmation']")

    {date, time}
  end

  # The meeting starts at `date` and `time` in the booker's own timezone.
  defp assert_booked_at(email, date, time) do
    meeting = Repo.get_by!(MeetingSchema, attendee_email: email)
    local = DateTime.shift_zone!(meeting.start_time, meeting.attendee_timezone)

    assert {Date.to_iso8601(DateTime.to_date(local)), Calendar.strftime(local, "%-I:%M %p")} ==
             {date, time}
  end

  # ── Layout probes ──────────────────────────────────────────────────────

  # The page's own scroll width: the days scrolled out of a narrow week stay
  # inside its sideways scroll, screen-reader headings included, which the
  # overflow check (looking for elements past the edge outside a scroll
  # container) does not see.
  defp page_scroll_width(page) do
    evaluate_script(page, "return document.documentElement.scrollWidth;")
  end

  # How many days lie wholly inside the days' visible box: the rest are
  # reached by the sideways scroll.
  defp days_in_view(page) do
    evaluate_script(
      page,
      """
      const days = document.querySelector(".week-grid__days");
      const box = days.getBoundingClientRect();
      return [...days.querySelectorAll(".week-grid__day")].filter((day) => {
        const rect = day.getBoundingClientRect();
        return rect.left >= box.left - 1 && rect.right <= box.right + 1;
      }).length;
      """
    )
  end

  # Below seven usable columns beside them, the details are a row above
  # the week.
  defp details_above_week?(page) do
    evaluate_script(
      page,
      """
      const details = document.querySelector(".paper-card--week .paper-details").getBoundingClientRect();
      const week = document.querySelector("[data-testid='paper-week']").getBoundingClientRect();
      return details.bottom <= week.top + 1;
      """
    )
  end

  # Times whose text does not fit their button.
  defp truncated_slots(page) do
    evaluate_script(
      page,
      """
      return [...document.querySelectorAll("[data-testid='week-slot']")]
        .filter((slot) => slot.getClientRects().length > 0 && slot.scrollWidth > slot.clientWidth)
        .length;
      """
    )
  end

  # The height the frame last posted to the host page covers the form's
  # submit button, so an embed sized by it shows the button: the frame must
  # grow when the details open. The host page's listener (installed
  # by `add_frame/3`) adds #paper-resize-ok while that holds, which
  # `assert_has/2` waits for.
  defp assert_posted_height_covers_submit(host, frame) do
    bottom =
      evaluate_script(frame, """
      const rect = document.querySelector("[data-testid='submit-booking']").getBoundingClientRect();
      return Math.ceil(rect.bottom + window.scrollY);
      """)

    host
    |> execute_script("window.paperResize.need = arguments[0]; window.paperResize.check();", [
      bottom
    ])
    |> assert_has("#paper-resize-ok")
  end

  defp host_origin, do: Endpoint.url()

  # Frames `path` in a fresh iframe of the given width on the host page. The
  # host page starts listening for the heights the frame posts before the
  # frame loads. The caller waits for the frame's LiveView to connect (a
  # rejected embed redirects to /embed-unavailable, which has no LiveView, so
  # that fails loudly).
  #
  # The frame is taller than the week, as an inline embed grows to its
  # content. In a shorter frame the browser scrolls the frame and the host
  # page only far enough to clip the details' submit at the frame's edge, and
  # the click is lost.
  defp add_frame(host, path, width) do
    execute_script(
      host,
      """
      const resize = { last: null, need: null };
      resize.check = () => {
        const ok = resize.need !== null && resize.last !== null && resize.last >= resize.need;
        const mark = document.getElementById("paper-resize-ok");
        if (ok && !mark) {
          const div = document.createElement("div");
          div.id = "paper-resize-ok";
          div.textContent = "resized";
          document.body.appendChild(div);
        } else if (!ok && mark) {
          mark.remove();
        }
      };
      window.paperResize = resize;
      window.addEventListener("message", (event) => {
        if (event.data && event.data.type === "tymeslot-resize") {
          resize.last = event.data.height;
          resize.check();
        }
      });
      document.getElementById("embed-frame")?.remove();
      const frame = document.createElement("iframe");
      frame.id = "embed-frame";
      frame.referrerPolicy = "no-referrer";
      frame.style.width = arguments[1];
      frame.style.height = "2000px";
      frame.src = arguments[0];
      document.body.appendChild(frame);
      """,
      [path, width]
    )
  end
end
