defmodule Tymeslot.Security.RateLimiterRefusalLoggingTest do
  @moduledoc """
  Which limits write a "Rate limit exceeded" warning when they refuse.

  Most do. The silent ones are flood caps on machine-to-machine endpoints,
  limits that can refuse one person many times in a row (form keystrokes,
  reads of a booking page's times, public poll voting, settings edits), and
  limits whose callers log the refusal themselves: the auth limits, once as a
  security event, the series rule read budget, with one line for the whole
  sync run, the integration OAuth callbacks, the per-host booking cap, the
  per-host cap on abuse reports and the LiveView socket. The scanner probe limit is itself a log throttle. A second line per refusal would bury the ones worth reading.
  """

  use ExUnit.Case, async: true

  @moduletag :security

  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.RateLimiter.Limits
  alias Tymeslot.Test.LogCapture

  @quiet ~w(
    altcha_challenge analytics_ip analytics_visitor availability_add_break availability_quick_break
    availability_update_hours booking_slot_read calendar_push calendar_webhook contact_search
    freebusy healthcheck
    meeting_ics payment_initiation poll_link_request poll_register poll_vote stripe_webhook
    theme_upload custom_sender_test scanner_probe
    telegram_webhook username_change username_check webhook_form webhook_form_validate
    zoom_deauth
  )a

  # The auth flows log these refusals once themselves, as a security event.
  @audited_by_auth ~w(
    email_change_verify invitation_accept oauth_signin_callback oauth_completion oauth_initiation
    password_reset_email password_reset_ip password_reset_submit
    signup_attempt_notice signup_email signup_ip social_signup_confirmation
    verification_ip verification_link verification_user
  )a

  # A sync run stops reading series rules on the first refusal and logs
  # that once.
  @logged_by_sync ~w(series_rule_read)a

  # The integration OAuth callbacks log their refusal themselves, the
  # booking guard and the LiveView socket log theirs as security events, and
  # the abuse report form raises an admin alert, which is logged.
  @logged_by_caller ~w(
    integration_oauth_callback booking_host_page abuse_report_page live_socket_connects live_socket_connect_log
    live_socket_frames
  )a

  @silent @quiet ++ @audited_by_auth ++ @logged_by_sync ++ @logged_by_caller

  test "exactly these limits refuse without logging" do
    silent = for {name, entry} <- Limits.all(), entry[:log] == false, do: name
    assert Enum.sort(silent) == Enum.sort(@silent)
  end

  for name <- @silent do
    test "#{name} refuses without a warning" do
      assert refusal_log(unquote(name)) == ""
    end
  end

  test "a logged limit warns when it refuses" do
    assert refusal_log(:meeting_cancel) =~ "Rate limit exceeded"
  end

  describe "whom a refusal names" do
    test "a visitor's IP address is logged as its network" do
      assert logged_identifier("203.0.113.9") == "203.0.113.0/24"
      assert logged_identifier("2001:db8:1:2:3:4:5:6") == "2001:db8:1::/48"
    end

    test "an email address is masked" do
      refute logged_identifier("grace.hopper@example.com") =~ "grace.hopper"
    end

    test "a key that names no address stays readable" do
      assert logged_identifier("user:4711") == "user:4711"
    end

    test "each address still has a budget of its own" do
      spend(:meeting_cancel, "198.51.100.7")

      assert {:error, :rate_limited, _message} =
               RateLimiter.check(:meeting_cancel, "198.51.100.7")

      assert :ok = RateLimiter.check(:meeting_cancel, "198.51.100.8")
    end
  end

  defp logged_identifier(key) do
    assert [%{meta: %{identifier_masked: identifier}}] = refusal_events(:meeting_cancel, key)
    identifier
  end

  defp refusal_log(name) do
    name
    |> refusal_events(key_for(Limits.fetch!(name)[:scope]))
    |> Enum.map_join("\n", &LogCapture.message_text(&1.msg))
  end

  # Spends the limit's whole budget quietly, then captures what the refusal
  # itself logs.
  defp refusal_events(name, key) do
    spend(name, key)

    LogCapture.with_capture([level: :warning, scope: :test], fn ->
      assert {:error, :rate_limited, _message} = RateLimiter.check(name, key)
      LogCapture.drain()
    end)
  end

  defp spend(name, key) do
    for _i <- 1..smallest_limit(Limits.fetch!(name)), do: :ok = RateLimiter.check(name, key)
  end

  defp smallest_limit(entry) do
    case entry[:tiers] do
      nil -> entry[:limit]
      tiers -> tiers |> Enum.map(&elem(&1, 1)) |> Enum.min()
    end
  end

  defp key_for(:source), do: "203.0.113.9"
  defp key_for(scope) when scope in [:user, :id], do: 42
  defp key_for(:email), do: "ada@example.com"
  defp key_for(:key), do: "user:42"
end
