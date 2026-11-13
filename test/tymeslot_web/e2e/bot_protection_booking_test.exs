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
  """
  use TymeslotWeb.BrowserCase, async: false

  import Tymeslot.Test.CaptchaTestHelpers, only: [use_provider: 1]
  import TymeslotWeb.E2E.BookerSteps

  alias Ecto.Changeset
  alias Phoenix.Ecto.SQL.Sandbox
  alias Req.Response
  alias Tymeslot.BookingTestHelpers
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.Captcha.SpentChallengeSchema
  alias Tymeslot.Security.RateLimiter
  alias TymeslotWeb.Endpoint
  alias TymeslotWeb.ThemeTestMatrix

  @moduletag :e2e
  @moduletag :bookings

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

    session =
      session
      |> visit("/#{profile.username}")
      |> wait_for_live()
      |> gate_altcha_workers()
      |> advance_to_schedule()
      |> pick_first_slot()
      |> fill_booking_form()

    # The workers have their challenge queued behind the gate, so the widget
    # cannot have verified: this click is a submit made before the check
    # finished, and the hook must hold it.
    state =
      script_value(session, """
      const widget = document.querySelector("altcha-widget");
      const state = widget.getState();
      document.querySelector("[data-testid='submit-booking']").click();
      return state;
      """)

    assert state in ["unverified", "verifying"]

    refute_has(session, css("[data-testid='confirmation-heading']"))
    assert Repo.aggregate(MeetingSchema, :count) == 0

    session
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

    refused_email = "refused-#{System.unique_integer([:positive])}@example.com"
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

  # The browser features run under the policy the app sends: the worker and
  # the widget's script are loaded by the page above, so the policy must let
  # same-origin scripts and workers through and nothing else.
  feature "the booking page is served under a content security policy", %{session: _session} do
    use_provider(:altcha)
    %{profile: profile} = seed_organiser(default_theme(), :altcha)

    metadata = Sandbox.metadata_for(Repo, self())

    response =
      Req.get!(host_origin() <> "/#{profile.username}",
        headers: [{"user-agent", Sandbox.encode_metadata(metadata)}],
        retry: false
      )

    assert response.status == 200
    assert [policy] = Response.get_header(response, "content-security-policy")
    assert policy =~ "default-src 'self'"
    assert policy =~ ~r/script-src 'self' 'nonce-[^']+'(;|$)/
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

  # `check_booking_recipient_limit/1` allows 5 bookings an hour per mailbox.
  defp saturate_booking_recipient(email) do
    Enum.each(1..5, fn _i -> RateLimiter.check(:booking_recipient, email) end)
  end

  # ── Browser probes ─────────────────────────────────────────────────────

  # Every resource the page (or, after `focus_frame`, the frame) fetched came
  # from the app's own origin.
  defp assert_only_own_origin_requests(session) do
    foreign =
      script_value(session, """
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
      script_value(session, """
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
  # The frame is tall enough that the form's submit is never clipped.
  defp frame(session, path) do
    session
    |> execute_script(
      """
      const frame = document.createElement("iframe");
      frame.id = "embed-frame";
      frame.referrerPolicy = "no-referrer";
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

  defp script_value(session, script) do
    me = self()
    ref = make_ref()
    execute_script(session, script, [], fn value -> send(me, {:script_value, ref, value}) end)
    assert_receive {:script_value, ^ref, value}, 5_000
    value
  end
end
