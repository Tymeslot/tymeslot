defmodule Tymeslot.Security.RateLimiter.Limits.Accounts do
  @moduledoc """
  The rate limits on getting into an account and looking after it: signup,
  the verification, password reset and email change emails and links,
  confirming the password, OAuth sign-in and the integration OAuth return,
  and the username. Login itself is `Tymeslot.Security.RateLimiter.Auth`.
  """

  @behaviour Tymeslot.Security.RateLimiter.Limits.Area

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Security.RateLimiter.Limits.Area

  @minute 60_000
  @hour 60 * @minute
  @day 24 * @hour

  # Per-source tiers for the account emails: a source can only spend its own
  # budget, so these run as long as the table allows.
  @source_email_tiers [
    {"1h", 5, @hour},
    {"1d", 10, @day}
  ]

  # Per-recipient tiers: anyone who can type an address or reach an account
  # can spend these, so they never outlast a day, and every flow charges the
  # source's own bucket first so that a source over its limit spends nothing
  # of the recipient's.
  @recipient_email_tiers [
    {"1h", 5, @hour},
    {"1d", 10, @day}
  ]

  @signup_tiers [
    {"10m", 5, 10 * @minute},
    {"1h", 8, @hour},
    {"1d", 10, @day}
  ]

  @limits %{
    # Re-entering the password to confirm a sensitive change. Keyed on
    # the account, since whoever guesses holds one of its sessions.
    identity_confirmation: [
      prefix: "identity_confirmation:user",
      scope: :user,
      tiers: [{"15m", 5, 15 * @minute}, {"1d", 20, @day}],
      operation: "identity confirmation",
      action: dgettext_noop("errors", "password confirmations")
    ],
    signup_ip: [
      prefix: "signup:ip",
      scope: :source,
      tiers: @signup_tiers,
      operation: "signup",
      action: dgettext_noop("errors", "signup attempts"),
      log: false
    ],
    signup_email: [
      prefix: "signup:email",
      scope: :email,
      tiers: @signup_tiers,
      operation: "signup",
      action: dgettext_noop("errors", "signup attempts"),
      log: false
    ],
    # Deliberately shared by the verification send and resend, signup with
    # an address that is already taken, and OAuth signup confirmation. The
    # taken-address path must spend the same budget as a real send, or the
    # difference in what is left would reveal whether the account exists.
    verification_ip: [
      prefix: "email_verification:ip",
      scope: :source,
      tiers: @source_email_tiers,
      operation: "email verification",
      action: dgettext_noop("errors", "verification emails"),
      log: false
    ],
    verification_user: [
      prefix: "email_verification:user",
      scope: :key,
      tiers: @recipient_email_tiers,
      operation: "email verification",
      action: dgettext_noop("errors", "verification emails"),
      log: false
    ],
    # Its own bucket, so that an attempt against an unverified account never
    # spends that account's own resend allowance.
    signup_attempt_notice: [
      prefix: "signup_attempt_notice:user",
      scope: :key,
      tiers: @recipient_email_tiers,
      operation: "signup attempt notice",
      action: dgettext_noop("errors", "verification emails"),
      log: false
    ],
    social_signup_confirmation: [
      prefix: "social_signup_confirmation:email",
      scope: :email,
      tiers: @recipient_email_tiers,
      operation: "social signup confirmation",
      action: dgettext_noop("errors", "verification emails"),
      log: false
    ],
    password_reset_ip: [
      prefix: "password_reset:ip",
      scope: :source,
      tiers: @source_email_tiers,
      operation: "password reset",
      action: dgettext_noop("errors", "password reset requests"),
      log: false
    ],
    password_reset_email: [
      prefix: "password_reset:email",
      scope: :email,
      tiers: @recipient_email_tiers,
      operation: "password reset",
      action: dgettext_noop("errors", "password reset requests"),
      log: false
    ],
    email_change_verify: [
      prefix: "email_change_verify",
      scope: :source,
      limit: 30,
      window_ms: @minute,
      operation: "email change verification",
      log: false
    ],
    # The reset token is the only secret on that form, and each attempt pays
    # for a password hash.
    password_reset_submit: [
      prefix: "password_reset_submit",
      scope: :source,
      limit: 30,
      window_ms: @minute,
      operation: "password reset submission",
      log: false
    ],
    # Accepting an invitation sets a first password against a token, the
    # same shape as a reset submission.
    invitation_accept: [
      prefix: "invitation_accept",
      scope: :source,
      limit: 30,
      window_ms: @minute,
      operation: "invitation acceptance",
      log: false
    ],
    verification_link: [
      prefix: "verification_link",
      scope: :source,
      limit: 30,
      window_ms: @minute,
      operation: "email verification link",
      log: false
    ],

    # OAuth sign-in
    oauth_initiation: [
      prefix: "oauth_initiation",
      scope: :source,
      limit: 10,
      window_ms: 10 * @minute,
      operation: "OAuth initiation",
      log: false
    ],
    oauth_signin_callback: [
      prefix: "oauth_signin_callback",
      scope: :source,
      limit: 20,
      window_ms: 2 * @minute,
      operation: "OAuth callback",
      log: false
    ],
    # The OAuth return from connecting a calendar, video, Slack or payments
    # account. Kept apart from `:oauth_signin_callback` so that a team behind
    # one address connecting integrations cannot lock its members out of
    # signing in. The calendar, video and Slack callbacks log their own
    # refusals.
    integration_oauth_callback: [
      prefix: "integration_oauth_callback",
      scope: :source,
      limit: 20,
      window_ms: 2 * @minute,
      operation: "integration OAuth callback",
      log: false
    ],
    oauth_completion: [
      prefix: "oauth_completion",
      scope: :source,
      limit: 6,
      window_ms: 20 * @minute,
      operation: "OAuth completion",
      log: false
    ],
    username_change: [
      prefix: "username_change",
      scope: :key,
      limit: 6,
      window_ms: 2 * @hour,
      operation: "username change",
      log: false
    ],
    username_check: [
      prefix: "username_check",
      scope: :key,
      limit: 60,
      window_ms: 2 * @minute,
      operation: "username check",
      log: false
    ]
  }

  @impl Area
  def limits, do: @limits
end
