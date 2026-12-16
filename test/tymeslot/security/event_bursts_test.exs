defmodule Tymeslot.Security.EventBurstsTest do
  use ExUnit.Case, async: true

  @moduletag :security
  @moduletag :unit

  import Tymeslot.AdminAlertsCaptureHelpers
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Auth.Verification
  alias Tymeslot.Infrastructure.AdminAlerts.AlertTypes
  alias Tymeslot.Infrastructure.AdminAlerts.PIIScrubber
  alias Tymeslot.Security.EventBursts
  alias Tymeslot.Security.RateLimit

  defmodule FailingNotifier do
    @moduledoc false
    @behaviour Tymeslot.Infrastructure.AdminAlerts

    @impl Tymeslot.Infrastructure.AdminAlerts
    def send_alert(type, _payload) do
      send(self(), {:attempted, type})
      raise "the database is unreachable"
    end
  end

  setup :capture_scoped_admin_alerts

  setup do
    with_scoped_config(:tymeslot, :security_event_bursts,
      failed_logins_by_source: [threshold: 3],
      failed_logins_by_account: [threshold: 3],
      account_throttles: [threshold: 3],
      honeypot_trips: [threshold: 3],
      limit_refusals: [threshold: 3]
    )
  end

  defp fail_login(email, ip),
    do: EventBursts.record("authentication_failure", %{email: email, ip_address: ip})

  defp spray(ip, count), do: for(n <- 1..count, do: fail_login("person#{n}@example.com", ip))

  defp trip_honeypot(type \\ "booking_honeypot_triggered"),
    do: EventBursts.record(type, %{ip_address: "203.0.113.7"})

  defp throttle(email),
    do: EventBursts.record("account_lockout", %{email: email, lockout_type: "account_throttled"})

  defp refuse(details), do: EventBursts.record("rate_limit_violation", details)

  describe "failed logins from one source" do
    test "alert once more addresses than the threshold were tried" do
      spray("203.0.113.7", 3)
      refute_received {:send_alert, _type, _payload}

      fail_login("person4@example.com", "203.0.113.7")
      assert_received {:send_alert, :security_event_burst, payload}
      assert payload.family == :failed_logins_by_source
      assert payload.source_network == "203.0.113.0/24"

      assert payload.summary ==
               "Failed logins for more than 3 different email addresses from 203.0.113.0/24 " <>
                 "within 10 minutes"
    end

    test "count an address once, however it is written" do
      for _n <- 1..10,
          email <- ["a@example.com", " A@Example.com "],
          do: fail_login(email, "203.0.113.7")

      refute_received {:send_alert, _type, _payload}
    end

    test "are counted per source" do
      spray("203.0.113.7", 3)
      spray("203.0.113.8", 3)

      refute_received {:send_alert, _type, _payload}
    end

    test "count an IPv6 client by the /64 it controls" do
      for n <- 1..4, do: fail_login("person#{n}@example.com", "2001:db8:1:2::#{n}")

      assert_received {:send_alert, :security_event_burst, %{source_network: "2001:db8:1::/48"}}
    end

    test "include the sign-ins the rate limiter refused" do
      for n <- 1..4 do
        refuse(%{
          email: "person#{n}@example.com",
          ip_address: "203.0.113.7",
          limit_type: "authentication"
        })
      end

      assert_received {:send_alert, :security_event_burst, %{family: :failed_logins_by_source}}
    end

    test "leave out refusals of anything but a sign-in" do
      for n <- 1..3 do
        refuse(%{
          email: "person#{n}@example.com",
          ip_address: "203.0.113.7",
          limit_type: "password_reset"
        })
      end

      fail_login("person4@example.com", "203.0.113.7")
      refute_received {:send_alert, _type, %{family: :failed_logins_by_source}}
    end

    test "without a usable client address are not counted" do
      for ip <- [nil, "unknown"], do: spray(ip, 5)

      refute_received {:send_alert, _type, _payload}
    end

    test "stop adding rows once the source is over the threshold" do
      spray("203.0.113.7", 10)
      buckets = length(RateLimit.keys())

      for n <- 11..200, do: fail_login("person#{n}@example.com", "203.0.113.7")
      assert length(RateLimit.keys()) == buckets
    end
  end

  describe "failed logins for one account" do
    test "alert once it was tried from more sources than the threshold" do
      for n <- 1..3, do: fail_login("Alice@example.com", "203.0.113.#{n}")
      refute_received {:send_alert, _type, _payload}

      EventBursts.record("authentication_failure", %{
        email: "alice@example.com",
        ip_address: "198.51.100.1",
        user_id: 42
      })

      assert_received {:send_alert, :security_event_burst, payload}
      assert payload.family == :failed_logins_by_account
      assert payload.email_masked == "a***@example.com"
      assert payload.user_id == 42
      refute inspect(payload) =~ "alice"
    end

    test "count a source once" do
      for _n <- 1..10, do: fail_login("alice@example.com", "203.0.113.7")

      refute_received {:send_alert, _type, _payload}
    end
  end

  describe "account throttles" do
    test "alert once more accounts than the threshold were throttled" do
      for n <- 1..3, _repeat <- 1..3, do: throttle("person#{n}@example.com")
      refute_received {:send_alert, _type, _payload}

      throttle("person4@example.com")
      assert_received {:send_alert, :security_event_burst, %{family: :account_throttles}}
    end
  end

  describe "honeypot trips" do
    test "alert on their total across every form" do
      trip_honeypot("booking_honeypot_triggered")
      trip_honeypot("signup_honeypot_triggered")
      trip_honeypot("poll_register_honeypot_triggered")
      refute_received {:send_alert, _type, _payload}

      trip_honeypot("contact_honeypot_triggered")
      assert_received {:send_alert, :security_event_burst, payload}
      assert payload.family == :honeypot_trips
      assert payload.last_event == "contact_honeypot_triggered"
      assert payload.window_minutes == 60
    end
  end

  describe "rate limit refusals" do
    test "alert on their total, whatever was refused" do
      for type <- ["password_reset", "signup", "email_change"], do: refuse(%{limit_type: type})
      refute_received {:send_alert, _type, _payload}

      refuse(%{limit_type: "password_reset"})
      assert_received {:send_alert, :security_event_burst, %{family: :limit_refusals}}
    end

    test "count a refused resend from the decoy sign-up screen once" do
      resend = fn ->
        Verification.resend_verification_email_by_email(nil, ip: "203.0.113.7", honeypot: true)
      end

      for _n <- 1..5, do: assert(resend.() == :ok)
      for _n <- 1..3, do: assert({:error, :rate_limited, _message} = resend.())
      refute_received {:send_alert, _type, _payload}

      assert {:error, :rate_limited, _message} = resend.()
      assert_received {:send_alert, :security_event_burst, %{family: :limit_refusals}}
    end
  end

  describe "any other event" do
    test "is not counted" do
      for type <- ["authentication_success", "session_created", "signup_honeypot_resend"],
          _n <- 1..10,
          do: EventBursts.record(type, %{email: "a@example.com", ip_address: "203.0.113.7"})

      refute_received {:send_alert, _type, _payload}
      assert RateLimit.keys() == []
    end
  end

  describe "a sustained attack" do
    test "alerts once, not once per event" do
      for _n <- 1..200, do: trip_honeypot()

      assert_received {:send_alert, :security_event_burst, _payload}
      refute_received {:send_alert, _type, _payload}
    end

    test "from many sources alerts no more than three times in an hour" do
      for n <- 1..10, email <- 1..4, do: fail_login("p#{n}-#{email}@example.com", "203.0.#{n}.7")

      for _n <- 1..3, do: assert_received({:send_alert, :security_event_burst, _payload})
      refute_received {:send_alert, _type, _payload}
    end

    test "in one family does not hold back another's alert" do
      for n <- 1..5, email <- 1..4, do: fail_login("p#{n}-#{email}@example.com", "203.0.#{n}.7")
      for _n <- 1..4, do: trip_honeypot()

      assert_received {:send_alert, :security_event_burst, %{family: :honeypot_trips}}
    end
  end

  describe "an alert that could not be sent" do
    test "is tried again on the next event" do
      with_scoped_config(:tymeslot, :admin_alerts_impl, FailingNotifier)
      for _n <- 1..4, do: trip_honeypot()
      assert_received {:attempted, :security_event_burst}

      capture_scoped_admin_alerts()
      trip_honeypot()
      assert_received {:send_alert, :security_event_burst, %{family: :honeypot_trips}}
    end

    test "is tried no more than three times in an hour" do
      with_scoped_config(:tymeslot, :admin_alerts_impl, FailingNotifier)
      for _n <- 1..20, do: trip_honeypot()

      for _n <- 1..3, do: assert_received({:attempted, :security_event_burst})
      refute_received {:attempted, _type}
    end
  end

  describe "the alert" do
    test "reads as its summary once scrubbed, with the masked address intact" do
      for n <- 1..4, do: fail_login("alice@example.com", "203.0.113.#{n}")
      assert_received {:send_alert, :security_event_burst, payload}

      scrubbed = PIIScrubber.scrub(payload)
      assert scrubbed.email_masked == "a***@example.com"

      assert AlertTypes.format_message(:security_event_burst, scrubbed) ==
               "Failed logins for a***@example.com from more than 3 different sources " <>
                 "within 10 minutes"
    end

    test "is a security warning" do
      assert AlertTypes.get(:security_event_burst) == %{category: "Security", severity: :warning}
    end
  end

  test "the default thresholds apply without any configuration" do
    without_scoped_config(:tymeslot, :security_event_bursts)

    for _n <- 1..20, do: trip_honeypot()
    refute_received {:send_alert, _type, _payload}

    trip_honeypot()
    assert_received {:send_alert, :security_event_burst, %{threshold: 20}}
  end
end
