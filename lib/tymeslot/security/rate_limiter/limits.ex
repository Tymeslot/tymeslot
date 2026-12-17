defmodule Tymeslot.Security.RateLimiter.Limits do
  @moduledoc """
  Every named rate limit, in one table.

  Each entry says how its bucket key is built, what it allows, and how a
  refusal is labelled:

  - `:prefix`: the start of the bucket key. Keys are `"<prefix>:<key>"` and
    must stay byte-identical across releases, since live counters are keyed on
    them; `RateLimiterKeysTest` pins every one.
  - `:scope`: what the caller's key is, and so how it becomes the last part of
    the bucket key.
    - `:source`: a client address, keyed by `RateLimiter.source_key/1` (IPv6
      by its /64).
    - `:user`: a user id, which must be a positive integer; anything else is
      refused as `{:error, :invalid_user_id}` rather than collapsed into one
      shared bucket.
    - `:id`: another record's id (an integration), refused as
      `{:error, :invalid_id}` on the same terms.
    - `:email`: an address, trimmed and downcased so its variants share one
      bucket.
    - `:key`: a string the caller has already built (an id, a hash, an actor).
  - Either `:limit` and `:window_ms` for one window, or `:tiers`, a list of
    `{label, limit, window_ms}` ordered shortest window first, each charged as
    `"<bucket>:<label>"`. No window runs past a day: the limiter keeps its hits
    in node-local ETS, which every deploy clears, so a longer one promised a
    policy nobody enforced while holding one row per hit for its whole span.
    `:tiers` may instead be `{module, function, args}`, called as the entry
    is read, for tiers that runtime config sizes.
  - `:operation`: the English bucket name the log line carries.
  - `:action`: optional, the localised plural the refusal says out loud
    ("the limit of 5 signup attempts"), stored as a msgid.
  - `:log`: `false` where a refusal writes no log line here: the flood caps
    on machine-to-machine endpoints, whose refusals would otherwise write one
    warning per request under a flood; limits whose refusal has never been
    logged (form keystrokes, public poll voting, settings edits); reads of
    a booking page's times, refused once per click of a script; the
    auth limits, whose refusals the auth flows log once as a
    `rate_limit_violation` security event (`Tymeslot.Auth.RateLimit`);
    the per-host booking cap and the LiveView socket's caps, whose refusals
    the booking guard and `TymeslotWeb.LiveSocket` log as security events; and
    the scanner probe limit, which exists to keep a scan to one log line.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Security.RateLimiter.DashboardLimits

  @minute 60_000
  @hour 60 * @minute
  @day 24 * @hour

  @payment_limits Application.compile_env(:tymeslot, :payment_rate_limits, [])

  @type scope :: :source | :user | :id | :email | :key
  @type tier :: {String.t(), pos_integer(), pos_integer()}
  @type t :: keyword()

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

  # Poll emails, counted per address emailed (`Tymeslot.Polls.EmailLimits`).
  @poll_limits Application.compile_env!(:tymeslot, :poll_email_limits)
  @poll_host_tiers [
    {"1h", Keyword.fetch!(@poll_limits, :invitations_per_host_hour), @hour},
    {"1d", Keyword.fetch!(@poll_limits, :invitations_per_host_day), @day}
  ]
  # Invitation links a host creates for invitation-only meeting types.
  @invitation_limits Application.compile_env!(:tymeslot, :invitation_limits)
  @invitation_tiers [
    {"1h", Keyword.fetch!(@invitation_limits, :per_host_hour), @hour},
    {"1d", Keyword.fetch!(@invitation_limits, :per_host_day), @day}
  ]
  @poll_recipient_tiers [
    {"1h", Keyword.fetch!(@poll_limits, :per_recipient_hour), @hour},
    {"1d", Keyword.fetch!(@poll_limits, :per_recipient_day), @day}
  ]

  @limits DashboardLimits.merge_disjoint(%{
            # SMTP tests open an arbitrary public relay and send a message.
            # Charge the verified owner before connecting, including failures.
            custom_sender_test: [
              prefix: "custom_sender_test:user",
              scope: :user,
              limit: 5,
              window_ms: 10 * @minute,
              operation: "SMTP test send",
              log: false
            ],
            # Auth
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
            # for a bcrypt hash.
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

            # Bookings and the public booking links
            booking_submit: [
              prefix: "booking_submit",
              scope: :source,
              limit: 10,
              window_ms: 20 * @minute,
              operation: "booking submission"
            ],
            # The per-source bucket does not stop someone rotating addresses to bomb
            # one mailbox with confirmations; this caps the bookings that can target a
            # single attendee address, whatever the source.
            booking_recipient: [
              prefix: "booking_recipient",
              scope: :email,
              tiers: [{"1h", 5, @hour}, {"1d", 20, @day}],
              operation: "booking",
              action: dgettext_noop("errors", "bookings")
            ],
            # The two limits above are keyed on what the submitter controls, so a
            # script rotating addresses and inventing attendees stays under both
            # while it fills one host's calendar. This one is keyed on the host,
            # across all their meeting types, so spreading a flood over several
            # types gains nothing. It is a backstop against abuse, never a quota:
            # the hourly tier lets a group session with the most seats a meeting
            # type allows (999) fill within the hour. The guard only checks that
            # there is room, and a booking is charged once the page accepts it
            # (`BookingGuards.charge_host_cap/1`), so submissions refused later
            # (a taken slot, an error) cannot close a host's page.
            booking_host_page: [
              prefix: "booking_host_page",
              scope: :user,
              tiers: [{"1h", 1_000, @hour}, {"1d", 5_000, @day}],
              operation: "booking to one host",
              log: false
            ],
            # A series' sessions are checked against the host's calendars afresh, up
            # to a year of them, on every change to the choice (its count, a
            # session added) and every six weeks the flexible picker reads.
            # Charged per read, so an anonymous visitor cannot spend the host's
            # provider quota. The most a booker needs is about 36: 26 sessions
            # picked one by one across a year is 26 checks and 9 reads of six
            # weeks (`SeriesPicker` keeps those it read); stepping a count from
            # its least to its most is 25. A third of the limit, so an office
            # sharing an address, or a booker changing their mind, still fits.
            booking_series_check: [
              prefix: "booking_series_check",
              scope: :source,
              limit: 120,
              window_ms: 10 * @minute,
              operation: "booking series check"
            ],
            # What a booking page offers, read by an anonymous visitor: a month,
            # week, day or timezone change is one charge, opening the page up to
            # a few (`TymeslotWeb.Live.Scheduling.SlotReads`). Someone clicking
            # once a second uses 60 a minute, so several of them behind one office
            # or carrier address still fit.
            booking_slot_read: [
              prefix: "booking_slot_read",
              scope: :source,
              limit: 300,
              window_ms: @minute,
              operation: "booking slot read",
              log: false
            ],
            meeting_cancel: [
              prefix: "meeting_cancel",
              scope: :source,
              limit: 10,
              window_ms: 10 * @minute,
              operation: "meeting cancellation"
            ],
            meeting_keep: [
              prefix: "meeting_keep",
              scope: :source,
              limit: 10,
              window_ms: 10 * @minute,
              operation: "meeting keep"
            ],
            # The emailed link's answer. Keyed on the client rather than the meeting:
            # the token already binds a link to one request, so what is worth
            # bounding is somebody working through guessed or harvested links. The
            # dashboard's answer has its own `:dashboard_meeting_approval`.
            meeting_approval: [
              prefix: "meeting_approval",
              scope: :source,
              limit: 20,
              window_ms: 10 * @minute,
              operation: "booking request answer"
            ],
            # Confirming or disowning a held booking from the verification
            # email, keyed on the client for the same reason as
            # `:meeting_approval`.
            booking_email_verification: [
              prefix: "booking_email_verification",
              scope: :source,
              limit: 20,
              window_ms: 10 * @minute,
              operation: "booking email verification"
            ],
            # "Resend email" on the booking page's check-your-inbox step. Each
            # booking allows three resends (`EmailVerification.resend/1`); this
            # bounds one client across the bookings it makes, with the same
            # budget as `:booking_submit`, since a resend sends an email as a
            # booking does.
            booking_verification_resend: [
              prefix: "booking_verification_resend",
              scope: :source,
              limit: 10,
              window_ms: 20 * @minute,
              operation: "booking verification email resend"
            ],
            # Counts both the landing page and the response, keyed on the client for
            # the same reason as `:meeting_approval`.
            guest_rsvp: [
              prefix: "guest_rsvp",
              scope: :source,
              limit: 60,
              window_ms: @minute,
              operation: "guest RSVP"
            ],
            # A group participant's cancel landing page, cancellation and reschedule
            # redirect.
            seat_manage: [
              prefix: "seat_manage",
              scope: :source,
              limit: 60,
              window_ms: @minute,
              operation: "seat management"
            ],
            # A host's invitation link, `/invite/:token`. Keyed on the client:
            # each token is single-use, so what is worth bounding is somebody
            # working through guessed or harvested links.
            booking_invitation: [
              prefix: "booking_invitation",
              scope: :source,
              limit: 30,
              window_ms: @minute,
              operation: "invitation link"
            ],
            # A poll's public write actions, sized to a handful of legitimate
            # submissions a minute.
            poll_register: [
              prefix: "poll_register",
              scope: :source,
              limit: 5,
              window_ms: @minute,
              operation: "poll registration",
              log: false
            ],
            poll_vote: [
              prefix: "poll_vote",
              scope: :source,
              limit: 10,
              window_ms: @minute,
              operation: "poll vote",
              log: false
            ],
            invitation_create: [
              prefix: "invitation_create:user",
              scope: :user,
              tiers: @invitation_tiers,
              operation: "invitation link",
              action: dgettext_noop("errors", "invitation links")
            ],
            poll_host_invitations: [
              prefix: "poll_invitations:user",
              scope: :user,
              tiers: @poll_host_tiers,
              operation: "poll invitation"
            ],
            poll_recipient_email: [
              prefix: "poll_recipient",
              scope: :email,
              tiers: @poll_recipient_tiers,
              operation: "poll email"
            ],
            poll_link_request: [
              prefix: "poll_link_request",
              scope: :key,
              limit: Keyword.fetch!(@poll_limits, :link_requests_per_poll_hour),
              window_ms: @hour,
              operation: "poll link request",
              log: false
            ],

            # Machine-to-machine endpoints
            # One bucket per provider, so a burst from one cannot refuse another's
            # deliveries: Zoom deauthorisation is a compliance obligation.
            telegram_webhook: [
              prefix: "telegram_webhook",
              scope: :source,
              limit: 100,
              window_ms: 10 * @minute,
              operation: "Telegram webhook",
              log: false
            ],
            zoom_deauth: [
              prefix: "zoom_deauth",
              scope: :source,
              limit: 100,
              window_ms: 10 * @minute,
              operation: "Zoom deauthorisation webhook",
              log: false
            ],
            # Stripe delivers every event from a small published pool of addresses,
            # so a bucket as tight as `:telegram_webhook` would refuse a burst and delay the
            # event a paid booking is waiting on. Signatures are verified after this,
            # so it only bounds unsigned floods.
            stripe_webhook: [
              prefix: "stripe_webhook",
              scope: :source,
              limit: 1_000,
              window_ms: @minute,
              operation: "Stripe webhook",
              log: false
            ],
            # Google and Microsoft Graph deliver every tenant's notifications from a
            # small pool of their own addresses, so one key here aggregates the whole
            # instance's push traffic: a flood cap, not a fair-use ceiling. A limit
            # tight enough to bound one tenant would throttle all of them, and Graph
            # drops a subscription whose endpoint keeps refusing it.
            # `:calendar_webhook` is what bounds one tenant's work.
            calendar_push: [
              prefix: "calendar_push",
              scope: :source,
              limit: 1_000,
              window_ms: @minute,
              operation: "calendar push",
              log: false
            ],
            # Reads of a Google or Outlook series' master by the sync, one GET each
            # (`Tymeslot.Integrations.Calendar.SeriesRules`), charged before every
            # read whatever it answers, so a run of failures spends the budget too.
            series_rule_read: [
              prefix: "series_rule_read",
              scope: :id,
              limit: 50,
              window_ms: 10 * @minute,
              operation: "series rule read",
              log: false
            ],
            calendar_webhook: [
              prefix: "calendar_webhook",
              scope: :id,
              limit: 60,
              window_ms: @minute,
              operation: "calendar webhook",
              log: false
            ],
            freebusy: [
              prefix: "freebusy",
              scope: :source,
              limit: 60,
              window_ms: @minute,
              operation: "free/busy feed",
              log: false
            ],
            meeting_ics: [
              prefix: "meeting_ics",
              scope: :source,
              limit: 60,
              window_ms: @minute,
              operation: "meeting calendar feed",
              log: false
            ],
            healthcheck: [
              prefix: "healthcheck",
              scope: :source,
              limit: 30,
              window_ms: @minute,
              operation: "healthcheck",
              log: false
            ],
            # Not a cap: the first hit in a window is the one
            # `TymeslotWeb.Plugs.RejectScannerProbesPlug` logs.
            scanner_probe: [
              prefix: "scanner_probe",
              scope: :source,
              limit: 1,
              window_ms: @hour,
              operation: "scanner probe",
              log: false
            ],
            # ALTCHA challenges: one booking needs one, but many visitors share an
            # address behind one NAT (an office, a carrier-grade NAT), and issuing a
            # challenge costs only an HMAC, so the cap is high. The refusal is logged
            # nowhere because a flood would write a warning per request.
            altcha_challenge: [
              prefix: "altcha:challenge",
              scope: :source,
              limit: 120,
              window_ms: @minute,
              operation: "altcha challenge",
              log: false
            ],
            # Analytics ingestion: a real visitor cannot click 30 times a minute, and
            # the per-source cap catches clients that cycle user agents to defeat the
            # visitor fingerprint. Refusals drop events silently.
            analytics_visitor: [
              prefix: "analytics:visitor",
              scope: :key,
              limit: 30,
              window_ms: @minute,
              operation: "analytics event",
              log: false
            ],
            analytics_ip: [
              prefix: "analytics:ip",
              scope: :source,
              limit: 300,
              window_ms: @minute,
              operation: "analytics event",
              log: false
            ],
            live_socket_frames: [
              prefix: "live_socket_frames",
              scope: :key,
              limit: 1_500,
              window_ms: 10_000,
              operation: "LiveView socket frames",
              log: false
            ],
            # One connect per page load, and one per open page when a deploy
            # reconnects them all. A whole company or a mobile carrier may be
            # behind one address, so this is sized for hundreds of open pages
            # coming back at once; past it, each further minute lets as many
            # in again (`TymeslotWeb.LiveSocket`).
            live_socket_connects: [
              prefix: "live_socket_connects",
              scope: :source,
              limit: 600,
              window_ms: @minute,
              operation: "LiveView socket connects",
              log: false
            ],
            # Not a limit on the client: how often its refused connects are
            # logged.
            live_socket_connect_log: [
              prefix: "live_socket_connect_log",
              scope: :source,
              limit: 1,
              window_ms: @minute,
              operation: "LiveView socket connect refusal log",
              log: false
            ],

            # Profile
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
            ],

            # The dashboard's per-organiser limits live in `DashboardLimits`, merged in
            # above.
            payment_initiation: [
              prefix: "payment_initiation:user",
              scope: :user,
              limit: Keyword.get(@payment_limits, :max_attempts, 5),
              window_ms: Keyword.get(@payment_limits, :window_ms, 10 * @minute),
              operation: "payment initiation",
              log: false
            ],
            # Keyed on the schedule being edited.
            availability_add_break: [
              prefix: "availability:add_break",
              scope: :key,
              limit: 8,
              window_ms: @minute,
              operation: "availability break",
              log: false
            ],
            availability_quick_break: [
              prefix: "availability:quick_break",
              scope: :key,
              limit: 8,
              window_ms: @minute,
              operation: "availability quick break",
              log: false
            ],
            availability_update_hours: [
              prefix: "availability:update_hours",
              scope: :key,
              limit: 10,
              window_ms: 10_000,
              operation: "availability hours update",
              log: false
            ]
          })

  @type name :: atom()

  @doc "The entry for `name`; raises on a name that is not in the table."
  @spec fetch!(name()) :: t()
  def fetch!(name), do: @limits |> Map.fetch!(name) |> resolve()

  @doc "Every entry, by name."
  @spec all() :: %{name() => t()}
  def all, do: Map.new(@limits, fn {name, entry} -> {name, resolve(entry)} end)

  defp resolve(entry) do
    case Keyword.fetch(entry, :tiers) do
      {:ok, {module, function, args}} -> Keyword.put(entry, :tiers, apply(module, function, args))
      _fixed -> entry
    end
  end
end
