defmodule Tymeslot.Security.RateLimiter.Limits.Endpoints do
  @moduledoc """
  The rate limits on endpoints no person fills in: provider webhooks and
  push notifications, the calendar sync's reads, feeds, the healthcheck,
  scanner probes, bot-protection challenges, analytics ingestion and the
  LiveView socket. Most are flood caps that log nothing on refusal.
  """

  @behaviour Tymeslot.Security.RateLimiter.Limits.Area

  alias Tymeslot.Security.RateLimiter.Limits.Area

  @minute 60_000
  @hour 60 * @minute

  @limits %{
    # One bucket per provider, so a burst from one cannot refuse another's
    # deliveries: Zoom deauthorisation is a compliance obligation.
    telegram_webhook: [
      prefix: "telegram_webhook",
      scope: :source,
      limit: 100,
      window_ms: 10 * @minute,
      operation: "Telegram webhook",
      log: false,
      ban_evidence: false
    ],
    zoom_deauth: [
      prefix: "zoom_deauth",
      scope: :source,
      limit: 100,
      window_ms: 10 * @minute,
      operation: "Zoom deauthorisation webhook",
      log: false,
      ban_evidence: false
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
      log: false,
      ban_evidence: false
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
      log: false,
      ban_evidence: false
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
      log: false,
      ban_evidence: false
    ],
    meeting_ics: [
      prefix: "meeting_ics",
      scope: :source,
      limit: 60,
      window_ms: @minute,
      operation: "meeting calendar feed",
      log: false,
      ban_evidence: false
    ],
    healthcheck: [
      prefix: "healthcheck",
      scope: :source,
      limit: 30,
      window_ms: @minute,
      operation: "healthcheck",
      log: false,
      ban_evidence: false
    ],
    # Not a cap: the first hit in a window is the one
    # `TymeslotWeb.Plugs.RejectScannerProbesPlug` logs.
    scanner_probe: [
      prefix: "scanner_probe",
      scope: :source,
      limit: 1,
      window_ms: @hour,
      operation: "scanner probe",
      log: false,
      ban_evidence: false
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
      log: false,
      ban_evidence: false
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
      log: false,
      ban_evidence: false
    ],
    # Not a limit on the client: how often its refused connects are
    # logged.
    live_socket_connect_log: [
      prefix: "live_socket_connect_log",
      scope: :source,
      limit: 1,
      window_ms: @minute,
      operation: "LiveView socket connect refusal log",
      log: false,
      ban_evidence: false
    ]
  }

  @impl Area
  def limits, do: @limits
end
