defmodule Tymeslot.Auth.SignupSecurityTest do
  @moduledoc """
  Tests for the signup security gate that decides whether an incoming
  signup submission may proceed to actual user registration.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :auth
  @moduletag :security
  @moduletag :unit
  @moduletag sync: [:logger, :system_env, :app_env]

  import Tymeslot.ConfigTestHelpers, only: [setup_config: 3, with_scoped_config: 3]
  import Tymeslot.Test.ClockHelpers

  alias Tymeslot.Auth.SignupSecurity
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Security.SubmitTiming
  alias Tymeslot.Test.AltchaHelpers
  alias Tymeslot.Test.LogCapture

  @meta [ip: "203.0.113.5", user_agent: "tymeslot-test/1.0"]

  setup do
    :ok
  end

  describe "gate/2" do
    test "returns :honeypot when the hidden field is filled, and logs it" do
      params = %{"email" => "real@example.com", "feedback" => "http://bot.example"}

      LogCapture.with_capture([logger_level: :info], fn ->
        assert :honeypot = SignupSecurity.gate(params, @meta)
      end)

      assert_receive {:captured_log, %{meta: %{event_type: "signup_honeypot_triggered"} = meta}}
      # Logged as its network: the redactor truncates every client IP.
      assert meta.ip_address == "203.0.113.0/24"
      assert meta.user_agent == "tymeslot-test/1.0"
    end

    test "logs how long the form was open, never what the hidden field held" do
      shown_at = SubmitTiming.start() - 10_000
      params = %{"email" => "real@example.com", "feedback" => "filled-by-autofill"}

      LogCapture.with_capture([logger_level: :info], fn ->
        assert :honeypot = SignupSecurity.gate(params, [form_shown_at: shown_at] ++ @meta)
      end)

      assert_receive {:captured_log, %{meta: %{event_type: "signup_honeypot_triggered"} = meta}}
      assert meta.elapsed_ms in 10_000..60_000
      # No ALTCHA check runs here, so there is nothing to say about one.
      assert meta.altcha_payload == nil
      refute inspect(meta) =~ "filled-by-autofill"
    end

    test "treats an empty honeypot as not tripped" do
      params = %{"email" => "real-empty-honeypot@example.com", "feedback" => ""}
      refute SignupSecurity.gate(params, @meta) == :honeypot
    end

    test "treats a missing honeypot field as not tripped" do
      params = %{"email" => "real@example.com"}
      result = SignupSecurity.gate(params, @meta)
      refute result == :honeypot
    end

    test "treats a non-binary honeypot value as not tripped" do
      params = %{"email" => "real@example.com", "feedback" => 123}
      result = SignupSecurity.gate(params, @meta)
      refute result == :honeypot
    end
  end

  describe "gate/2 — :ok happy path" do
    test "returns :ok for a well-formed submission when reCAPTCHA is disabled" do
      # test.exs sets signup_enabled: false, so the gate passes after rate-limit check
      params = %{"email" => "happy@example.com", "password" => "ValidPassword123!"}
      assert :ok = SignupSecurity.gate(params, @meta)
    end

    test "different emails do not share rate-limit buckets" do
      params_a = %{"email" => "user-a@example.com"}
      params_b = %{"email" => "user-b@example.com"}

      assert :ok = SignupSecurity.gate(params_a, @meta)
      assert :ok = SignupSecurity.gate(params_b, @meta)
    end
  end

  describe "gate/2 — time to submit" do
    setup do
      setup_config(:tymeslot, SubmitTiming, min_ms: 1_000)
      freeze_clock(~U[2026-06-10 12:00:00Z])
      %{shown_at: SubmitTiming.start()}
    end

    test "refuses a sign-up sent as the form appears, without charging the rate limit",
         %{shown_at: shown_at} do
      params = %{"email" => "quick@example.com"}
      too_soon = [form_shown_at: shown_at] ++ @meta

      for _attempt <- 1..6 do
        assert {:error, :too_fast, message} = SignupSecurity.gate(params, too_soon)
        assert message == SubmitTiming.message()
      end

      freeze_clock(~U[2026-06-10 12:00:01Z])
      assert :ok = SignupSecurity.gate(params, too_soon)
    end

    test "bot_checks: false does not time the submit", %{shown_at: shown_at} do
      params = %{"email" => "provisioned@example.com"}
      opts = [form_shown_at: shown_at, bot_checks: false] ++ @meta

      assert :ok = SignupSecurity.gate(params, opts)
    end
  end

  describe "gate/2 — headless browsers" do
    @headless "Mozilla/5.0 (X11; Linux x86_64) HeadlessChrome/159.0.0.0 Safari/537.36"
    @headless_meta [ip: "203.0.113.5", user_agent: @headless]

    setup do
      with_scoped_config(:tymeslot, :refuse_headless_signups, true)
      %{params: %{"email" => "headless@example.com"}}
    end

    test "answers a declared headless browser as a tripped honeypot, and logs it",
         %{params: params} do
      LogCapture.with_capture([logger_level: :info], fn ->
        assert :honeypot = SignupSecurity.gate(params, @headless_meta)
      end)

      assert_receive {:captured_log, %{meta: %{event_type: "signup_headless_browser"} = meta}}
      # Logged as its network: the redactor truncates every client IP.
      assert meta.ip_address == "203.0.113.0/24"
      assert meta.user_agent == @headless
    end

    test "lets an ordinary browser and one without a user agent through", %{params: params} do
      chrome = "Mozilla/5.0 (X11; Linux x86_64) Chrome/159.0.0.0 Safari/537.36"

      for user_agent <- [chrome, "unknown", nil] do
        assert :ok = SignupSecurity.gate(params, ip: "203.0.113.5", user_agent: user_agent)
      end
    end

    test "bot_checks: false skips the check", %{params: params} do
      assert :ok = SignupSecurity.gate(params, [bot_checks: false] ++ @headless_meta)
    end

    test "lets a headless browser through when the check is off", %{params: params} do
      with_scoped_config(:tymeslot, :refuse_headless_signups, false)

      assert :ok = SignupSecurity.gate(params, @headless_meta)
    end
  end

  describe "gate/2 — {:error, :rate_limited, _}" do
    test "returns a rate_limited error after the per-email limit is exhausted" do
      # The signup limit is 5 attempts per 10-minute window; exhaust it.
      email = "rate-me@example.com"
      params = %{"email" => email}

      for _i <- 1..5, do: SignupSecurity.gate(params, @meta)

      assert {:error, :rate_limited, message} = SignupSecurity.gate(params, @meta)

      assert message ==
               "You've reached the limit of 5 signup attempts per 10 minutes. " <>
                 "Please try again in 10 minutes."
    end

    test "records a signup rate-limit audit entry naming the account and origin" do
      email = "rate-audit@example.com"
      params = %{"email" => email}

      for _i <- 1..5, do: SignupSecurity.gate(params, @meta)

      # SecurityLogger emits at :info; config/test.exs pins the primary level
      # to :warning, so lower it for the duration of the call.
      LogCapture.with_capture([logger_level: :info], fn ->
        assert {:error, :rate_limited, _message} = SignupSecurity.gate(params, @meta)
      end)

      assert_receive {:captured_log, %{meta: %{event_type: "rate_limit_violation"} = meta}}

      assert meta.limit_type == "signup"
      assert meta.email_masked == "r***@example.com"
      # Logged as its network: the redactor truncates every client IP.
      assert meta.ip_address == "203.0.113.0/24"
      assert meta.user_agent == "tymeslot-test/1.0"
      refute inspect(meta) =~ email
    end

    test "rate limit error message is a non-empty string" do
      email = "rate-msg@example.com"
      params = %{"email" => email}

      for _i <- 1..5, do: SignupSecurity.gate(params, @meta)

      assert {:error, :rate_limited, message} = SignupSecurity.gate(params, @meta)
      refute message == ""
    end
  end

  describe "gate/2 — {:error, :captcha_unavailable, _} without a token" do
    setup :enable_recaptcha

    test "returns captcha_unavailable when reCAPTCHA is enabled and token is empty" do
      # The browser never produced a token, so the check could not run.
      params = %{"email" => "recaptcha-fail@example.com", "g-recaptcha-response" => ""}
      assert {:error, :captcha_unavailable, message} = SignupSecurity.gate(params, @meta)
      assert message =~ "Security verification unavailable"
    end

    test "returns captcha_unavailable when reCAPTCHA is enabled and token is missing" do
      params = %{"email" => "no-token@example.com"}
      assert {:error, :captcha_unavailable, message} = SignupSecurity.gate(params, @meta)
      assert message =~ "Security verification unavailable"
    end

    test "bot_checks: false skips reCAPTCHA and the honeypot but not the rate limit" do
      params = %{"email" => "server-side@example.com", "feedback" => "filled"}
      opts = [bot_checks: false] ++ @meta

      for _i <- 1..5, do: assert(:ok = SignupSecurity.gate(params, opts))

      assert {:error, :rate_limited, _message} = SignupSecurity.gate(params, opts)
    end
  end

  describe "gate/2 — {:error, :captcha_unavailable, _}" do
    setup [:enable_recaptcha, :google_rejects_tokens]

    test "returns captcha_unavailable when the client sends the BLOCKED marker" do
      params = %{
        "email" => "blocked@example.com",
        "g-recaptcha-response" => "RECAPTCHA_SCRIPT_BLOCKED"
      }

      assert {:error, :captcha_unavailable, message} = SignupSecurity.gate(params, @meta)
      assert message =~ "Security verification unavailable."
    end

    test "captcha_unavailable message mentions JavaScript" do
      params = %{
        "email" => "blocked-msg@example.com",
        "g-recaptcha-response" => "RECAPTCHA_SCRIPT_BLOCKED"
      }

      assert {:error, :captcha_unavailable, message} = SignupSecurity.gate(params, @meta)
      assert message =~ "JavaScript"
    end
  end

  describe "gate/2 — Google unreachable" do
    setup :enable_recaptcha

    test "lets a signup through when siteverify cannot be reached" do
      stub_siteverify(fn -> {:error, %Req.TransportError{reason: :timeout}} end)

      params = %{"email" => "outage@example.com", "g-recaptcha-response" => "some-token"}
      assert :ok = SignupSecurity.gate(params, @meta)
    end

    test "lets a signup through when siteverify answers with a 5xx" do
      stub_siteverify(fn -> {:ok, %Req.Response{status: 503, body: ""}} end)

      params = %{"email" => "outage-5xx@example.com", "g-recaptcha-response" => "some-token"}
      assert :ok = SignupSecurity.gate(params, @meta)
    end

    test "lets the script-blocked marker through only because siteverify is down too" do
      stub_siteverify(fn -> {:error, %Req.TransportError{reason: :econnrefused}} end)

      params = %{
        "email" => "outage-marker@example.com",
        "g-recaptcha-response" => "RECAPTCHA_SCRIPT_BLOCKED"
      }

      assert :ok = SignupSecurity.gate(params, @meta)
    end

    test "logs the acceptance as a warning with its own event" do
      LogCapture.attach()
      stub_siteverify(fn -> {:error, %Req.TransportError{reason: :timeout}} end)

      params = %{"email" => "outage-log@example.com", "g-recaptcha-response" => "some-token"}
      assert :ok = SignupSecurity.gate(params, @meta)

      event = LogCapture.await_log("accepted without reCAPTCHA")
      assert event.level == :warning

      assert %{event: "signup_recaptcha_unavailable", script_blocked: false} =
               LogCapture.user_metadata(event)
    end
  end

  describe "gate/2 — Google rejects the token" do
    setup [:enable_recaptcha, :google_rejects_tokens]

    test "still rejects a token Google refuses" do
      params = %{"email" => "rejected@example.com", "g-recaptcha-response" => "forged-token"}

      assert {:error, :captcha_failed, _message} = SignupSecurity.gate(params, @meta)
    end
  end

  describe "gate/2 — nil or blank email (regression: I-19)" do
    test "returns a fail-closed error when email is nil — does not crash" do
      params = %{"email" => nil}
      assert {:error, :rate_limited, message} = SignupSecurity.gate(params, @meta)
      assert message == "Too many signup attempts. Please try again later."
    end

    test "returns a fail-closed error when email key is absent — does not crash" do
      params = %{}
      assert {:error, :rate_limited, message} = SignupSecurity.gate(params, @meta)
      assert message == "Too many signup attempts. Please try again later."
    end

    test "returns a fail-closed error when email is an empty string — does not crash" do
      params = %{"email" => ""}
      assert {:error, :rate_limited, message} = SignupSecurity.gate(params, @meta)
      assert message == "Too many signup attempts. Please try again later."
    end

    test "returns a fail-closed error when email is a non-string type — does not crash" do
      params = %{"email" => 12_345}
      assert {:error, :rate_limited, message} = SignupSecurity.gate(params, @meta)
      assert message == "Too many signup attempts. Please try again later."
    end
  end

  describe "log_honeypot_resend/1" do
    setup do
      # The event is emitted at :info while config/test.exs pins the primary
      # Logger level to :warning, so lower it for the duration of the test.
      LogCapture.attach(logger_level: :info)
      :ok
    end

    test "emits a signup_honeypot_resend security event carrying the request context" do
      assert :ok = SignupSecurity.log_honeypot_resend(@meta)

      assert_receive {:captured_log,
                      %{meta: %{event_type: "signup_honeypot_resend"} = meta, msg: {:string, msg}}}

      assert IO.iodata_to_binary(msg) == "Security event"
      # Logged as its network: the redactor truncates every client IP.
      assert meta.ip_address == "203.0.113.0/24"
      assert meta.user_agent == "tymeslot-test/1.0"
    end

    test "still emits the event when user_agent is absent" do
      assert :ok = SignupSecurity.log_honeypot_resend(%{ip: "127.0.0.1"})

      assert_receive {:captured_log, %{meta: %{event_type: "signup_honeypot_resend"} = meta}}
      # Logged as its network: the redactor truncates every client IP.
      assert meta.ip_address == "127.0.0.0/24"
      assert meta.user_agent == nil
    end
  end

  defp stub_siteverify(response) do
    Mox.stub(HTTPClientMock, :post, fn _url, _body, _headers, _opts -> response.() end)
  end

  describe "gate/2 with the altcha provider" do
    setup do
      old_captcha_cfg = Application.get_env(:tymeslot, :captcha, [])
      Application.put_env(:tymeslot, :captcha, signup_enabled: true, provider: "altcha")
      on_exit(fn -> Application.put_env(:tymeslot, :captcha, old_captcha_cfg) end)
    end

    test "a tripped honeypot logs whether an altcha payload came with it, and leaves it unspent" do
      params = %{
        "email" => "altcha-decoy@example.com",
        "altcha" => AltchaHelpers.solved_payload()
      }

      LogCapture.with_capture([logger_level: :info], fn ->
        assert :honeypot = SignupSecurity.gate(Map.put(params, "feedback", "x"), @meta)
        assert :honeypot = SignupSecurity.gate(%{"feedback" => "x"}, @meta)
      end)

      assert_receive {:captured_log,
                      %{meta: %{event_type: "signup_honeypot_triggered", altcha_payload: true}}}

      assert_receive {:captured_log,
                      %{meta: %{event_type: "signup_honeypot_triggered", altcha_payload: false}}}

      assert :ok = SignupSecurity.gate(params, @meta)
    end

    test "altcha signup gate refuses a replayed payload" do
      params = %{"email" => "altcha@example.com", "altcha" => AltchaHelpers.solved_payload()}

      assert :ok = SignupSecurity.gate(params, @meta)
      assert {:error, :captcha_failed, _message} = SignupSecurity.gate(params, @meta)
    end

    test "altcha signup gate reports a missing payload as unavailable" do
      assert {:error, :captcha_unavailable, _message} =
               SignupSecurity.gate(%{"email" => "altcha-none@example.com"}, @meta)
    end
  end

  defp google_rejects_tokens(_context) do
    body = Jason.encode!(%{"success" => false, "error-codes" => ["invalid-input-response"]})
    stub_siteverify(fn -> {:ok, %Req.Response{status: 200, body: body}} end)
    :ok
  end

  defp enable_recaptcha(_context) do
    old_cfg = Application.get_env(:tymeslot, :recaptcha, [])
    old_captcha_cfg = Application.get_env(:tymeslot, :captcha, [])
    old_site_key = System.get_env("RECAPTCHA_SITE_KEY")
    old_secret_key = System.get_env("RECAPTCHA_SECRET_KEY")

    Application.put_env(:tymeslot, :captcha, signup_enabled: true, provider: "recaptcha")

    Application.put_env(:tymeslot, :recaptcha,
      signup_min_score: 0.3,
      signup_action: "signup_form",
      expected_hostnames: []
    )

    System.put_env("RECAPTCHA_SITE_KEY", "test_site_key")
    System.put_env("RECAPTCHA_SECRET_KEY", "test_secret_key")

    on_exit(fn ->
      Application.put_env(:tymeslot, :recaptcha, old_cfg)
      Application.put_env(:tymeslot, :captcha, old_captcha_cfg)

      if old_site_key,
        do: System.put_env("RECAPTCHA_SITE_KEY", old_site_key),
        else: System.delete_env("RECAPTCHA_SITE_KEY")

      if old_secret_key,
        do: System.put_env("RECAPTCHA_SECRET_KEY", old_secret_key),
        else: System.delete_env("RECAPTCHA_SECRET_KEY")
    end)

    :ok
  end
end
