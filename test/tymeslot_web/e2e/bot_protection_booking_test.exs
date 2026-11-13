defmodule TymeslotWeb.E2E.BotProtectionBookingTest do
  @moduledoc """
  Bookings in a real browser under each bot-protection provider a browser
  test can run: ALTCHA, whose widget, proof-of-work worker and submit hold
  only break for real in a browser under the real CSP, and none.

  reCAPTCHA is not here: Wallaby cannot intercept requests, so it cannot
  serve a stand-in for Google's script. Its server side is covered by the
  LiveView booking matrix and its browser side by the stubbed cross-engine
  suite.

  Test config gives ALTCHA tiny proof-of-work costs, so a widget solves in
  milliseconds. Each ALTCHA booking also leaves a row in
  `altcha_spent_challenges`: the server verified a solution the browser made,
  rather than the guard being skipped.

  The policy these pages are served under is pinned without a browser in
  `TymeslotWeb.Live.Themes.ThemeBotProtectionTest`; here the worker is
  seen fetched from its own file, and nothing leaves the app's origin.
  """
  use TymeslotWeb.BrowserCase, async: false

  import Tymeslot.Test.CaptchaTestHelpers, only: [use_provider: 1]
  import TymeslotWeb.E2E.BookerSteps

  alias Ecto.Changeset
  alias Tymeslot.BookingTestHelpers
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.Captcha.SpentChallengeSchema
  alias Tymeslot.Security.RateLimiter
  alias TymeslotWeb.Endpoint
  alias TymeslotWeb.ThemeTestMatrix

  @moduletag :e2e
  @moduletag :bookings
  @moduletag :security

  @timezone "Europe/London"

  for theme <- ThemeTestMatrix.all(), provider <- [:altcha, :none] do
    @theme theme
    @provider provider
    # Wallaby's `feature` evaluates its name again inside the test body, where
    # the comprehension's variables are gone; an attribute is read at compile
    # time in both places.
    @feature_name "#{theme.slug}: books in a browser with bot protection #{provider}"

    feature @feature_name, %{session: session} do
      use_provider(@provider)
      %{profile: profile} = seed_organiser(@theme, @provider)

      session
      |> visit("/#{profile.username}")
      |> wait_for_live()
      |> advance_to_schedule()
      |> pick_first_slot()
      |> fill_booking_form()
      |> wait_for_captcha()
      |> click_submit_booking()
      |> assert_has(css("[data-testid='confirmation-heading']"))
      |> assert_only_own_origin_requests()
      |> assert_worker_loaded(@provider)

      assert Repo.aggregate(MeetingSchema, :count) == 1
      assert Repo.aggregate(SpentChallengeSchema, :count) == spent_rows(@provider)
    end
  end

  feature "submitting before the check finishes still books", %{session: session} do
    use_provider(:altcha)
    %{profile: profile} = seed_organiser(default_theme(), :altcha)

    # With the workers' messages queued behind the gate, the widget sits in
    # `verifying` (the check is running, not merely unloaded) and cannot
    # leave it: the submit below is made before the check finishes, every
    # time, and only the hook's hold can carry it through. Without the hold it
    # posts with no payload, is refused, and nothing submits it again.
    session
    |> visit("/#{profile.username}")
    |> wait_for_live()
    |> gate_altcha_workers()
    |> advance_to_schedule()
    |> pick_first_slot()
    |> fill_booking_form()
    |> assert_has(css("altcha-widget [data-state='verifying']", visible: :any))
    |> click_submit_booking()
    |> execute_script("window.__altchaGate.open();")
    |> assert_has(css("[data-testid='confirmation-heading']"))

    assert Repo.aggregate(MeetingSchema, :count) == 1
    assert Repo.aggregate(SpentChallengeSchema, :count) == 1
  end

  # A refusal after the bot check has spent the widget's payload, and each is
  # accepted once. Only a reset widget (the server's `captcha:reset`) carries
  # a fresh one on the corrected submit; without the reset the second submit
  # is refused as a replay. An invalid email would not prove this: the form is
  # validated before the bot check, so its payload is never spent.
  feature "a refused submit, then a corrected resubmit, books", %{session: session} do
    use_provider(:altcha)
    %{profile: profile} = seed_organiser(default_theme(), :altcha)

    refused_email = "refused@example.com"
    saturate_booking_recipient(refused_email)

    session =
      session
      |> visit("/#{profile.username}")
      |> wait_for_live()
      |> advance_to_schedule()
      |> pick_first_slot()
      |> fill_booking_form(refused_email)
      |> wait_for_captcha()
      |> click_submit_booking()
      |> assert_has(css("[role='alert']", text: "Too many booking attempts"))

    assert Repo.aggregate(SpentChallengeSchema, :count) == 1
    assert Repo.aggregate(MeetingSchema, :count) == 0

    # No wait for the check here, on purpose: the reset leaves the widget
    # unverified, so this submit is held until a fresh solution is made, as a
    # visitor's would be.
    session
    |> fill_booking_form("corrected@example.com")
    |> click_submit_booking()
    |> assert_has(css("[data-testid='confirmation-heading']"))

    assert Repo.aggregate(MeetingSchema, :count) == 1
    assert Repo.aggregate(SpentChallengeSchema, :count) == 2
  end

  feature "ALTCHA works inside the booking embed", %{session: session} do
    use_provider(:altcha)
    %{profile: profile} = seed_organiser(default_theme(), :altcha)

    profile
    |> Changeset.change(allowed_embed_domains: [URI.parse(host_origin()).host])
    |> Repo.update!()

    path =
      "/#{profile.username}?" <>
        URI.encode_query(%{"embed" => "1", "parent-origin" => host_origin()})

    # The host is the organiser's own booking page, as in
    # `paper_week_booking_test.exs`: any same-origin page will do, and the
    # lighter candidate, the embed-blocked notice, lays its body out as a
    # centred flex row that squeezes the frame, where the framed schedule
    # never showed.
    session
    |> visit("/#{profile.username}")
    |> frame(path)
    |> assert_has(css("html[data-embedded]"))
    |> advance_to_schedule()
    |> pick_first_slot()
    |> fill_booking_form()
    |> wait_for_captcha()
    |> click_submit_booking()
    |> assert_has(css("[data-testid='confirmation-heading']"))
    |> assert_only_own_origin_requests()

    assert Repo.aggregate(MeetingSchema, :count) == 1
    assert Repo.aggregate(SpentChallengeSchema, :count) == 1
  end

  # ── Setup ──────────────────────────────────────────────────────────────

  defp seed_organiser(theme, provider) do
    BookingTestHelpers.seed_booking_account(
      theme.id,
      "bot-#{theme.slug}-#{provider}-#{System.unique_integer([:positive])}",
      @timezone
    )
  end

  defp default_theme, do: hd(ThemeTestMatrix.all())

  defp spent_rows(:altcha), do: 1
  defp spent_rows(:none), do: 0

  # The `booking_recipient` limit in `Tymeslot.Security.RateLimiter.Limits`
  # allows 5 bookings an hour per mailbox.
  defp saturate_booking_recipient(email) do
    Enum.each(1..5, fn _i -> RateLimiter.check(:booking_recipient, email) end)
  end

  # ── Browser probes ─────────────────────────────────────────────────────

  # Every resource the page (or, after `focus_frame`, the frame) fetched came
  # from the app's own origin.
  defp assert_only_own_origin_requests(session) do
    foreign =
      evaluate_script(session, """
      return performance.getEntriesByType("resource")
        .map((entry) => entry.name)
        .filter((name) => new URL(name).origin !== window.location.origin);
      """)

    assert foreign == [], "Requests left the app's origin: #{inspect(foreign)}"
    session
  end

  # The proof-of-work worker was fetched from its same-origin file, so it ran
  # under the page's CSP rather than being blocked.
  defp assert_worker_loaded(session, :none), do: session

  defp assert_worker_loaded(session, :altcha) do
    names =
      evaluate_script(session, """
      return performance.getEntriesByType("resource").map((entry) => entry.name);
      """)

    assert Enum.any?(names, &String.contains?(&1, "/assets/altcha-pbkdf2-worker")),
           "The ALTCHA worker was never fetched: #{inspect(names)}"

    session
  end

  # Holds back every message the page posts to a Web Worker until the test
  # calls `window.__altchaGate.open()`. The widget's only workers are its
  # proof-of-work ones, so a challenge cannot be solved, however cheap, until
  # the gate opens: the submit that follows races a check that is still
  # running, every time.
  defp gate_altcha_workers(session) do
    execute_script(session, """
    const post = Worker.prototype.postMessage;
    const queued = [];
    let open = false;
    Worker.prototype.postMessage = function (...args) {
      if (open) return post.apply(this, args);
      queued.push([this, args]);
    };
    window.__altchaGate = {
      open() {
        open = true;
        queued.splice(0).forEach(([worker, args]) => post.apply(worker, args));
      }
    };
    """)
  end

  defp host_origin, do: Endpoint.url()

  # Frames `path` on the host page and waits for its LiveView to connect (a
  # rejected embed redirects to /embed-unavailable, which has no LiveView).
  # The frame is tall enough that the form's submit is never clipped. Its
  # Referer is this site, so the embed token takes the parent origin from
  # `?parent-origin=`, which names this same host.
  defp frame(session, path) do
    session
    |> execute_script(
      """
      const frame = document.createElement("iframe");
      frame.id = "embed-frame";
      frame.style.width = "1000px";
      frame.style.height = "2000px";
      frame.src = arguments[0];
      document.body.appendChild(frame);
      """,
      [path]
    )
    |> focus_frame(css("#embed-frame"))
    |> assert_has(css("[data-phx-main].phx-connected"))
  end
end
