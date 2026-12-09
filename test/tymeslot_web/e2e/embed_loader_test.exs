defmodule TymeslotWeb.E2E.EmbedLoaderTest do
  @moduledoc """
  The embed loader, `priv/static/embed.js`, run on a host page of another
  origin, as an embedder's site runs it.

  The host page is served by a small Bandit server the test starts on
  `127.0.0.1` and a free port, while the app answers on `localhost`, so the
  booking page is framed cross-site: through the embed token, the cookie-free
  embed socket and the signed parent origin the embed auth hook checks
  against the organiser's allowlist. The loader's URL building is pinned in
  `assets/js/__tests__/embed.test.js`; this module proves the pieces meet in a
  real browser: what the framed page renders, the popup's open, close and
  focus behaviour, the floating button, and the frame's height following the
  `tymeslot-resize` messages `iframe_embed.js` posts.
  """
  use TymeslotWeb.BrowserCase, async: false

  import Tymeslot.TestHelpers.Eventually

  alias Ecto.Changeset
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias TymeslotWeb.E2E.HostSite

  @moduletag :e2e
  @moduletag :themes
  @moduletag sync: :browser

  @window {1280, 900}

  # What `iframe_embed.js` measures and posts: the booker's outer container,
  # margins included.
  @measure_content """
  const main = document.getElementsByClassName('main')[0] ||
    document.getElementsByTagName('main')[0] || document.documentElement;
  const s = getComputedStyle(main);
  return Math.ceil(parseFloat(s.height) + (parseFloat(s.marginTop) || 0) +
    (parseFloat(s.marginBottom) || 0));
  """

  test "an inline embed renders the page its attributes ask for and follows its height",
       %{conn: conn} do
    profile = create_embeddable_profile(["127.0.0.1"])

    site =
      HostSite.start!(%{
        "/" =>
          HostSite.page("""
          <div id="tymeslot-booking" data-username="#{profile.username}" data-theme="1"
               data-locale="de" data-layout="column" data-initial-height="250"
               data-max-width="720"></div>
          """)
      })

    frame = "#tymeslot-booking iframe[title='Booking Widget']"
    wrapper = "#tymeslot-booking > div"

    conn =
      conn
      |> resize(@window)
      |> visit(site <> "/")
      |> assert_has(frame)

    # `data-max-width` caps the wrapper on a host page wider than it.
    assert evaluate_script(conn, rect_width_js(wrapper)) == 720

    # The framed page is the one the attributes asked for, connected over the
    # embed socket: a parent origin off the allowlist would have redirected it
    # to the unavailable notice instead.
    conn
    |> within_frame(frame, fn frame ->
      frame
      |> assert_attached("html.quill-theme[lang='de'][data-embedded][data-embed-layout='column']")
      |> assert_has("[data-phx-main].phx-connected")
      |> assert_has("[data-testid='duration-option']")
    end)
    |> refute_attached(".tymeslot-loader")

    # The wrapper leaves its 250px placeholder for the content's height...
    assert_wrapper_height(conn, frame, wrapper, & &1)
    assert wrapper_height(conn, wrapper) != 250

    # ...grows with the content...
    set_content_min_height(conn, frame, "1700px")
    assert_wrapper_height(conn, frame, wrapper, & &1)
    assert wrapper_height(conn, wrapper) >= 1700

    # ...and shrinks back with it, leaving no dead space under the booker.
    set_content_min_height(conn, frame, "")
    assert_wrapper_height(conn, frame, wrapper, & &1)
    assert wrapper_height(conn, wrapper) < 1700
  end

  test "the popup opens over the host page, keeps focus in, and closes three ways",
       %{conn: conn} do
    profile = create_embeddable_profile(["127.0.0.1"])

    site =
      HostSite.start!(%{
        "/" =>
          HostSite.page("""
          <a id="before" href="#top">Before</a>
          <button id="book" type="button"
                  onclick="TymeslotBooking.open('#{profile.username}', {theme: '1'})">Book</button>
          <div style="height: 3000px"></div>
          """)
      })

    modal_frame = "#tymeslot-modal iframe[title='Booking Widget']"
    modal_wrapper = "#tymeslot-modal [data-tymeslot-frame]"

    # Escape closes it, hands the page its scrolling back and puts focus on
    # the trigger. Pressed straight after opening, with focus still on the
    # close button, it is the host page's own handler that closes it; Escape
    # from inside the booking frame has a feature of its own below.
    conn =
      conn
      |> resize(@window)
      |> visit(site <> "/")
      |> open_popup()
      |> press_key("Escape")
      |> assert_closed("book")
      |> open_popup()

    # The modal frames the booking page and caps its height at the window's,
    # less the headroom the close button sits in.
    within_frame(conn, modal_frame, fn frame ->
      frame
      |> assert_attached("html.quill-theme[data-embedded]")
      |> assert_has("[data-phx-main].phx-connected")
      # The pointer reaches through the overlay to the framed page.
      |> mouse_move("[data-testid='duration-option']")
      |> assert_has("[data-testid='duration-option']:hover")
    end)

    # The overview starts shorter than the cap, so the frame first follows
    # the content and only the 1700px content below meets the cap.
    cap = evaluate_script(conn, "return window.innerHeight - 100;")
    assert content_height(conn, modal_frame) < cap
    assert_wrapper_height(conn, modal_frame, modal_wrapper, & &1)

    set_content_min_height(conn, modal_frame, "1700px")
    assert_wrapper_height(conn, modal_frame, modal_wrapper, fn _content -> cap end)

    # The close button.
    conn
    |> click("#tymeslot-modal [data-tymeslot-close]")
    |> assert_closed("book")
    # A click on the backdrop, beside the dialog, the way a pointer makes it:
    # 8px inside the window's top-left corner, the overlay's own padding.
    |> open_popup()
    |> mouse_move({8, 8})
    |> mouse_down()
    |> mouse_up()
    |> assert_closed("book")
    # Shift+Tab from the dialog's first control wraps to its last, the
    # booking frame, rather than escaping to the host page behind it.
    |> open_popup()
    |> press_key("Shift+Tab")
    |> assert_focus("modal-iframe")
    |> click("#tymeslot-modal [data-tymeslot-close]")
    |> assert_closed("book")
  end

  test "Escape inside the booking frame closes the popup, unless the page takes it itself",
       %{conn: conn} do
    profile = create_embeddable_profile(["127.0.0.1"])

    site =
      HostSite.start!(%{
        "/" =>
          HostSite.page("""
          <button id="book" type="button"
                  onclick="TymeslotBooking.open('#{profile.username}', {theme: '1'})">Book</button>
          """)
      })

    modal_frame = "#tymeslot-modal iframe[title='Booking Widget']"
    switcher = "#language-switcher-dropdown"

    # Clicking the booking page's language switcher puts focus inside the
    # frame, where the host page's own Escape handler never hears a key.
    conn
    |> resize(@window)
    |> visit(site <> "/")
    |> open_popup()
    |> within_frame(modal_frame, fn frame ->
      frame
      |> assert_has("[data-phx-main].phx-connected")
      |> click("#{switcher} > button")
      |> assert_has("#{switcher}-panel")
      # The first Escape is the dropdown's: it closes alone, the popup stays.
      |> press_key("Escape")
      |> refute_attached("#{switcher}-panel")
    end)
    |> assert_has("#tymeslot-modal[role='dialog']")
    # The next one, nothing on the page taking it, closes the popup. The
    # keyboard types into whatever has focus, still the frame's document.
    |> tap(fn conn ->
      assert evaluate_script(
               conn,
               "return document.activeElement.matches(#{inspect(modal_frame)});"
             )
    end)
    |> press_key("Escape")
    |> assert_closed("book")
  end

  test "the floating button opens the popup in the embed's language",
       %{conn: conn} do
    profile = create_embeddable_profile(["127.0.0.1"])

    site =
      HostSite.start!(%{
        "/" =>
          HostSite.page("", """
          <script>
            TymeslotBooking.initFloating('#{profile.username}',
              {theme: '1', locale: 'de', buttonColor: '#e11d48'});
          </script>
          """)
      })

    button = "#tymeslot-floating-button"

    conn =
      conn
      |> resize(@window)
      |> visit(site <> "/")
      |> assert_has("#{button}[aria-label='Termin buchen']")

    placement =
      evaluate_script(conn, """
      const b = document.querySelector('#{button}');
      const r = b.getBoundingClientRect();
      return {
        colour: getComputedStyle(b).backgroundColor,
        right: Math.round(window.innerWidth - r.right),
        bottom: Math.round(window.innerHeight - r.bottom)
      };
      """)

    assert placement == %{"colour" => "rgb(225, 29, 72)", "right" => 24, "bottom" => 24}

    conn
    |> click(button)
    |> assert_has("#tymeslot-modal[role='dialog'][aria-label='Buchungs-Widget']")
    |> assert_has("[data-tymeslot-close][aria-label='Buchungs-Widget schließen']")
    |> assert_focus("close")
    |> press_key("Escape")
    |> refute_attached("#tymeslot-modal")
    |> assert_focus("tymeslot-floating-button")
    |> click(button)
    |> within_frame("#tymeslot-modal iframe[title='Booking Widget']", fn frame ->
      frame
      |> assert_attached("html[lang='de'][data-embedded]")
      |> assert_has("[data-phx-main].phx-connected")
    end)
    |> click("#tymeslot-modal [data-tymeslot-close]")
    |> refute_attached("#tymeslot-modal")
    |> assert_focus("tymeslot-floating-button")
  end

  test "a host page off the organiser's allowlist gets the unavailable notice",
       %{conn: conn} do
    profile = create_embeddable_profile(["embedder.test"])

    # The notice tells the embedder why only when it knows the parent origin
    # the token vouched for; a broken token reaches the same notice without
    # one, so the message is what shows the allowlist said no.
    site =
      HostSite.start!(%{
        "/" =>
          HostSite.page("""
          <script>
            window.__messages = [];
            window.addEventListener("message", (event) => window.__messages.push(event.data?.type));
          </script>
          <div id="tymeslot-booking" data-username="#{profile.username}"></div>
          """)
      })

    conn =
      conn
      |> resize(@window)
      |> visit(site <> "/")
      |> within_frame("#tymeslot-booking iframe[title='Booking Widget']", fn frame ->
        frame
        |> assert_has("h1", text: "This booking page can’t be embedded here")
        |> refute_has("[data-testid='duration-option']")
      end)

    eventually(
      fn ->
        "tymeslot-embed-blocked" in evaluate_script(conn, "return window.__messages;")
      end,
      timeout: 3_000,
      message: "the notice never told the host page the embed was blocked"
    )
  end

  defp resize(conn, {width, height}), do: resize_window(conn, width, height)

  # Opens the popup from the host page's button and checks the dialog took
  # the focus and the page's scrolling.
  defp open_popup(conn) do
    conn
    |> click("#book")
    |> assert_has("#tymeslot-modal[role='dialog'][aria-modal='true']")
    |> assert_focus("close")
    |> Kernel.tap(fn conn ->
      assert evaluate_script(conn, "return document.body.style.overflow;") == "hidden"
    end)
  end

  # The dialog is gone, the page scrolls again and the focus is back on the
  # element that opened it.
  defp assert_closed(conn, trigger_id) do
    conn = refute_attached(conn, "#tymeslot-modal")
    assert_focus(conn, trigger_id)
    assert evaluate_script(conn, "return document.body.style.overflow;") == ""
    conn
  end

  # Names the host page's focused element: "close" for the dialog's close
  # button, "modal-iframe" for the dialog's booking frame, else its id.
  defp assert_focus(conn, expected) do
    eventually(
      fn ->
        assert evaluate_script(conn, """
               const a = document.activeElement;
               if (!a) return null;
               if (a.hasAttribute('data-tymeslot-close')) return 'close';
               const modal = document.getElementById('tymeslot-modal');
               if (a.tagName === 'IFRAME' && modal && modal.contains(a)) return 'modal-iframe';
               return a.id || a.tagName.toLowerCase();
               """) == expected
      end,
      timeout: 3_000
    )

    conn
  end

  # Waits until the wrapper's applied height is `expected.(content)`, where
  # `content` is the framed page's height measured as `iframe_embed.js`
  # measures it. Both are re-read on every attempt, since the page posts on a
  # 50ms loop and a shrink only once it has held for a tick.
  defp assert_wrapper_height(conn, frame, wrapper, expected) do
    eventually(
      fn ->
        content = content_height(conn, frame)
        assert wrapper_height(conn, wrapper) == expected.(content)
      end,
      timeout: 5_000,
      interval: 100
    )
  end

  # The framed content's height, as `iframe_embed.js` measures it.
  defp content_height(conn, frame) do
    conn
    |> frame_session(frame)
    |> evaluate_script(@measure_content)
  end

  defp wrapper_height(conn, wrapper) do
    evaluate_script(
      conn,
      "return parseFloat(document.querySelector(#{Jason.encode!(wrapper)}).style.height);"
    )
  end

  defp set_content_min_height(conn, frame, value) do
    within_frame(conn, frame, fn frame ->
      execute_script(frame, """
      const main = document.getElementsByClassName('main')[0] ||
        document.getElementsByTagName('main')[0];
      main.style.minHeight = #{Jason.encode!(value)};
      """)
    end)
  end

  defp rect_width_js(selector),
    do:
      "return Math.round(document.querySelector(#{Jason.encode!(selector)}).getBoundingClientRect().width);"

  defp create_embeddable_profile(domains) do
    user = create_onboarded_user()
    insert(:calendar_integration, user_id: user.id, user: user)

    {:ok, _meeting_type} =
      MeetingTypes.create_meeting_type(%{
        user_id: user.id,
        name: "Embed Loader Check",
        duration_minutes: 30,
        is_active: true
      })

    user.id
    |> Profiles.get_profile()
    |> Changeset.change(allowed_embed_domains: domains)
    |> Repo.update!()
  end
end
