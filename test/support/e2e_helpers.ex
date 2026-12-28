defmodule TymeslotWeb.E2EHelpers do
  @moduledoc """
  Shared browser helpers for E2E tests, on top of the `PhoenixTest` and
  `PhoenixTest.Playwright` API that `TymeslotWeb.BrowserCase` imports.

  Everything here takes and (unless it returns a value read from the page)
  returns the Playwright session, so it pipes with the `PhoenixTest` calls.
  The few Playwright operations `PhoenixTest.Playwright` does not wrap
  (viewport size, mouse wheel, keyboard modifiers, permissions, frames, the
  DevTools protocol) go to the Playwright server directly through
  `PlaywrightEx`.
  """

  import ExUnit.Assertions
  import PhoenixTest
  import PhoenixTest.Playwright, only: [click: 2]

  alias PhoenixTest.Playwright
  alias PhoenixTest.Playwright.Config
  alias PlaywrightEx.Frame
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Factory
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.ProfileQueries

  @default_password "Password123!"

  # The narrowest viewport the design system targets, and the one the booking
  # themes are already guarded at in `EmbedSizesMatrixTest`. Keeping a single
  # floor across the suite means "fits on a phone" means the same thing
  # everywhere. The height matches the mobile viewport in `DashboardTourTest`.
  @mobile_viewport {320, 844}

  # Sub-pixel layout can report an element's right edge a fraction of a pixel
  # past innerWidth even when the page genuinely fits.
  @overflow_tolerance 1

  @doc """
  Returns the default password used by the user factory.
  """
  @spec default_password() :: String.t()
  def default_password, do: @default_password

  @doc """
  Logs in a user via the browser login form.

  Creates a verified user (with onboarding completed and a profile) from the
  given attributes, then navigates to `/auth/login`, fills the form, and waits
  for the dashboard to load.

  `timezone:` gives the user that time zone before they log in. Set it here
  rather than afterwards: an open dashboard follows a changed zone by reading
  its data again, and a test that then visits another page kills it in
  mid-query. The page and the test share one sandbox connection, so the next
  page waits for it until the test times out.

  Returns `{conn, user}`.
  """
  @spec log_in_via_browser(Playwright.t(), map(), keyword()) ::
          {Playwright.t(), UserSchema.t()}
  def log_in_via_browser(conn, user_attrs \\ %{}, opts \\ []) do
    user = create_onboarded_user(user_attrs)

    if timezone = opts[:timezone] do
      {:ok, _profile} = user.id |> Profiles.get_profile() |> Profiles.update_timezone(timezone)
    end

    conn = conn |> submit_login(user) |> wait_for_dashboard()
    {conn, user}
  end

  @doc """
  Signs `user` in through the login form with the factory's password and
  returns as soon as the form is submitted, for a user whose sign-in does
  not land on the dashboard (one still to onboard, say).
  """
  @spec submit_login(Playwright.t(), UserSchema.t()) :: Playwright.t()
  def submit_login(conn, user) do
    conn
    |> visit("/auth/login")
    |> wait_for_live()
    |> fill_field("input[name='email']", user.email)
    |> fill_field("#password-input", @default_password)
    |> click("button[type='submit']")
  end

  @doc """
  Waits for the page's LiveView to connect.

  `[data-phx-main]` alone is not enough: the server renders it into the static
  HTML, so it is there before the JavaScript bundle has even run. A click in
  that window reaches a button with no one listening, and one that lands after
  the bundle has run but before the channel has joined is dropped by the
  LiveView client (`pushWithReply` answers "no connection" without sending
  anything). Either way the event never reaches the server and nothing reports
  it. The client adds `phx-connected` to the root once the join succeeds, so
  that is what makes the page interactive.
  """
  @spec wait_for_live(Playwright.t()) :: Playwright.t()
  def wait_for_live(conn), do: assert_has(conn, "[data-phx-main].phx-connected")

  @doc """
  Waits for the dashboard to appear after login, with its LiveView connected
  (see `wait_for_live/1`).
  """
  @spec wait_for_dashboard(Playwright.t()) :: Playwright.t()
  def wait_for_dashboard(conn) do
    conn
    |> assert_has("#dashboard-root")
    |> wait_for_live()
  end

  @doc """
  Creates a verified user with onboarding completed and a profile.

  This is the typical starting state for tests that need an authenticated
  user who can access the dashboard without being redirected to onboarding.
  """
  @spec create_onboarded_user(map()) :: UserSchema.t()
  def create_onboarded_user(attrs \\ %{}) do
    user =
      Factory.insert(
        :user,
        Map.merge(%{onboarding_completed_at: DateTime.utc_now(:second)}, attrs)
      )

    {:ok, profile} = Profiles.get_or_create_profile(user.id)

    # Ensure the profile has a username so tests that build URLs like
    # /:username/... don't generate nil-based paths.
    unless profile.username do
      username = Profiles.generate_default_username(user.id)
      {:ok, _profile} = ProfileQueries.update_username(profile, username)
    end

    user
  end

  # ── Forms ──────────────────────────────────────────────────────────────

  @doc """
  Fills the field `selector` matches with `value`, as `PhoenixTest.fill_in/3`
  does for a labelled one, then blurs it and waits for the LiveView to answer
  any `phx-change` or `phx-blur` event that sent. For the fields a test
  reaches by name or id rather than by label.

  The wait matters for the next field. A reply that lands after it was
  filled re-renders the form, and LiveView writes the server's value into
  every input that does not have focus, so an earlier field's late reply
  empties the field filled after it.

  With `blur: false` the field keeps focus, for a key pressed in it next
  (Enter to submit) where leaving it would itself do something, such as a
  `phx-blur` save.
  """
  @spec fill_field(Playwright.t(), String.t(), String.t(), keyword()) :: Playwright.t()
  def fill_field(conn, selector, value, opts \\ []) do
    frame_call!(conn, &Frame.fill(&1, selector: selector, value: value, timeout: timeout()))

    if Keyword.get(opts, :blur, true),
      do: frame_call!(conn, &Frame.blur(&1, selector: selector, timeout: timeout()))

    refute_attached(conn, ".phx-change-loading, .phx-blur-loading")
  end

  @doc """
  Picks the files at `paths` in the file input `selector` matches, as the
  browser's file picker would, whether the page shows the input or keeps it
  hidden behind a button of its own.
  """
  @spec attach_file(Playwright.t(), String.t(), Path.t() | [Path.t()]) :: Playwright.t()
  def attach_file(conn, selector, paths) do
    local_paths = paths |> List.wrap() |> Enum.map(&Path.expand/1)

    frame_call!(
      conn,
      &Frame.set_input_files(&1, selector: selector, local_paths: local_paths, timeout: timeout())
    )

    conn
  end

  # ── Reading the page ───────────────────────────────────────────────────

  @doc """
  Runs `body` as the body of a JavaScript function in the page and returns
  what its `return` statement yields. `args` reach the function as its
  `arguments`.
  """
  @spec evaluate_script(Playwright.t(), String.t(), list()) :: term()
  def evaluate_script(conn, body, args \\ []) do
    expression = "(args) => (function () {\n#{body}\n}).apply(null, args)"

    frame_call!(
      conn,
      &Frame.evaluate(&1,
        expression: expression,
        is_function: true,
        arg: args,
        timeout: timeout()
      )
    )
  end

  @doc """
  Runs `body` as a JavaScript function body in the page, for its effect.
  """
  @spec execute_script(Playwright.t(), String.t(), list()) :: Playwright.t()
  def execute_script(conn, body, args \\ []) do
    evaluate_script(conn, body, args)
    conn
  end

  @doc """
  The trimmed `textContent` of every element `selector` matches, in document
  order. Reads the page as it stands, without waiting: assert on what must be
  there first.
  """
  @spec texts(Playwright.t(), String.t()) :: [String.t()]
  def texts(conn, selector) do
    evaluate_script(
      conn,
      "return Array.from(document.querySelectorAll(arguments[0])).map(el => el.textContent.trim());",
      [selector]
    )
  end

  @doc """
  The value of attribute `name` on every element `selector` matches, in
  document order (`nil` where it is absent). Reads without waiting, like
  `texts/2`. With `visible: true`, only the elements the page shows count,
  as for a click.
  """
  @spec attrs(Playwright.t(), String.t(), String.t(), keyword()) :: [String.t() | nil]
  def attrs(conn, selector, name, opts \\ []) do
    evaluate_script(
      conn,
      """
      return Array.from(document.querySelectorAll(arguments[0]))
        .filter(el => !arguments[2] || el.checkVisibility())
        .map(el => el.getAttribute(arguments[1]));
      """,
      [selector, name, Keyword.get(opts, :visible, false)]
    )
  end

  @doc """
  Whether any element `selector` matches is visible right now, without
  waiting: for a branch on what the page shows, where a waiting assertion
  would sit out its whole timeout before answering no. A hidden match ahead
  of a visible one in the DOM does not count against it.
  """
  @spec present?(Playwright.t(), String.t()) :: boolean()
  def present?(conn, selector) do
    frame_call!(
      conn,
      &Frame.is_visible(&1,
        selector: "css=#{selector} >> visible=true >> nth=0",
        timeout: timeout()
      )
    )
  end

  @doc """
  Waits until `selector` matches an element in the DOM, visible or not.
  `PhoenixTest.assert_has/3` only counts visible elements. With `count:`,
  waits for exactly that many.
  """
  @spec assert_attached(Playwright.t(), String.t(), keyword()) :: Playwright.t()
  def assert_attached(conn, selector, opts \\ []) do
    assert expect(conn, selector, opts, false),
           "Expected #{inspect(selector)} in the DOM #{inspect(opts)}"

    conn
  end

  @doc """
  Waits until `selector` matches nothing in the DOM, visible or not.
  """
  @spec refute_attached(Playwright.t(), String.t()) :: Playwright.t()
  def refute_attached(conn, selector) do
    # A negated expectation answers whether the element is still there.
    refute expect(conn, selector, [], true), "Expected #{inspect(selector)} not to be in the DOM"
    conn
  end

  defp expect(conn, selector, opts, is_not) do
    css = "css=" <> selector

    params =
      case Keyword.fetch(opts, :count) do
        {:ok, count} -> [expression: "to.have.count", expected_number: count, selector: css]
        :error -> [expression: "to.be.attached", selector: css <> " >> nth=0"]
      end

    {:ok, result} =
      frame_call(conn, &Frame.expect(&1, [is_not: is_not, timeout: timeout()] ++ params))

    result
  end

  # ── Viewport ───────────────────────────────────────────────────────────

  @doc """
  Sets the page's viewport to `width` by `height` CSS pixels.
  """
  @spec resize_window(Playwright.t(), pos_integer(), pos_integer()) :: Playwright.t()
  def resize_window(conn, width, height) do
    page_send!(conn, :set_viewport_size, %{viewport_size: %{width: width, height: height}})
  end

  @doc """
  Resizes the browser to the narrowest viewport the design system targets.

  Resize *before* navigating rather than after. Measuring a page that was laid
  out wide and then squeezed races any width transition still in flight; a
  fresh load at the target width does not.
  """
  @spec resize_to_mobile(Playwright.t()) :: Playwright.t()
  def resize_to_mobile(conn) do
    {width, height} = @mobile_viewport
    resize_window(conn, width, height)
  end

  # ── Input devices ──────────────────────────────────────────────────────

  @doc """
  Moves the mouse to `{x, y}` in viewport coordinates, in `steps` moves
  (default 1), or onto the first visible element `selector` matches.

  An element is aimed at as Playwright aims a click: scrolled into view if
  it is not, waited for until it is visible and still, and found in the
  page's coordinates, so one inside the frame a `within_frame/3` session
  points at is hit where it is drawn.
  """
  @spec mouse_move(Playwright.t(), String.t() | {number(), number()}, keyword()) :: Playwright.t()
  def mouse_move(conn, target, opts \\ [])

  def mouse_move(conn, {x, y}, opts) do
    page_send!(conn, :mouse_move, %{x: x, y: y, steps: Keyword.get(opts, :steps, 1)})
  end

  def mouse_move(conn, selector, []) when is_binary(selector) do
    frame_call!(
      conn,
      &Frame.hover(&1, selector: "css=#{selector} >> visible=true >> nth=0", timeout: timeout())
    )

    conn
  end

  @doc "Presses the mouse button down where the mouse is."
  @spec mouse_down(Playwright.t()) :: Playwright.t()
  def mouse_down(conn), do: page_send!(conn, :mouse_down, %{button: "left", click_count: 1})

  @doc "Releases the mouse button where the mouse is."
  @spec mouse_up(Playwright.t()) :: Playwright.t()
  def mouse_up(conn), do: page_send!(conn, :mouse_up, %{button: "left", click_count: 1})

  @doc """
  Turns the mouse wheel by `delta_x` and `delta_y` pixels where the mouse is.
  Move the mouse over the target first.
  """
  @spec mouse_wheel(Playwright.t(), number(), number()) :: Playwright.t()
  def mouse_wheel(conn, delta_x, delta_y) do
    page_send!(conn, :mouse_wheel, %{delta_x: delta_x, delta_y: delta_y})
  end

  @doc """
  Holds `key` (`"Control"`, `"Shift"`, ...) down while `fun` runs on the
  session, then releases it, so mouse input inside `fun` carries the
  modifier.
  """
  @spec with_key_held(Playwright.t(), String.t(), (Playwright.t() -> Playwright.t())) ::
          Playwright.t()
  def with_key_held(conn, key, fun) do
    page_send!(conn, :keyboard_down, %{key: key})

    try do
      fun.(conn)
    after
      page_send!(conn, :keyboard_up, %{key: key})
    end
  end

  @doc """
  Presses `key` on whatever has focus, as a user typing on the keyboard
  would. `PhoenixTest.Playwright.press/3` focuses an element first.
  """
  @spec press_key(Playwright.t(), String.t()) :: Playwright.t()
  def press_key(conn, key), do: page_send!(conn, :keyboard_press, %{key: key})

  @doc """
  Sends one DevTools protocol command to the page, for the input Playwright
  has no API for (a multi-touch gesture: `Input.dispatchTouchEvent`). Returns
  the session.
  """
  @spec cdp(Playwright.t(), String.t(), map()) :: Playwright.t()
  def cdp(conn, method, params) do
    session = cdp_session(conn)
    send!(session, :send, %{method: method, params: params})
    conn
  end

  defp cdp_session(conn) do
    key = {__MODULE__, :cdp_session, page_id(conn)}

    case Process.get(key) do
      nil ->
        %{session: %{guid: guid}} =
          send!(context_id(conn), :newCDPSession, %{page: %{guid: page_id(conn)}})

        Process.put(key, guid)
        guid

      guid ->
        guid
    end
  end

  # ── Permissions ────────────────────────────────────────────────────────

  @doc """
  Grants `permissions` (`"clipboard-read"`, `"notifications"`, ...) to every
  origin in the session's browser context, replacing any granted before. An
  empty list revokes them all, so a permission prompt is answered "block".
  """
  @spec grant_permissions(Playwright.t(), [String.t()]) :: Playwright.t()
  def grant_permissions(conn, permissions) do
    send!(context_id(conn), :clear_permissions, %{})

    if permissions != [],
      do: send!(context_id(conn), :grant_permissions, %{permissions: permissions})

    conn
  end

  # ── Frames ─────────────────────────────────────────────────────────────

  @doc """
  Runs `fun` with the session pointed at the document inside the iframe
  `iframe_selector` matches, and returns the session pointed back at the
  page. Everything in `fun` (`assert_has`, `click`, `evaluate_script`, ...)
  acts inside the frame, cross-origin or not.
  """
  @spec within_frame(Playwright.t(), String.t(), (Playwright.t() -> term())) :: Playwright.t()
  def within_frame(conn, iframe_selector, fun) do
    conn |> frame_session(iframe_selector) |> fun.()
    conn
  end

  @doc """
  The session pointed at the document inside the iframe `iframe_selector`
  matches, once that iframe is in the DOM, for reading values out of the
  frame. `within_frame/3` is the form that pipes.
  """
  @spec frame_session(Playwright.t(), String.t()) :: Playwright.t()
  def frame_session(conn, iframe_selector) do
    element =
      frame_call!(
        conn,
        &Frame.wait_for_selector(&1,
          selector: iframe_selector,
          state: "attached",
          timeout: timeout()
        )
      )

    %{frame: %{guid: frame_id}} = send!(element.guid, :content_frame, %{})
    %{conn | frame_id: frame_id}
  end

  # ── Overflow ───────────────────────────────────────────────────────────

  @doc """
  Asserts no element extends past the right edge of the viewport.

  Measures each element's own `getBoundingClientRect().right` rather than
  `document.documentElement.scrollWidth`. That is not a refinement, it is the
  only thing that works here: `assets/css/base/base.css` sets
  `html, body { overflow-x: hidden }`, which clamps `scrollWidth` to the
  viewport on every main-app page. A document-level check there reports a tidy
  320px while a 900px element sits off the edge, so it can never fail. Element
  rects are not clamped by an ancestor's overflow, so they still tell the truth.
  The scheduling themes use a different root layout and do not clamp `html`,
  which is why the document-level check worked for them.

  A clip or a scroller on an inner container is respected: an element inside one
  (`overflow-x` of `hidden`, `clip`, `auto` or `scroll`) is meant to be clipped
  or scrolled, and is skipped. The same declaration on `body` or `html` is the
  page-level clamp this assertion exists to see through, so the ancestor walk
  deliberately stops short of both. The dashboard's shell
  is looked through the same way: `#dashboard-root` and the main row are
  `overflow: hidden`, and the content column scrolls vertically, which computes
  its `overflow-x` to `auto` as well. Counting those as clips would skip every
  element of every section, so the check could never fail on a dashboard page.

  Only the outermost offender in each chain is reported. An overflowing card
  drags every descendant past the edge with it, and naming fifty children buries
  the one element worth fixing.

  `context` is quoted verbatim in the failure message, so name the screen and
  the width.
  """
  @spec assert_no_horizontal_overflow(Playwright.t(), String.t()) :: Playwright.t()
  def assert_no_horizontal_overflow(conn, context) do
    culprits = overflow_culprits(conn)

    assert culprits == [],
           """
           Horizontal overflow at #{context}:

           #{Enum.map_join(culprits, "\n", &"  - #{&1}")}
           """

    conn
  end

  @doc """
  The outermost elements reaching past the viewport's right edge, described
  one per string, as `assert_no_horizontal_overflow/2` measures them. For a
  test that collects the overflow of several pages before asserting once.
  """
  @spec overflow_culprits(Playwright.t()) :: [String.t()]
  def overflow_culprits(conn), do: evaluate_script(conn, overflow_script())

  defp overflow_script do
    """
    const limit = window.innerWidth + #{@overflow_tolerance};
    const shell = '#dashboard-root, .dashboard-main-row, #dashboard-content-container';

    function clipped(el) {
      let parent = el.parentElement;
      while (parent && parent !== document.body && parent !== document.documentElement) {
        if (!parent.matches(shell)) {
          const overflowX = getComputedStyle(parent).overflowX;
          if (['auto', 'scroll', 'hidden', 'clip'].includes(overflowX)) return true;
        }
        parent = parent.parentElement;
      }
      return false;
    }

    function hidden(el) {
      const style = getComputedStyle(el);
      return style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0';
    }

    function describe(el) {
      let out = el.tagName.toLowerCase();
      if (el.id) out += '#' + el.id;
      const classes = (el.getAttribute('class') || '').trim().split(/\\s+/).filter(Boolean);
      if (classes.length) out += '.' + classes.slice(0, 2).join('.');
      return out;
    }

    const reported = [];
    const culprits = [];

    document.body.querySelectorAll('*').forEach(function (el) {
      const rect = el.getBoundingClientRect();
      if (rect.width === 0 && rect.height === 0) return;
      if (rect.right <= limit) return;
      if (hidden(el)) return;
      if (clipped(el)) return;
      if (reported.some(function (ancestor) { return ancestor.contains(el); })) return;
      reported.push(el);
      culprits.push(describe(el) + ' extends ' + Math.round(rect.right - limit) + 'px past the viewport');
    });

    return culprits;
    """
  end

  # ── Playwright plumbing ────────────────────────────────────────────────

  defp timeout, do: Config.global(:timeout)

  defp page_id(conn), do: conn.page_id
  defp context_id(conn), do: conn.context_id

  defp frame_call(conn, fun), do: fun.(conn.frame_id)

  defp frame_call!(conn, fun) do
    case frame_call(conn, fun) do
      {:ok, value} -> value
      {:error, error} -> flunk("Playwright call failed: #{inspect(error, pretty: true)}")
    end
  end

  defp page_send!(conn, method, params) do
    send!(page_id(conn), method, params)
    conn
  end

  defp send!(guid, method, params) do
    case PlaywrightEx.send(%{guid: guid, method: method, params: params}, timeout: timeout()) do
      %{error: error} -> flunk("Playwright #{method} failed: #{inspect(error, pretty: true)}")
      %{result: result} -> result
      _reply -> %{}
    end
  end
end
