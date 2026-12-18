defmodule Tymeslot.Security.RateLimiter.Limits.Booking do
  @moduledoc """
  The rate limits on what a host's public pages offer anyone: booking, the
  answers and links a booking's emails carry, invitation links, polls, and
  the form that reports a page for abuse.
  """

  @behaviour Tymeslot.Security.RateLimiter.Limits.Area

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Security.RateLimiter.Limits.Area

  @minute 60_000
  @hour 60 * @minute
  @day 24 * @hour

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

  @limits %{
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
    # The public form that reports a host's page for abuse
    # (`Tymeslot.AbuseReports.submit/3`). A person reports a page once;
    # a few more cover a mistyped form, and the day's cap keeps one
    # source from filling the operator's inbox or the table.
    abuse_report: [
      prefix: "abuse_report",
      scope: :source,
      tiers: [{"10m", 3, 10 * @minute}, {"1d", 10, @day}],
      operation: "abuse report",
      action: dgettext_noop("errors", "abuse reports")
    ],
    # The limit above is keyed on the source, so reports spread over many
    # addresses stay under it. This one is keyed on the host whose page is
    # reported, whatever the source: it keeps a flood from filling the table
    # or making an innocent page look heavily reported. Charged only for a
    # report about to be stored, so refused ones cannot keep a page closed
    # to reports, and a refusal tells the operator
    # (`Tymeslot.AbuseReports.Alerting.report_refused/1`).
    abuse_report_page: [
      prefix: "abuse_report_page",
      scope: :user,
      tiers: [{"1h", 20, @hour}, {"1d", 100, @day}],
      operation: "abuse reports about one host",
      log: false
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
    ]
  }

  @impl Area
  def limits, do: @limits
end
