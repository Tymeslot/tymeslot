defmodule TymeslotWeb.E2E.EmbedPreviewTest do
  @moduledoc """
  The Live Preview on `/dashboard/embed`: the `EmbedPreview` hook rebuilds
  the preview from the options the organiser picks.

  The server only renders the choices onto the preview container's `data-*`
  attributes (covered by the embed settings LiveView tests); the iframe, the
  popup button and the modal are drawn by the hook in the browser, so only a
  browser can show the preview following a change. Both modes are the
  organiser's own preview, so the framed page must show the owner-preview
  notice: the signed token that makes a booking there a simulation.
  """
  use TymeslotWeb.BrowserCase, async: false

  alias Tymeslot.MeetingTypes

  @moduletag :e2e
  @moduletag :dashboard
  @moduletag sync: :browser

  @container "#live-preview-container"

  test "the live preview follows the layout, language, width and mode picked",
       %{conn: conn} do
    {conn, user} = log_in_via_browser(conn)
    make_bookable(user)

    conn =
      conn
      |> resize_window(1280, 900)
      |> visit("/dashboard/embed")
      |> wait_for_live()
      |> show_tab("preview")

    # The defaults: an inline frame in the column layout, in the browser's
    # language.
    within_frame(conn, "#{@container} iframe", fn frame ->
      frame
      |> assert_attached("html[lang='en'][data-embed-layout='column']")
      |> assert_has("[data-phx-main].phx-connected")
      |> assert_has("[data-testid='preview-notice']")
    end)

    # Picked on the options tab, the choices rebuild the frame.
    conn =
      conn
      |> show_tab("options")
      |> pick_option("embed-layout", "Default")
      |> pick_option("embed-language", "Deutsch")
      |> fill_field("#embed-max-width", "600")
      |> assert_attached("#{@container}[data-max-width='600'][data-locale='de']")
      |> show_tab("preview")

    assert evaluate_script(conn, """
           return Math.round(document.querySelector('#{@container} iframe')
             .getBoundingClientRect().width);
           """) == 600

    within_frame(conn, "#{@container} iframe", fn frame ->
      frame
      |> assert_attached("html[lang='de'][data-embed-layout='default']")
      |> assert_has("[data-phx-main].phx-connected")
    end)

    # Popup mode: the preview becomes the snippet's button, labelled in the
    # embed's language, and it opens the booking page in the loader's modal,
    # still as the organiser's simulated preview.
    conn
    |> show_tab("options")
    |> click(".embed-option-card[phx-value-type='popup']")
    |> assert_attached("#{@container}[data-embed-type='popup']")
    |> show_tab("preview")
    |> refute_has("#{@container} iframe")
    |> click("#{@container} button", "Termin buchen")
    |> assert_has("#tymeslot-modal[role='dialog']")
    |> within_frame("#tymeslot-modal iframe", fn frame ->
      frame
      |> assert_attached("html[lang='de']")
      |> assert_has("[data-phx-main].phx-connected")
      |> assert_has("[data-testid='preview-notice']")
    end)
    |> click("#tymeslot-modal [data-tymeslot-close]")
    |> refute_attached("#tymeslot-modal")
  end

  defp show_tab(conn, tab) do
    conn
    |> click("#embed-settings-tabs-tab-#{tab}")
    |> assert_has("#embed-settings-tabs-panel-#{tab}")
  end

  # Opens one of the dashboard's `<.select>`s and clicks the option labelled
  # `label`.
  defp pick_option(conn, id, label) do
    conn
    |> click("##{id}-trigger")
    |> click("##{id}-panel [role='option']", label)
    |> assert_has("##{id}-trigger[aria-expanded='false']")
  end

  defp make_bookable(user) do
    insert(:calendar_integration, user_id: user.id, user: user)

    {:ok, _meeting_type} =
      MeetingTypes.create_meeting_type(%{
        user_id: user.id,
        name: "Embed Preview Check",
        duration_minutes: 30,
        is_active: true
      })
  end
end
