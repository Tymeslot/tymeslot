defmodule Tymeslot.Security.RateLimiterKeysTest do
  @moduledoc """
  Pins every rate-limit bucket key, byte for byte.

  Live counters are keyed on these strings, so a key that changes shape resets
  every counter under it on deploy and, worse, can silently split one budget in
  two. Each expectation is a literal: nothing here is derived from the table it
  checks.
  """

  use ExUnit.Case, async: true

  @moduletag :security

  alias Tymeslot.Security.RateLimit
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.RateLimiter.Limits
  alias Tymeslot.Security.RateLimiter.Limits.Area

  @ip "203.0.113.9"
  @ipv6 "2001:db8:1:2:aaaa:bbbb:cccc:dddd"
  @email " Ada@Example.COM "

  # name => {key passed to `check/2`, the bucket keys it must charge}
  @expected %{
    custom_sender_test: {42, ["custom_sender_test:user:42"]},
    identity_confirmation:
      {42, ["identity_confirmation:user:42:15m", "identity_confirmation:user:42:1d"]},
    signup_ip:
      {@ip, ["signup:ip:203.0.113.9:10m", "signup:ip:203.0.113.9:1h", "signup:ip:203.0.113.9:1d"]},
    signup_email:
      {@email,
       [
         "signup:email:ada@example.com:10m",
         "signup:email:ada@example.com:1h",
         "signup:email:ada@example.com:1d"
       ]},
    verification_ip:
      {@ip, ["email_verification:ip:203.0.113.9:1h", "email_verification:ip:203.0.113.9:1d"]},
    verification_user: {42, ["email_verification:user:42:1h", "email_verification:user:42:1d"]},
    signup_attempt_notice:
      {42, ["signup_attempt_notice:user:42:1h", "signup_attempt_notice:user:42:1d"]},
    social_signup_confirmation:
      {@email,
       [
         "social_signup_confirmation:email:ada@example.com:1h",
         "social_signup_confirmation:email:ada@example.com:1d"
       ]},
    password_reset_ip:
      {@ip, ["password_reset:ip:203.0.113.9:1h", "password_reset:ip:203.0.113.9:1d"]},
    password_reset_email:
      {@email,
       ["password_reset:email:ada@example.com:1h", "password_reset:email:ada@example.com:1d"]},
    email_change_verify: {@ip, ["email_change_verify:203.0.113.9"]},
    password_reset_submit: {@ip, ["password_reset_submit:203.0.113.9"]},
    invitation_accept: {@ip, ["invitation_accept:203.0.113.9"]},
    verification_link: {@ip, ["verification_link:203.0.113.9"]},
    oauth_initiation: {@ip, ["oauth_initiation:203.0.113.9"]},
    oauth_signin_callback: {@ip, ["oauth_signin_callback:203.0.113.9"]},
    integration_oauth_callback: {@ip, ["integration_oauth_callback:203.0.113.9"]},
    oauth_completion: {@ip, ["oauth_completion:203.0.113.9"]},
    booking_submit: {@ipv6, ["booking_submit:2001:db8:1:2::/64"]},
    booking_series_check: {@ip, ["booking_series_check:203.0.113.9"]},
    booking_slot_read: {@ip, ["booking_slot_read:203.0.113.9"]},
    booking_recipient:
      {@email, ["booking_recipient:ada@example.com:1h", "booking_recipient:ada@example.com:1d"]},
    booking_host_page: {42, ["booking_host_page:42:1h", "booking_host_page:42:1d"]},
    meeting_cancel: {@ip, ["meeting_cancel:203.0.113.9"]},
    meeting_keep: {@ip, ["meeting_keep:203.0.113.9"]},
    meeting_approval: {@ip, ["meeting_approval:203.0.113.9"]},
    booking_email_verification: {@ip, ["booking_email_verification:203.0.113.9"]},
    booking_verification_resend: {@ip, ["booking_verification_resend:203.0.113.9"]},
    guest_rsvp: {@ip, ["guest_rsvp:203.0.113.9"]},
    seat_manage: {@ip, ["seat_manage:203.0.113.9"]},
    booking_invitation: {@ip, ["booking_invitation:203.0.113.9"]},
    poll_register: {@ip, ["poll_register:203.0.113.9"]},
    poll_vote: {@ip, ["poll_vote:203.0.113.9"]},
    abuse_report: {@ip, ["abuse_report:203.0.113.9:10m", "abuse_report:203.0.113.9:1d"]},
    abuse_report_page: {42, ["abuse_report_page:42:1h", "abuse_report_page:42:1d"]},
    invitation_create: {42, ["invitation_create:user:42:1h", "invitation_create:user:42:1d"]},
    poll_host_invitations: {42, ["poll_invitations:user:42:1h", "poll_invitations:user:42:1d"]},
    poll_recipient_email:
      {@email, ["poll_recipient:ada@example.com:1h", "poll_recipient:ada@example.com:1d"]},
    poll_link_request:
      {"6f1c2b9e-0000-4000-8000-000000000001",
       ["poll_link_request:6f1c2b9e-0000-4000-8000-000000000001"]},
    telegram_webhook: {@ip, ["telegram_webhook:203.0.113.9"]},
    zoom_deauth: {@ip, ["zoom_deauth:203.0.113.9"]},
    stripe_webhook: {@ip, ["stripe_webhook:203.0.113.9"]},
    calendar_push: {@ip, ["calendar_push:203.0.113.9"]},
    calendar_webhook: {42, ["calendar_webhook:42"]},
    freebusy: {@ip, ["freebusy:203.0.113.9"]},
    meeting_ics: {@ip, ["meeting_ics:203.0.113.9"]},
    healthcheck: {@ip, ["healthcheck:203.0.113.9"]},
    scanner_probe: {@ip, ["scanner_probe:203.0.113.9"]},
    altcha_challenge: {@ip, ["altcha:challenge:203.0.113.9"]},
    analytics_visitor: {"abc123", ["analytics:visitor:abc123"]},
    analytics_ip: {@ip, ["analytics:ip:203.0.113.9"]},
    live_socket_frames: {"#PID<0.42.0>", ["live_socket_frames:#PID<0.42.0>"]},
    live_socket_connects: {@ip, ["live_socket_connects:203.0.113.9"]},
    live_socket_connect_log: {@ip, ["live_socket_connect_log:203.0.113.9"]},
    username_change: {"user:42", ["username_change:user:42"]},
    username_check: {"user:42", ["username_check:user:42"]},
    webhook_write: {42, ["webhook_write:42"]},
    webhook_test: {42, ["webhook_test:42"]},
    webhook_token_regen: {42, ["webhook_token_regen:42"]},
    webhook_form: {"user:42", ["webhook_form:user:42"]},
    webhook_form_validate: {"ip:203.0.113.9", ["webhook_form_validate:ip:203.0.113.9"]},
    calendar_refresh: {42, ["calendar_refresh:42"]},
    contact_search: {42, ["contact_search:42"]},
    integration_write: {42, ["integration_write:42"]},
    series_rule_read: {42, ["series_rule_read:42"]},
    integration_appearance: {42, ["integration_appearance:42"]},
    calendar_selection: {42, ["calendar_selection:42"]},
    calendar_visibility: {42, ["calendar_visibility:42"]},
    calendar_event_edit: {42, ["calendar_event_edit:42"]},
    calendar_ics_import: {42, ["calendar_ics_import:42"]},
    calendar_ics_read: {42, ["calendar_ics_read:42"]},
    calendar_event_move:
      {42,
       [
         "calendar_event_move:42:1m",
         "calendar_event_move:42:5m",
         "calendar_event_move:42:1h",
         "calendar_event_move:42:1d"
       ]},
    meeting_type_write: {42, ["meeting_type_write:42"]},
    poll_create: {42, ["poll_create:42:10m", "poll_create:42:1d"]},
    meeting_type_autosave: {42, ["meeting_type_autosave:42"]},
    meeting_filter: {42, ["meeting_filter:42"]},
    avatar_upload: {42, ["avatar_upload:42"]},
    theme_upload: {42, ["theme_upload:42"]},
    theme_customization: {42, ["theme_customization:42"]},
    embed_domain_update: {42, ["embed_domain_update:42"]},
    dashboard_cancel: {42, ["dashboard_cancel:42"]},
    dashboard_reschedule: {42, ["dashboard_reschedule:42"]},
    dashboard_meeting_approval: {42, ["dashboard_meeting_approval:42"]},
    dashboard_add_guests: {42, ["dashboard_add_guests:42"]},
    sending_budget_new: {42, ["sending_budget:user:42:1h", "sending_budget:user:42:1d"]},
    sending_budget_established: {42, ["sending_budget:user:42:1h", "sending_budget:user:42:1d"]},
    sending_budget_trusted: {42, ["sending_budget:user:42:1h", "sending_budget:user:42:1d"]},
    first_contact_recipient_new:
      {@email,
       [
         "first_contact_recipient:ada@example.com:1h",
         "first_contact_recipient:ada@example.com:1d"
       ]},
    first_contact_recipient_established:
      {@email,
       [
         "first_contact_recipient:ada@example.com:1h",
         "first_contact_recipient:ada@example.com:1d"
       ]},
    first_contact_recipient_trusted:
      {@email,
       [
         "first_contact_recipient:ada@example.com:1h",
         "first_contact_recipient:ada@example.com:1d"
       ]},
    dashboard_quick_add_meeting: {42, ["dashboard_quick_add_meeting:42"]},
    connect_status_check: {42, ["connect_status_check:42"]},
    payment_initiation: {42, ["payment_initiation:user:42"]},
    availability_add_break: {7, ["availability:add_break:7"]},
    availability_quick_break: {7, ["availability:quick_break:7"]},
    availability_update_hours: {7, ["availability:update_hours:7"]}
  }

  setup do
    :ok
  end

  test "every limit in the table has its keys pinned here" do
    assert Enum.sort(Map.keys(Limits.all())) == Enum.sort(Map.keys(@expected))
  end

  test "the table is exactly the limits of every area module" do
    {:ok, modules} = :application.get_key(:tymeslot, :modules)
    prefix = Atom.to_string(Limits) <> "."

    area_names =
      for module <- modules,
          String.starts_with?(Atom.to_string(module), prefix),
          Area in behaviours(module),
          name <- Map.keys(module.limits()),
          do: name

    assert Enum.sort(area_names) == Enum.sort(Map.keys(Limits.all()))
  end

  test "a name defined in two areas is refused rather than overridden" do
    assert %{own: [limit: 1], other: [limit: 2]} =
             Area.merge_disjoint([%{own: [limit: 1]}, %{other: [limit: 2]}])

    assert_raise ArgumentError, ~r/defined twice: \[:own\]/, fn ->
      Area.merge_disjoint([%{own: [limit: 1]}, %{other: [limit: 2], own: [limit: 3]}])
    end
  end

  for {name, {key, buckets}} <- @expected do
    test "#{name} charges #{inspect(buckets)}" do
      assert charged(fn -> RateLimiter.check(unquote(name), unquote(key)) end) ==
               Enum.sort(unquote(buckets))
    end
  end

  test "login charges the pair, account, source and failure buckets" do
    charged =
      charged(fn ->
        RateLimiter.check_auth_rate_limit(@email, @ip)
        RateLimiter.record_auth_attempt(@email, @ip, false)
      end)

    assert charged ==
             Enum.sort([
               "login:ada@example.com|203.0.113.9",
               "login:ada@example.com",
               "login_ip:203.0.113.9",
               "login_fail:ada@example.com|203.0.113.9"
             ])
  end

  test "connection tests charge the provider's bucket per user" do
    charged =
      charged(fn ->
        RateLimiter.check_connection_test_rate_limit(:caldav, {:user, 42})
        RateLimiter.check_connection_test_rate_limit(:custom, {:user, 42}, :video_setup)
        RateLimiter.check_connection_test_rate_limit(:discovery, {:user, 42}, :discovery)
      end)

    assert charged ==
             Enum.sort([
               "caldav_connection:user:42",
               "custom_video_connection:user:42",
               "calendar_discovery:user:42"
             ])
  end

  defp charged(fun) do
    fun.()

    Enum.sort(RateLimit.keys())
  end

  defp behaviours(module) do
    module.module_info(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()
  end
end
