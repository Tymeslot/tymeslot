defmodule Tymeslot.Security.TelemetryTest do
  @moduledoc """
  The abuse-defence events, driven through the limiter, the ban list and the
  bot check. The refusals a ban enforces on a request or a socket are asserted
  beside those surfaces, in their own tests.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :security
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]

  alias Tymeslot.Auth.SocialAuthentication
  alias Tymeslot.Captcha
  alias Tymeslot.Security.{Ban, RateLimiter}
  alias Tymeslot.Test.{AltchaHelpers, CaptchaTestHelpers, RecaptchaKeys, TelemetryCapture}

  @refused [:tymeslot, :rate_limit, :refused]
  @imposed [:tymeslot, :ban, :imposed]
  @enforced [:tymeslot, :ban, :enforced]
  @captcha [:tymeslot, :captcha, :verified]
  @ip "203.0.113.9"

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    :ok
  end

  describe "rate_limit refused" do
    setup do
      {:ok, ref: TelemetryCapture.attach([@refused])}
    end

    test "a named limit counts each refusal by its name, and not the hits it allowed", %{ref: ref} do
      for _hit <- 1..6, do: assert(RateLimiter.check(:oauth_completion, @ip) == :ok)
      refute_received {@refused, ^ref, _measurements, _metadata}

      assert {:error, :rate_limited, _message} = RateLimiter.check(:oauth_completion, @ip)

      assert_received {@refused, ^ref, %{count: 1}, %{limit: :oauth_completion}}
      refute_received {@refused, ^ref, _measurements, _metadata}
    end

    test "a charge of several units counts the refusal by its name", %{ref: ref} do
      :ok = RateLimiter.consume(:poll_host_invitations, 42, 99)
      refute_received {@refused, ^ref, _measurements, _metadata}

      assert {:error, {:rate_limited, 1}} = RateLimiter.consume(:poll_host_invitations, 42, 2)

      assert_received {@refused, ^ref, %{count: 1}, %{limit: :poll_host_invitations}}
    end

    test "the limits that only keep a noisy source to one log line are not counted", %{ref: ref} do
      for name <- [:scanner_probe, :live_socket_connect_log] do
        assert RateLimiter.check(name, @ip) == :ok
        assert {:error, :rate_limited, _message} = RateLimiter.check(name, @ip)
      end

      refute_received {@refused, ^ref, _measurements, _metadata}
    end

    test "a caller's own bucket is counted by its label, never by its key", %{ref: ref} do
      opts = [limit: 1, window_ms: 60_000, label: :telemetry_probe, operation: "test", log: false]
      key = "Visitor 203.0.113.9/1"

      assert RateLimiter.check_bucket(key, opts) == :ok
      refute_received {@refused, ^ref, _measurements, _metadata}

      assert {:error, :rate_limited, _message} = RateLimiter.check_bucket(key, opts)

      assert_received {@refused, ^ref, %{count: 1}, metadata}
      assert metadata == %{limit: :telemetry_probe}
    end

    test "a caller's own bucket needs an atom label", %{ref: ref} do
      opts = [limit: 1, window_ms: 60_000, operation: "test", log: false]

      assert_raise KeyError, fn -> RateLimiter.check_bucket("telemetry_probe:a", opts) end

      assert_raise ArgumentError, ~r/:label atom/, fn ->
        RateLimiter.check_bucket("telemetry_probe:a", [label: "telemetry_probe"] ++ opts)
      end

      refute_received {@refused, ^ref, _measurements, _metadata}
    end

    test "each login bucket counts under its own name", %{ref: ref} do
      email = "login-#{System.unique_integer([:positive])}@example.com"

      for _attempt <- 1..10, do: RateLimiter.record_auth_attempt(email, @ip, false)
      assert {:error, :rate_limited, _message} = RateLimiter.check_auth_rate_limit(email, @ip)
      assert_received {@refused, ^ref, %{count: 1}, %{limit: :login_throttle}}

      other = "pair-#{System.unique_integer([:positive])}@example.com"
      for _attempt <- 1..10, do: assert(RateLimiter.check_auth_rate_limit(other, @ip) == :ok)
      assert {:error, :rate_limited, _message} = RateLimiter.check_auth_rate_limit(other, @ip)
      assert_received {@refused, ^ref, %{count: 1}, %{limit: :login_pair}}

      refute_received {@refused, ^ref, _measurements, _metadata}
    end

    test "a connection test counts under its provider's bucket", %{ref: ref} do
      for _test <- 1..5,
          do: assert(RateLimiter.check_connection_test_rate_limit(:custom, {:user, 7}) == :ok)

      assert {:error, :rate_limited, _message} =
               RateLimiter.check_connection_test_rate_limit(:custom, {:user, 7})

      assert_received {@refused, ^ref, %{count: 1}, %{limit: :custom_video_connection}}
    end

    test "every connection-test bucket counts under an atom label" do
      buckets = [
        caldav: :caldav_connection,
        nextcloud: :nextcloud_connection,
        mirotalk: :mirotalk_connection,
        whereby: :whereby_connection,
        custom: :custom_video_connection,
        kmeet: :kmeet_connection,
        jitsi: :jitsi_connection,
        nextcloud_talk: :nextcloud_talk_connection,
        ics_url: :ics_url_connection,
        oauth: :oauth_connection,
        discovery: :calendar_discovery
      ]

      for {bucket, label} <- buckets do
        scope = {:user, System.unique_integer([:positive])}
        ref = TelemetryCapture.attach([@refused])

        refusal =
          Enum.find_value(1..40, fn _attempt ->
            case RateLimiter.check_connection_test_rate_limit(bucket, scope) do
              {:error, :rate_limited, _message} = refused -> refused
              :ok -> nil
            end
          end)

        assert {:error, :rate_limited, _message} = refusal
        assert_received {@refused, ^ref, %{count: 1}, %{limit: ^label}}
        refute_received {@refused, ^ref, _measurements, _metadata}
      end
    end

    test "an auth flow that logs the refusal again does not count it a second time", %{ref: ref} do
      opts = [ip: @ip, user_agent: "ExUnit"]

      for _attempt <- 1..6,
          do: assert(SocialAuthentication.check_rate_limit(:completion, opts) == :ok)

      assert {:error, :rate_limited, _message} =
               SocialAuthentication.check_rate_limit(:completion, opts)

      assert_received {@refused, ^ref, %{count: 1}, %{limit: :oauth_completion}}
      refute_received {@refused, ^ref, _measurements, _metadata}
    end
  end

  describe "ban" do
    setup do
      {:ok, ref: TelemetryCapture.attach([@imposed, @enforced])}
    end

    test "an operator's ban carries its length and no reason or address", %{ref: ref} do
      assert :ok = Ban.ban(@ip, :timer.minutes(5), "a reason that names 203.0.113.9")

      assert_received {@imposed, ^ref, %{count: 1, duration_ms: 300_000}, metadata}
      assert metadata == %{signal: :operator}
    end

    test "five scanner probes earn a ban for scanner probes", %{ref: ref} do
      for _probe <- 1..4, do: Ban.signal(@ip, :scanner_probe)
      refute_received {@imposed, ^ref, _measurements, _metadata}

      Ban.signal(@ip, :scanner_probe)

      assert_received {@imposed, ^ref, %{count: 1, duration_ms: 600_000},
                       %{signal: :scanner_probes}}
    end

    test "refusals by three different limits earn a ban for rate limits", %{ref: ref} do
      for limit <- [:first, :second], do: Ban.signal(@ip, {:rate_limited, limit})
      refute_received {@imposed, ^ref, _measurements, _metadata}

      Ban.signal(@ip, {:rate_limited, :third})

      assert_received {@imposed, ^ref, %{count: 1, duration_ms: 600_000}, %{signal: :rate_limits}}
    end

    test "an address that is never banned imposes nothing", %{ref: ref} do
      assert Ban.ban("10.0.0.1", :timer.minutes(5), "manual") == {:error, :exempt}

      refute_received {@imposed, ^ref, _measurements, _metadata}
    end

    test "a refusal is counted every time, by the surface it names, and a free source's is not",
         %{
           ref: ref
         } do
      Ban.ban(@ip, :timer.minutes(5), "manual")
      assert {:banned, _wait} = Ban.check(@ip, %{surface: :http})
      assert_received {@enforced, ^ref, %{count: 1}, %{surface: :http}}

      assert {:banned, _wait} = Ban.check(@ip, %{surface: :http})
      assert_received {@enforced, ^ref, %{count: 1}, %{surface: :http}}

      assert {:banned, _wait} = Ban.check(@ip)
      assert_received {@enforced, ^ref, %{count: 1}, %{surface: :other}}

      assert Ban.check("198.51.100.7", %{surface: :http}) == :ok
      refute_received {@enforced, ^ref, _measurements, _metadata}
    end
  end

  describe "captcha verified" do
    setup do
      {:ok, ref: TelemetryCapture.attach([@captcha])}
    end

    test "provider none runs nothing", %{ref: ref} do
      CaptchaTestHelpers.use_provider(:none)

      assert Captcha.verify(:booking, %{}, %{}) == :ok

      assert_received {@captcha, ^ref, %{count: 1},
                       %{form: :booking, provider: :none, result: :skipped}}
    end

    test "a form whose toggle is off is skipped under the provider that is on", %{ref: ref} do
      CaptchaTestHelpers.use_provider(:altcha, booking_enabled: false)

      assert Captcha.verify(:booking, %{}, %{}) == :ok

      assert_received {@captcha, ^ref, %{count: 1},
                       %{form: :booking, provider: :altcha, result: :skipped}}
    end

    test "a solved ALTCHA payload passes, and the same payload again fails", %{ref: ref} do
      CaptchaTestHelpers.use_provider(:altcha, signup_enabled: true)
      params = %{"altcha" => AltchaHelpers.solved_payload()}

      assert Captcha.verify(:signup, params, %{}) == :ok

      assert_received {@captcha, ^ref, %{count: 1},
                       %{form: :signup, provider: :altcha, result: :passed}}

      assert Captcha.verify(:signup, params, %{}) == {:error, :captcha_failed}

      assert_received {@captcha, ^ref, %{count: 1},
                       %{form: :signup, provider: :altcha, result: :failed}}
    end

    test "a browser that sent no payload is unavailable, and one on plain HTTP is insecure", %{
      ref: ref
    } do
      CaptchaTestHelpers.use_provider(:altcha)

      assert Captcha.verify(:booking, %{}, %{}) == {:error, :captcha_unavailable}

      assert_received {@captcha, ^ref, %{count: 1},
                       %{form: :booking, provider: :altcha, result: :unavailable}}

      assert Captcha.verify(:booking, %{"altcha" => "ALTCHA_INSECURE_CONTEXT"}, %{}) ==
               {:error, :captcha_insecure_context}

      assert_received {@captcha, ^ref, %{count: 1},
                       %{form: :booking, provider: :altcha, result: :insecure_context}}
    end

    test "a reCAPTCHA verdict is passed or failed, and a missing token is unavailable", %{
      ref: ref
    } do
      CaptchaTestHelpers.use_provider(:recaptcha)

      CaptchaTestHelpers.expect_recaptcha_pass()

      assert Captcha.verify(:booking, CaptchaTestHelpers.booking_captcha_params(:recaptcha), %{}) ==
               :ok

      assert_received {@captcha, ^ref, %{count: 1},
                       %{form: :booking, provider: :recaptcha, result: :passed}}

      CaptchaTestHelpers.expect_recaptcha_reject()

      assert Captcha.verify(:booking, CaptchaTestHelpers.booking_captcha_params(:recaptcha), %{}) ==
               {:error, :captcha_failed}

      assert_received {@captcha, ^ref, %{count: 1},
                       %{form: :booking, provider: :recaptcha, result: :failed}}

      assert Captcha.verify(:booking, %{}, %{}) == {:error, :captcha_unavailable}

      assert_received {@captcha, ^ref, %{count: 1},
                       %{form: :booking, provider: :recaptcha, result: :unavailable}}
    end

    test "a Google outage lets signup, booking and contact through, counted as unchecked",
         %{ref: ref} do
      CaptchaTestHelpers.use_provider(:recaptcha, booking_enabled: true, signup_enabled: true)
      params = CaptchaTestHelpers.booking_captcha_params(:recaptcha)

      for form <- [:booking, :signup, :contact] do
        expect(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
          {:error, %Req.TransportError{reason: :nxdomain}}
        end)

        assert Captcha.verify(form, params, %{}) == :ok

        assert_received {@captcha, ^ref, %{count: 1},
                         %{form: ^form, provider: :recaptcha, result: :unchecked}}
      end

      refute_received {@captcha, ^ref, _measurements, _metadata}
    end

    test "reCAPTCHA with its toggle on but no keys runs no check", %{ref: ref} do
      with_scoped_config(:tymeslot, :captcha, provider: "recaptcha", booking_enabled: true)
      RecaptchaKeys.delete_recaptcha_keys()

      assert Captcha.verify(:booking, %{}, %{}) == :ok

      assert_received {@captcha, ^ref, %{count: 1},
                       %{form: :booking, provider: :recaptcha, result: :skipped}}
    end
  end
end
