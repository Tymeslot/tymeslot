defmodule TymeslotWeb.E2E.EmbedPrimaryColourTest do
  @moduledoc """
  An embed's `data-primary-color` must repaint the booking page it frames.

  `embed.js` turns the attribute into `?primary-color=` on the iframe URL
  (pinned in `assets/js/__tests__/embed.test.js`). This frames that URL in a
  real browser, through the embed token, the cookie-free embed socket and the
  embed auth hook, and reads the colours the page actually resolved, in every
  theme.

  The URL is framed rather than visited: only a framed page connects over
  `/embed-live` and goes through the embed token; a top-level visit is served
  as an ordinary page (`EmbedTokenPlug`, `Sec-Fetch-Dest: document`).
  The host page is same-origin (`frame-ancestors` allows `'self'` whenever
  the profile has an allowlist) and frames with `referrerpolicy="no-referrer"`,
  so the embed token takes its parent origin from `?parent-origin=`, as it
  does for an embedder that strips the Referer.
  """
  use TymeslotWeb.BrowserCase, async: false

  alias Ecto.Changeset
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias TymeslotWeb.ThemeTestMatrix

  @moduletag :e2e
  @moduletag :themes
  @moduletag sync: :browser

  @override "#e11d48"
  @parent_origin "http://embedder.test"

  # The language switcher's dropdown panel, by the id the dropdown gives it
  # (`language-switcher-dropdown-panel`), not by a theme's styling classes.
  @language_panel "language-switcher-dropdown-panel"

  test "the embed's primary colour reaches the rendered page in every theme",
       %{conn: conn} do
    profile = create_embeddable_profile()
    conn = visit(conn, "/#{profile.username}")

    for theme_id <- ThemeTestMatrix.ids() do
      {default_primary, default_solid} =
        framed_colours(conn, embed_path(profile.username, theme_id, nil))

      {primary, solid} = framed_colours(conn, embed_path(profile.username, theme_id, @override))

      refute default_primary == @override
      assert primary == @override, "theme #{theme_id}: page resolved #{primary}"

      refute solid == default_solid,
             "theme #{theme_id}: the filled-control surface did not follow the override"
    end
  end

  test "a language switch inside the frame keeps the page embedded and its colour",
       %{conn: conn} do
    # The switcher issues a full redirect inside the iframe. The URL it builds
    # must carry the embed parameters, or the page comes back without its
    # embed token and falls back to the organiser's theme, layout and colour.
    profile = create_embeddable_profile()
    theme_id = List.last(ThemeTestMatrix.ids())

    path =
      embed_path(profile.username, theme_id, @override) <>
        "&" <> URI.encode_query(%{"layout" => "column"})

    frame =
      conn
      |> visit("/#{profile.username}")
      |> frame(path)
      |> click("#language-switcher-dropdown button[aria-controls='#{@language_panel}']")
      |> click("##{@language_panel} button[phx-value-locale='de']")
      |> assert_attached("html[lang='de'][data-embedded][data-embed-layout='column']")
      |> assert_has("[data-phx-main].phx-connected")

    primary = root_property(frame, "--theme-primary")
    assert primary == @override, "after the switch the page resolved #{primary}"

    assert root_attribute(frame, "class") =~ "theme-#{theme_id} "
  end

  # Frames `path` in a fresh iframe on the host page, waits for its LiveView to
  # connect (a rejected embed redirects to `/embed-unavailable`, which has no
  # LiveView, so this fails loudly rather than reading the wrong page), and
  # reads the resolved primary and filled-control colours inside it.
  defp framed_colours(conn, path) do
    frame = frame(conn, path)
    {root_property(frame, "--theme-primary"), root_property(frame, "--theme-primary-solid")}
  end

  # Replaces the host page's iframe with one framing `path`, and returns the
  # session pointed inside it, once its LiveView has connected.
  defp frame(conn, path) do
    conn
    |> execute_script(
      """
      document.getElementById("embed-frame")?.remove();
      const frame = document.createElement("iframe");
      frame.id = "embed-frame";
      frame.referrerPolicy = "no-referrer";
      frame.style.width = "1000px";
      frame.style.height = "800px";
      frame.src = arguments[0];
      document.body.appendChild(frame);
      """,
      [path]
    )
    |> frame_session("#embed-frame")
    |> assert_has("[data-phx-main].phx-connected")
  end

  defp root_attribute(frame, name) do
    evaluate_script(frame, "return document.documentElement.getAttribute(arguments[0]);", [name])
  end

  defp root_property(frame, name) do
    evaluate_script(
      frame,
      "return getComputedStyle(document.documentElement).getPropertyValue(arguments[0]).trim();",
      [name]
    )
  end

  defp embed_path(username, theme_id, colour) do
    query =
      [{"embed", "1"}, {"parent-origin", @parent_origin}, {"theme", theme_id}] ++
        if(colour, do: [{"primary-color", colour}], else: [])

    "/#{username}?" <> URI.encode_query(query)
  end

  defp create_embeddable_profile do
    user = create_onboarded_user()
    insert(:calendar_integration, user_id: user.id, user: user)

    {:ok, _meeting_type} =
      MeetingTypes.create_meeting_type(%{
        user_id: user.id,
        name: "Embed Colour Check",
        duration_minutes: 30,
        is_active: true
      })

    user.id
    |> Profiles.get_profile()
    |> Changeset.change(allowed_embed_domains: ["embedder.test"])
    |> Repo.update!()
  end
end
