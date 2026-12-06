defmodule TymeslotWeb.E2E.EmbedQuillPopupScheduleTest do
  @moduledoc """
  Guards Quill's schedule step in a popup embed without a layout, whose
  frame `embed.js` caps at 640px wide and at the host's viewport height.

  At that width the slot list stacks under the calendar, so the page is
  taller than the frame. The actions must stay pinned to the frame's bottom
  edge, or Next Step would be the last thing on the page, below the fold,
  and the frame must be the only scroller: a calendar or slot region that
  scrolled itself would hold a wheel or touch scroll starting over it, so
  the frame would not move.

  The page is marked embedded with `BookerSteps.mark_embedded/1`, as
  `EmbedSizesMatrixTest` does; the browser window stands in for the frame.
  """
  use TymeslotWeb.BrowserCase, async: false

  import TymeslotWeb.E2E.BookerSteps

  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles

  @moduletag :e2e
  @moduletag :scheduling
  @moduletag sync: :browser

  @quill_theme_id "1"

  test "embedded quill keeps next step in the frame and scrolls only the frame",
       %{conn: conn} do
    profile = create_user_with_meeting_type()

    conn =
      conn
      |> resize_window(640, 600)
      |> visit("/#{profile.username}?theme=#{@quill_theme_id}")
      |> wait_for_live()
      |> advance_to_schedule()
      |> mark_embedded()
      |> assert_has("[data-testid='time-slot']")
      # Scrolling into view is instant, since a smooth scroll would still be
      # moving when the click lands (BookerSteps.click_next_step/1).
      |> execute_script("document.documentElement.style.scrollBehavior = 'auto';")
      |> pick_first("[data-testid='time-slot']")
      |> assert_has("[data-testid='next-step']:not([disabled])")
      |> execute_script("window.scrollTo(0, 0);")

    layout =
      evaluate_script(conn, """
      const next = document.querySelector("[data-testid='next-step']").getBoundingClientRect();
      const card = document.querySelector('.calendar-card');
      const scrollers = [card, ...card.querySelectorAll('*')]
        .filter((el) => ['auto', 'scroll'].includes(getComputedStyle(el).overflowY))
        .map((el) => el.className.toString());
      return {
        page: document.documentElement.scrollHeight,
        frame: window.innerHeight,
        next_top: next.top,
        next_bottom: next.bottom,
        scrollers: scrollers
      };
      """)

    # The page must outgrow the frame, or Next would be in view regardless.
    assert layout["page"] > layout["frame"]
    assert layout["next_top"] >= 0
    assert layout["next_bottom"] <= layout["frame"]
    assert layout["scrollers"] == []
  end

  defp create_user_with_meeting_type do
    user = create_onboarded_user()
    insert(:calendar_integration, user_id: user.id, user: user)

    {:ok, _meeting_type} =
      MeetingTypes.create_meeting_type(%{
        user_id: user.id,
        name: "Popup Schedule Meeting",
        duration_minutes: 30,
        is_active: true
      })

    Profiles.get_profile(user.id)
  end
end
