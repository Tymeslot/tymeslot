defmodule TymeslotWeb.E2E.SelectTest do
  @moduledoc """
  `<.select>` in a real browser: the keyboard model, the focus it moves, the
  `input` event LiveView's `phx-change` listens for, and a list that stays
  inside a phone-width embed. LiveViewTest cannot see any of those: it never
  runs the hook, and the option list only exists once the hook has drawn it.
  """
  use TymeslotWeb.BrowserCase, async: false

  import Tymeslot.TestHelpers.Eventually
  import TymeslotWeb.E2E.BookerSteps

  alias Ecto.Changeset
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.Slugs
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias TymeslotWeb.Endpoint

  @moduletag :e2e
  @moduletag :ui
  @moduletag sync: :browser

  @question "cf-region"

  describe "a dashboard form" do
    test "the keyboard commits a choice and phx-change hears it", %{conn: conn} do
      {conn, _user} = log_in_via_browser(conn)

      conn =
        conn
        |> visit("/dashboard/embed")
        |> wait_for_live()
        |> assert_has("#embed-layout-trigger")
        |> assert_value("#embed-layout-field", "column")

      # Opening moves focus into the list, and Escape puts it back unchanged.
      conn
      |> click("#embed-layout-trigger")
      |> assert_open("embed-layout")
      |> assert_active_element("embed-layout-panel")
      |> press_key("Escape")
      |> assert_closed("embed-layout")
      |> assert_active_element("embed-layout-trigger")
      |> assert_value("#embed-layout-field", "column")

      # Arrow down, Enter: the second option, posted through phx-change.
      conn
      |> press_key("ArrowDown")
      |> assert_open("embed-layout")
      |> press_key("ArrowDown")
      |> press_key("Enter")
      |> assert_closed("embed-layout")
      |> assert_active_element("embed-layout-trigger")
      |> assert_value("#embed-layout-field", "default")

      assert_attached(conn, "#live-preview-container[data-layout='default']")
    end
  end

  describe "the list on a dashboard page" do
    test "pressing the button of an open list closes it", %{conn: conn} do
      {conn, _user} = log_in_via_browser(conn)

      conn =
        conn
        |> visit("/dashboard/embed")
        |> wait_for_live()
        |> click("#embed-layout-trigger")
        |> assert_open("embed-layout")

      conn
      |> click("#embed-layout-trigger")
      |> assert_closed("embed-layout")

      assert [false] =
               evaluate_script(conn, """
               return [document.getElementById("embed-layout-panel").matches(":popover-open")];
               """)
    end

    test "a button out of view leaves Escape to the page", %{conn: conn} do
      {conn, _user} = log_in_via_browser(conn)

      conn =
        conn
        |> visit("/dashboard/embed")
        |> wait_for_live()
        |> assert_has("#embed-layout-trigger")
        |> execute_script("""
        window.__escapes = 0;
        window.addEventListener("keydown", (event) => {
          if (event.key === "Escape") window.__escapes += 1;
        });
        """)

      # With nothing open, Escape reaches the page.
      press_key(conn, "Escape")
      assert [1] = evaluate_script(conn, "return [window.__escapes];")

      # A short viewport puts the button below the fold. No pointer can reach
      # it there, so it is activated from script.
      conn = resize_window(conn, 1280, 100)

      assert [true] =
               evaluate_script(conn, """
               const trigger = document.getElementById("embed-layout-trigger");
               return [trigger.getBoundingClientRect().top > window.innerHeight];
               """)

      execute_script(conn, ~s|document.getElementById("embed-layout-trigger").click();|)

      assert ["false", false] =
               evaluate_script(conn, """
               const trigger = document.getElementById("embed-layout-trigger");
               const panel = document.getElementById("embed-layout-panel");
               return [trigger.getAttribute("aria-expanded"), panel.matches(":popover-open")];
               """)

      # Nothing is left swallowing Escape.
      press_key(conn, "Escape")
      assert [2] = evaluate_script(conn, "return [window.__escapes];")
    end
  end

  describe "the booking page's single select" do
    test "a mouse pick and a type-ahead pick both answer the question", %{conn: conn} do
      {profile, slug} = organiser_with_long_question()

      conn =
        conn
        |> visit("/#{profile.username}/#{slug}?theme=1")
        |> wait_for_live()
        |> pick_first_slot()
        |> assert_has("#cq-input-#{@question}-trigger")

      # By mouse.
      conn
      |> click("#cq-input-#{@question}-trigger")
      |> assert_open("cq-input-#{@question}")
      |> click("#cq-input-#{@question}-panel [role='option']", "Option 3")
      |> assert_closed("cq-input-#{@question}")
      |> assert_value("#cq-input-#{@question}-field", "k3")
      |> assert_active_element("cq-input-#{@question}-trigger")

      # Type-ahead from the closed button lands on a later option; Enter commits.
      conn
      |> type("#cq-input-#{@question}-trigger", "option 5")
      |> assert_open("cq-input-#{@question}")
      |> press_key("Enter")
      |> assert_value("#cq-input-#{@question}-field", "k5")

      assert_has(conn, "#cq-input-#{@question}-text", text: "Option 5")

      conn
      |> click("[data-intent='continue']")
      |> assert_has("[data-testid='booking-form']")
    end

    test "the list stays inside a phone-width embed", %{conn: conn} do
      {profile, slug} = organiser_with_long_question()

      conn =
        conn
        |> resize_window(360, 640)
        |> visit("/#{profile.username}/#{slug}?theme=2")
        |> wait_for_live()
        |> pick_first_slot()
        |> mark_embedded()
        |> assert_has("#cq-input-#{@question}-trigger")
        |> click("#cq-input-#{@question}-trigger")
        |> assert_open("cq-input-#{@question}")

      [rect] = panel_rect(conn)

      assert rect["top"] >= 0 and rect["left"] >= 0
      assert rect["right"] <= rect["width"]
      assert rect["bottom"] <= rect["height"]
      assert rect["bottom"] > rect["top"]

      assert_no_horizontal_overflow(conn, "phone-width embed with the select open")
    end
  end

  describe "in a real embed iframe" do
    test "the list stays inside a phone-width iframe", %{conn: conn} do
      {profile, slug} = organiser_with_long_question()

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

      [rect] = panel_rect(frame)

      assert rect["top"] >= 0 and rect["left"] >= 0
      assert rect["right"] <= rect["width"]
      assert rect["bottom"] <= rect["height"]
      assert rect["height"] == 640
    end
  end

  defp panel_rect(conn) do
    evaluate_script(conn, """
    const r = document.getElementById("cq-input-#{@question}-panel").getBoundingClientRect();
    return [{top: r.top, bottom: r.bottom, left: r.left, right: r.right,
             width: document.documentElement.clientWidth,
             height: document.documentElement.clientHeight}];
    """)
  end

  defp assert_open(conn, id) do
    assert_has(conn, "##{id}-panel [role='option']")
    assert_has(conn, "##{id}-trigger[aria-expanded='true']")
  end

  defp assert_closed(conn, id) do
    assert_has(conn, "##{id}-trigger[aria-expanded='false']")
  end

  defp assert_value(conn, field, value) do
    eventually(
      fn ->
        assert [^value] =
                 evaluate_script(conn, """
                 return [document.querySelector("#{field} [data-select-value]").value];
                 """)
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

  defp organiser_with_long_question do
    user = create_onboarded_user()
    profile = Profiles.get_profile(user.id)

    insert(:calendar_integration, user: user, user_id: user.id, is_active: true)

    meeting_type =
      insert(:meeting_type,
        user: user,
        name: "Select Chat",
        duration_minutes: 30,
        is_active: true
      )

    {:ok, _meeting_type} =
      MeetingTypes.update_meeting_type(meeting_type, %{
        "custom_fields" => [
          %{
            "id" => @question,
            "type" => "single_select",
            "label" => "Region",
            "required" => true,
            "position" => 0,
            "options" => for(i <- 1..8, do: %{"key" => "k#{i}", "label" => "Option #{i}"})
          }
        ]
      })

    {profile, Slugs.effective_slug(meeting_type)}
  end
end
