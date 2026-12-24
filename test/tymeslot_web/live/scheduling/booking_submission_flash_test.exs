defmodule TymeslotWeb.Live.Scheduling.BookingSubmissionFlashTest do
  @moduledoc """
  Regression tests for what `BookingSubmissionHandlerComponent`'s failure
  branches leave behind on the socket. Two things must hold on every branch:
  the booker is told what went wrong, and they can act on it.

  **The flash reaches the parent** (Task 95). The booking form is rendered
  inside a `Phoenix.LiveComponent` and the handler decorates its socket with
  flashes on every failure branch. Those flashes used to be silently dropped
  because `put_flash/3` on a component socket never reaches the root
  LiveView. We now forward them through
  `TymeslotWeb.Live.Shared.Flash.put_flash/3`, which the scheduling LiveView
  picks up in `handle_info({:flash, _}, _)`.

  **The submission lock is released.** `check_duplicate_submission/1` claims
  `:submission_processed` before the rate-limit and reCAPTCHA gates run, so a
  branch that clears only `:submitting` leaves the lock set. The booker's next
  submit in that session is then answered with "already being processed" and
  the form stays wedged until they reload the page — a rejected attempt
  becomes an unbookable session. Observed in production: a booker hit a low
  reCAPTCHA score, retried, and got "already being processed" instead.
  """

  use TymeslotWeb.LiveCase, async: true
  @moduletag :utils

  import Mox
  import Tymeslot.Factory
  import Tymeslot.BookingTestHelpers
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]
  import Tymeslot.Test.RecaptchaKeys, only: [put_recaptcha_keys: 0]

  alias Ecto.Changeset
  alias Tymeslot.Captcha.Altcha
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Test.AltchaHelpers
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)

    # Off by default, so tests targeting the other gates stay hermetic
    # whatever the configuration; the bot check tests turn it on themselves.
    with_scoped_config(:tymeslot, :captcha, booking_enabled: false)

    TestMocks.setup_calendar_mocks()
    TestMocks.setup_email_mocks()

    user = insert(:user)

    profile =
      insert(:profile,
        user: user,
        username: "submission-flash-host",
        timezone: "America/New_York"
      )

    schedule =
      insert(:availability_schedule,
        profile: profile,
        is_default: true,
        advance_booking_days: 30,
        min_advance_hours: 0,
        buffer_before_minutes: 0,
        buffer_after_minutes: 0
      )

    insert(:calendar_integration, user: user, provider: "google", is_active: true)

    event_type = insert(:meeting_type, user: user, duration_minutes: 30, is_active: true)

    Enum.each(1..7, fn day_of_week ->
      insert(:weekly_availability,
        schedule: schedule,
        day_of_week: day_of_week,
        is_available: true,
        start_time: ~T[09:00:00],
        end_time: ~T[17:00:00]
      )
    end)

    %{profile: profile, event_type: event_type}
  end

  test "forwards rate-limit error flash from booking component to parent LiveView", %{
    conn: conn,
    profile: profile,
    event_type: event_type
  } do
    view = navigate_to_booking_form(conn, profile, event_type)

    # The scheduling LiveView captures the client IP during mount from
    # the test conn's peer data. Saturate the booking-submission
    # rate-limit bucket for that key so the next submit hits
    # `BookingSubmissionHandlerComponent.check_rate_limit/1`'s `{:deny, _}`
    # branch — the branch that used to silently drop its "Too many
    # booking attempts." flash.
    client_ip = client_ip_for(view)
    saturate_booking_rate_limit(client_ip)

    params = %{
      "name" => "Rate Limited",
      "email" => "rate@example.com",
      "message" => "",
      "feedback" => ""
    }

    view
    |> form("form[data-testid='booking-form']", %{"booking" => params})
    |> render_submit()

    # The flash is delivered to the parent via `send(self(), {:flash, _})`
    # from the submission handler. That message is processed asynchronously
    # relative to the `phx-submit` reply, so drain the LiveView's mailbox
    # via a synchronous `:sys.get_state/1` before asserting on the render.
    _drain = :sys.get_state(view.pid)

    assert render(view) =~ "Too many booking attempts"
  end

  test "blocks a booking when the attendee mailbox is rate-limited from another IP", %{
    conn: conn,
    profile: profile,
    event_type: event_type
  } do
    view = navigate_to_booking_form(conn, profile, event_type)

    # Do NOT saturate the per-IP bucket: each test starts with it empty, so the
    # only limit that can trip here is the per-recipient one. This proves the
    # recipient check stops mailbox bombing even when each request comes from a
    # fresh source IP (the per-IP bucket alone would not catch that).
    victim_email = "victim-flash@example.com"
    saturate_booking_recipient(victim_email)

    params = %{
      "name" => "Mailbox Bomb",
      "email" => victim_email,
      "message" => "",
      "feedback" => ""
    }

    view
    |> form("form[data-testid='booking-form']", %{"booking" => params})
    |> render_submit()

    _drain = :sys.get_state(view.pid)

    assert render(view) =~ "Too many booking attempts"
  end

  describe "the per-host booking cap" do
    test "refuses a fresh IP and attendee once the host's cap is spent, and logs it", %{
      conn: conn,
      profile: profile,
      event_type: event_type
    } do
      view = navigate_to_booking_form(conn, profile, event_type)
      saturate_host_cap(profile.user_id)
      LogCapture.attach(scope: :test)

      # The per-IP and per-recipient buckets are empty, so only the host's cap
      # can refuse this.
      assert submit_booking(view, "fresh-booker@example.com") =~ "Too many booking attempts"
      assert Repo.aggregate(MeetingSchema, :count, :id) == 0

      event = await_security_event("booking_host_cap_reached")
      assert event.level == :warning
      assert event.meta.user_id == profile.user_id
      assert event.meta.limit_type == "host_page"
    end

    test "charges a booking the page accepts", %{
      conn: conn,
      profile: profile,
      event_type: event_type
    } do
      room = host_cap_room(profile.user_id)
      view = navigate_to_booking_form(conn, profile, event_type)

      submit_booking(view, "charged-booker@example.com")
      wait_until(fn -> Repo.aggregate(MeetingSchema, :count, :id) == 1 end)

      assert host_cap_room(profile.user_id) == room - 1
    end

    # Anyone can submit for a time the host's calendar already holds, so a
    # refused submission must not spend the cap, or such submissions alone
    # could close the host's page.
    test "spends nothing on a submission lost to a taken slot", %{
      conn: conn,
      profile: profile,
      event_type: event_type
    } do
      room = host_cap_room(profile.user_id)

      # Both walks pick tomorrow's first free time; the rival books it first.
      rival = navigate_to_booking_form(conn, profile, event_type)
      loser = navigate_to_booking_form(conn, profile, event_type)
      submit_booking(rival, "cap-rival@example.com")
      wait_until(fn -> Repo.aggregate(MeetingSchema, :count, :id) == 1 end)

      submit_booking(loser, "cap-loser@example.com")

      assert Repo.aggregate(MeetingSchema, :count, :id) == 1
      assert host_cap_room(profile.user_id) == room - 1
    end

    test "leaves another host's page bookable", %{
      conn: conn,
      profile: profile,
      event_type: event_type
    } do
      other_host = insert(:user)
      saturate_host_cap(other_host.id)

      view = navigate_to_booking_form(conn, profile, event_type)

      assert_retry_succeeds(view, "unaffected-booker@example.com")
    end
  end

  describe "telemetry" do
    setup do
      %{ref: TelemetryCapture.attach([[:tymeslot, :booking, :submission_blocked]])}
    end

    defp assert_blocked(ref, reason) do
      assert_received {[:tymeslot, :booking, :submission_blocked], ^ref, %{count: 1}, metadata}
      assert metadata == %{reason: reason}
      refute_received {[:tymeslot, :booking, :submission_blocked], ^ref, _measurements, _metadata}
    end

    test "a submission over the per-client limit is counted as rate limited", %{
      conn: conn,
      profile: profile,
      event_type: event_type,
      ref: ref
    } do
      view = navigate_to_booking_form(conn, profile, event_type)
      saturate_booking_rate_limit(client_ip_for(view))

      assert submit_booking(view, "blocked-ip@example.com") =~ "Too many booking attempts"

      assert_blocked(ref, :rate_limited)
    end

    test "a submission to an overused mailbox is counted as over the recipient limit", %{
      conn: conn,
      profile: profile,
      event_type: event_type,
      ref: ref
    } do
      view = navigate_to_booking_form(conn, profile, event_type)
      saturate_booking_recipient("blocked-mailbox@example.com")

      assert submit_booking(view, "blocked-mailbox@example.com") =~ "Too many booking attempts"

      assert_blocked(ref, :recipient_limit)
    end

    test "a submission to a host whose cap is spent is counted as over the host cap", %{
      conn: conn,
      profile: profile,
      event_type: event_type,
      ref: ref
    } do
      view = navigate_to_booking_form(conn, profile, event_type)
      saturate_host_cap(profile.user_id)

      assert submit_booking(view, "blocked-host@example.com") =~ "Too many booking attempts"

      assert_blocked(ref, :host_cap)
    end

    test "a submission without its bot check is counted as captcha unavailable", %{
      conn: conn,
      profile: profile,
      event_type: event_type,
      ref: ref
    } do
      with_scoped_config(:tymeslot, :captcha, booking_enabled: true, provider: "altcha")
      view = navigate_to_booking_form(conn, profile, event_type)

      assert submit_booking(view, "blocked-captcha@example.com") =~
               "Security verification is currently unavailable"

      assert_blocked(ref, :captcha_unavailable)
    end

    test "a booking that goes through is not a blocked submission", %{
      conn: conn,
      profile: profile,
      event_type: event_type,
      ref: ref
    } do
      view = navigate_to_booking_form(conn, profile, event_type)

      submit_booking(view, "unblocked@example.com")
      wait_until(fn -> Repo.aggregate(MeetingSchema, :count, :id) == 1 end)

      refute_received {[:tymeslot, :booking, :submission_blocked], ^ref, _measurements, _metadata}
    end
  end

  describe "retrying in the same session after a gate rejected the submission" do
    test "after the per-IP rate limit blocked it", %{
      conn: conn,
      profile: profile,
      event_type: event_type
    } do
      view = navigate_to_booking_form(conn, profile, event_type)
      saturate_booking_rate_limit(client_ip_for(view))

      assert submit_booking(view, "retry-ip@example.com") =~ "Too many booking attempts"

      # The window passes and the booker tries again.
      RateLimiter.clear_all()

      RateLimiter.clear_all()
      assert_retry_succeeds(view, "retry-ip@example.com")
    end

    test "after the per-recipient rate limit blocked it", %{
      conn: conn,
      profile: profile,
      event_type: event_type
    } do
      view = navigate_to_booking_form(conn, profile, event_type)
      saturate_booking_recipient("retry-mailbox@example.com")

      assert submit_booking(view, "retry-mailbox@example.com") =~ "Too many booking attempts"

      RateLimiter.clear_all()

      RateLimiter.clear_all()
      assert_retry_succeeds(view, "retry-mailbox@example.com")
    end

    test "after a failed reCAPTCHA check", %{
      conn: conn,
      profile: profile,
      event_type: event_type
    } do
      enable_recaptcha()
      view = navigate_to_booking_form(conn, profile, event_type)

      # The form carries no token: the browser never ran the check.
      assert submit_booking(view, "retry-captcha@example.com") =~
               "Security verification is currently unavailable"

      # The booker retries and this time clears the gate. Standing in for a
      # passing score, which needs a live Google verification round-trip.
      with_scoped_config(:tymeslot, :captcha, booking_enabled: false)

      assert_retry_succeeds(view, "retry-captcha@example.com")
    end

    test "after the reCAPTCHA script was blocked", %{
      conn: conn,
      profile: profile,
      event_type: event_type
    } do
      enable_recaptcha()
      view = navigate_to_booking_form(conn, profile, event_type)

      # The marker is verified like any token, and Google refuses it.
      stub(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
        {:ok,
         %Req.Response{
           status: 200,
           body: Jason.encode!(%{"success" => false, "error-codes" => ["invalid-input-response"]})
         }}
      end)

      # The client-side hook reports that the script never loaded, the branch a
      # privacy extension or restrictive CSP produces.
      send(
        view.pid,
        {:step_event, :booking, :submit,
         %{
           "name" => "Script Blocked",
           "email" => "retry-blocked@example.com",
           "message" => "",
           "feedback" => "",
           "g-recaptcha-response" => "RECAPTCHA_SCRIPT_BLOCKED"
         }}
      )

      _drain = :sys.get_state(view.pid)
      assert render(view) =~ "Security verification is currently unavailable"

      with_scoped_config(:tymeslot, :captcha, booking_enabled: false)

      assert_retry_succeeds(view, "retry-blocked@example.com")
    end
  end

  describe "ALTCHA bot check" do
    setup %{conn: conn, profile: profile, event_type: event_type} do
      with_scoped_config(:tymeslot, :captcha, booking_enabled: true, provider: "altcha")
      %{view: navigate_to_booking_form(conn, profile, event_type)}
    end

    test "a submission without a payload is refused as unavailable and released", %{view: view} do
      assert submit_booking(view, "altcha-none@example.com") =~
               "Security verification is currently unavailable"

      assert Repo.aggregate(MeetingSchema, :count, :id) == 0
      # Nothing was spent, and a reset would cut short a solve still running.
      refute_push_event(view, "captcha:reset", %{})

      # The submission was released, so the retry is judged on its merits.
      with_scoped_config(:tymeslot, :captcha, booking_enabled: false, provider: "altcha")
      assert_retry_succeeds(view, "altcha-none@example.com")
    end

    test "a solved payload proceeds to the booking", %{view: view} do
      send(
        view.pid,
        {:step_event, :booking, :submit,
         %{
           "name" => "Altcha Booker",
           "email" => "altcha-ok@example.com",
           "message" => "",
           "feedback" => "",
           "altcha" => AltchaHelpers.solved_payload()
         }}
      )

      _drain = :sys.get_state(view.pid)

      wait_until(fn -> render(view) =~ "Meeting Confirmed!" end)
      assert Repo.aggregate(MeetingSchema, :count, :id) == 1
    end

    test "a failed ALTCHA booking submit pushes captcha:reset", %{view: view} do
      payload = AltchaHelpers.solved_payload()
      :ok = Altcha.verify(payload)

      html = submit_booking(view, "altcha-replay@example.com", payload)

      assert html =~ "Security verification failed"
      assert_push_event(view, "captcha:reset", %{})
      assert Repo.aggregate(MeetingSchema, :count, :id) == 0
    end

    # The recipient limit is the guard after the bot check, so this submit
    # spends a valid payload and is then refused.
    test "a guard refusing after a passed check pushes captcha:reset", %{view: view} do
      email = "altcha-limited@example.com"
      saturate_booking_recipient(email)
      payload = AltchaHelpers.solved_payload()

      assert submit_booking(view, email, payload) =~ "Too many booking attempts"

      assert_push_event(view, "captcha:reset", %{})
      assert {:error, :replayed} = Altcha.verify(payload)
      assert Repo.aggregate(MeetingSchema, :count, :id) == 0
    end

    test "a slot taken after a passed check pushes captcha:reset", %{
      conn: conn,
      profile: profile,
      event_type: event_type,
      view: view
    } do
      # A second visitor books the same time first (both walks pick
      # tomorrow's first free time).
      rival = navigate_to_booking_form(conn, profile, event_type)
      submit_booking(rival, "altcha-rival@example.com", AltchaHelpers.solved_payload())
      wait_until(fn -> Repo.aggregate(MeetingSchema, :count, :id) == 1 end)

      payload = AltchaHelpers.solved_payload()
      submit_booking(view, "altcha-second@example.com", payload)

      assert_push_event(view, "captcha:reset", %{})
      assert {:error, :replayed} = Altcha.verify(payload)
      assert Repo.aggregate(MeetingSchema, :count, :id) == 1
    end

    # The form's own validation comes before the bot check: the payload is
    # unspent, so the widget keeps it for the corrected submit.
    test "a field the form rejects pushes no reset and leaves the payload unspent", %{
      view: view
    } do
      payload = AltchaHelpers.solved_payload()

      LogCapture.with_capture([scope: :test], fn ->
        assert submit_booking(view, "not-an-email", payload) =~ "Please correct the errors below."
      end)

      # The log names the field, which the message under an `email` key would
      # not survive the metadata filter to do.
      assert LogCapture.await_log("Form validation failed").meta.fields == "email"

      assert has_element?(view, "input[name='booking[email]'][aria-invalid='true']")
      assert_push_event(view, "focus-first-error", %{})
      refute_push_event(view, "captcha:reset", %{})
      assert :ok = Altcha.verify(payload)
      assert Repo.aggregate(MeetingSchema, :count, :id) == 0
    end

    # The hook posts this marker when the widget could not fetch a challenge
    # (a refused or failed /altcha/challenge): the visitor is asked to try
    # again, not told their browser blocked the check.
    test "a widget that could not reach the server is asked to try again", %{view: view} do
      html =
        submit_booking(view, "altcha-unreachable@example.com", "ALTCHA_CHALLENGE_UNREACHABLE")

      assert html =~ "Security verification failed. Please try again."
      refute html =~ "JavaScript"
      refute_push_event(view, "captcha:reset", %{})
      assert Repo.aggregate(MeetingSchema, :count, :id) == 0
    end

    # The hook posts this marker on a page that is not a secure context
    # (plain HTTP), where the widget cannot run: no retry can pass, so the
    # visitor is told why, and nothing was spent to reset.
    test "a page served over plain HTTP is told the form cannot be verified", %{view: view} do
      html = submit_booking(view, "altcha-insecure@example.com", "ALTCHA_INSECURE_CONTEXT")

      assert html =~ "Security verification needs a secure (HTTPS) connection"
      refute html =~ "Please try again"
      refute_push_event(view, "captcha:reset", %{})
      assert Repo.aggregate(MeetingSchema, :count, :id) == 0
    end

    # Inside a website served over plain HTTP the frame is not a secure
    # context, however the booking page is served: the booker is pointed at
    # the booking page itself, where the check can run.
    test "an embed on a plain-HTTP website points the booker at the booking page", %{
      conn: conn,
      profile: profile,
      event_type: event_type
    } do
      profile
      |> Changeset.change(allowed_embed_domains: ["embedder.test"])
      |> Repo.update!()

      view =
        conn
        |> put_req_header("referer", "http://embedder.test/book")
        |> navigate_to_booking_form(profile, event_type, embed: "1")

      assert :sys.get_state(view.pid).socket.assigns[:embedded] == true

      html = submit_booking(view, "altcha-embed@example.com", "ALTCHA_INSECURE_CONTEXT")

      assert html =~ "the website it is part of does not use a secure (HTTPS) connection"
      assert html =~ "/#{profile.username}"
      assert Repo.aggregate(MeetingSchema, :count, :id) == 0
    end

    test "a booking that goes through pushes no reset", %{view: view} do
      submit_booking(view, "altcha-booked@example.com", AltchaHelpers.solved_payload())

      wait_until(fn -> render(view) =~ "Meeting Confirmed!" end)
      refute_push_event(view, "captcha:reset", %{})
    end
  end

  # Submits the booking form and returns the parent view's markup once the
  # handler's async `{:flash, _}` message has been processed.
  defp submit_booking(view, email, altcha_payload \\ nil) do
    params = %{
      "name" => "Retry Booker",
      "email" => email,
      "message" => "",
      "feedback" => ""
    }

    # The ALTCHA widget writes its hidden input on the client, so the payload
    # is sent beside the fields the form helper can see.
    extra = if altcha_payload, do: %{"booking" => %{"altcha" => altcha_payload}}, else: %{}

    view
    |> form("form[data-testid='booking-form']", %{"booking" => params})
    |> render_submit(extra)

    _drain = :sys.get_state(view.pid)
    render(view)
  end

  # The point of these tests: a second submit after a rejected one must be
  # processed on its merits, not swallowed by the duplicate-submission guard.
  defp assert_retry_succeeds(view, email) do
    refute submit_booking(view, email) =~ "already being processed"

    wait_until(fn -> render(view) =~ "Meeting Confirmed!" end)
    assert Repo.aggregate(MeetingSchema, :count, :id) == 1
  end

  defp enable_recaptcha do
    with_scoped_config(:tymeslot, :captcha, booking_enabled: true, provider: "recaptcha")

    with_scoped_config(:tymeslot, :recaptcha,
      booking_min_score: 0.3,
      booking_action: "booking_form",
      expected_hostnames: []
    )

    put_recaptcha_keys()
  end

  defp saturate_booking_recipient(email) do
    # `check_booking_recipient_limit/1` allows 5 bookings per hour per mailbox.
    Enum.each(1..5, fn _i ->
      RateLimiter.check(:booking_recipient, email)
    end)
  end

  defp saturate_host_cap(host_id) do
    :ok = RateLimiter.consume(:booking_host_page, host_id, host_cap_room(host_id))
  end

  defp host_cap_room(host_id), do: RateLimiter.remaining(:booking_host_page, host_id)

  defp await_security_event(event_type) do
    receive do
      {:captured_log, %{meta: %{event_type: ^event_type}} = event} -> event
    after
      1_000 -> flunk("no #{event_type} security event was logged")
    end
  end

  defp saturate_booking_rate_limit(client_ip) do
    # `check_booking_submission_limit/1` allows 10 requests per 20 minutes.
    # Burn through the budget so the next call from the LiveView returns
    # `{:deny, _}`.
    Enum.each(1..10, fn _i ->
      RateLimiter.check(:booking_submit, client_ip)
    end)
  end

  # Reads the `client_ip` assigned on the root scheduling LiveView. The
  # LiveView captures it during mount from the test conn's peer data, so
  # mirroring that value is the only way to saturate the correct bucket.
  defp client_ip_for(view) do
    state = :sys.get_state(view.pid)
    state.socket.assigns[:client_ip] || "unknown"
  end
end
