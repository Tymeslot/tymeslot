defmodule TymeslotWeb.Router do
  use TymeslotWeb, :router

  import TymeslotWeb.AdminDashboards

  alias Plug.Conn
  alias TymeslotWeb.Plugs.LocalePlug

  # =============================================================================
  # Healthcheck (early to avoid wildcard username routes)
  # =============================================================================

  scope "/", TymeslotWeb do
    pipe_through :api

    get "/healthcheck", HealthcheckController, :index

    # Proof-of-work challenges for the booking widget; the booking embed is
    # same-origin, so no CORS and no session.
    get "/altcha/challenge", AltchaChallengeController, :show
  end

  # Public free/busy feed — token-gated, declared early so it wins over the
  # wildcard username booking routes.
  scope "/", TymeslotWeb do
    pipe_through :public_feed

    get "/free-busy/:token", FreebusyController, :index
  end

  # =============================================================================
  # Webhook Routes
  # =============================================================================

  # A webhook whose signature covers the request body declares
  # `metadata: %{raw_body: true}`: `TymeslotWeb.Plugs.WebhookBodyCachePlug`
  # keeps the raw body of exactly those routes, since `Plug.Parsers` consumes
  # it before the controller can verify it.

  scope "/webhooks", TymeslotWeb do
    pipe_through :webhook

    # Only a deployment that handles its own Stripe account's events has this
    # endpoint; see `Tymeslot.Payments.Webhooks.Ingress`.
    if Application.compile_env(:tymeslot, :platform_webhook_registry) do
      post "/stripe", StripeWebhookController, :webhook, metadata: %{raw_body: true}
    end

    post "/stripe/connect", StripeWebhookController, :connect, metadata: %{raw_body: true}
  end

  # Calendar provider webhooks negotiate `text/plain` for their subscription
  # validation handshake, so they run through `:calendar_webhook` rather than the
  # json-only `:api` pipeline (which would 406 the handshake — see tymeslot_web.ex).
  scope "/webhooks", TymeslotWeb do
    pipe_through :calendar_webhook

    post "/google-calendar", GoogleCalendarWebhookController, :webhook
    post "/outlook-calendar", OutlookCalendarWebhookController, :notification
    post "/outlook-lifecycle", OutlookCalendarWebhookController, :lifecycle
  end

  # Zoom app deauthorization endpoint — POSTed by Zoom when a user uninstalls
  # the Marketplace app. Lives under /auth to mirror the OAuth callback path
  # and runs through the unauthenticated :api pipeline (no CSRF).
  scope "/", TymeslotWeb do
    pipe_through :api

    post "/auth/zoom/deauthorize", ZoomDeauthController, :deauthorize, metadata: %{raw_body: true}
  end

  # Telegram bot webhook (unauthenticated, outside :browser pipeline)
  scope "/api/telegram", TymeslotWeb do
    pipe_through :api

    post "/webhook", TelegramWebhookController, :webhook
  end

  # Slack OAuth callback (authenticated browser flow: the callback needs the
  # session cookie to redirect the user back to /dashboard/automation). The
  # install starts from the dashboard, which checks for a recent sign-in
  # before sending the browser to Slack.
  scope "/api/slack", TymeslotWeb do
    pipe_through [
      :browser,
      :require_authenticated_user,
      TymeslotWeb.Plugs.AdditionalDashboardPlugs
    ]

    get "/oauth/callback", SlackOAuthController, :callback
  end

  # =============================================================================
  # Dev-Only Routes
  # =============================================================================

  if Application.compile_env(:tymeslot, :dev_routes, false) do
    pipeline :dev_local_api do
      plug :accepts, ["json"]
      plug TymeslotWeb.Plugs.EnsureLocalAccessPlug, error_view: TymeslotWeb.ErrorJSON
    end

    scope "/dev", TymeslotWeb.Dev do
      pipe_through :browser

      get "/embed-test", EmbedTestController, :index
    end

    # Switches the bot-protection provider for the e2e browser matrix. A
    # write on GET, so loopback only.
    scope "/dev", TymeslotWeb.Dev do
      pipe_through :dev_local_api

      get "/captcha", CaptchaController, :update
    end

    scope "/dev", TymeslotWeb do
      pipe_through :browser

      live_session :dev_announcements_preview do
        live "/announcements", Dev.AnnouncementsPreviewLive, :index
      end
    end

    scope "/dev", TymeslotWeb do
      pipe_through [:browser, :require_authenticated_user]

      live_session :dev_onboarding,
        session: {TymeslotWeb.Plugs.LocalePlug, :live_session_data, []},
        on_mount: [
          {TymeslotWeb.Hooks.AuthLiveSessionHook, :ensure_authenticated},
          TymeslotWeb.Hooks.RecentAuthHook,
          TymeslotWeb.Hooks.AppLocaleHook,
          TymeslotWeb.Hooks.ClientInfoHook
        ] do
        live "/onboarding", OnboardingLive, :debug_welcome
        live "/onboarding/:step", OnboardingLive, :debug_step
      end
    end
  end

  # =============================================================================
  # Core Root Route
  # =============================================================================

  scope "/", TymeslotWeb do
    pipe_through :browser

    get "/", RootRedirectController, :index
  end

  # Answering a booking request from the link in the host's email. No session
  # is required — the signed token in the path is the authorisation — but
  # nothing is decided by loading the page; see `TymeslotWeb.MeetingRequestLive`.
  scope "/", TymeslotWeb do
    pipe_through :browser

    live_session :meeting_request,
      session: {TymeslotWeb.Plugs.LocalePlug, :live_session_data, []},
      on_mount: [{TymeslotWeb.Hooks.LocaleHook, :admin}, TymeslotWeb.Hooks.ClientInfoHook] do
      live "/meeting-request/:token", MeetingRequestLive, :show
    end
  end

  # A guest's own calendar entry, under their RSVP token, as a file and in
  # Google Calendar; the booker's and a seat's are further down. Declared
  # before `/guest/:token/:response`, which would otherwise take both paths.
  scope "/", TymeslotWeb do
    pipe_through :public_feed

    get "/guest/:token/calendar.ics", MeetingCalendarController, :guest
  end

  scope "/", TymeslotWeb do
    pipe_through :public_redirect

    get "/guest/:token/google-calendar", MeetingCalendarController, :guest_google
  end

  # Confirming a booking from the link in the attendee's verification email.
  # As above, the signed token is the authorisation and loading the page
  # confirms nothing; see `TymeslotWeb.BookingVerificationLive`. The reader is
  # the guest, so it resolves on the booking surface.
  scope "/", TymeslotWeb do
    pipe_through :guest_browser

    live_session :booking_verification,
      session: {TymeslotWeb.Plugs.LocalePlug, :live_session_data, []},
      on_mount: [TymeslotWeb.Hooks.LocaleHook, TymeslotWeb.Hooks.ClientInfoHook] do
      live "/verify-booking/:token", BookingVerificationLive, :show
    end

    # Reporting a host's page for abuse, from the link at the foot of their
    # booking and poll pages and of the emails they cause; see
    # `TymeslotWeb.AbuseReportLive`. "report" is a reserved username, so no
    # booking page can claim these paths.
    live_session :abuse_report,
      session: {TymeslotWeb.Plugs.LocalePlug, :live_session_data, []},
      on_mount: [TymeslotWeb.Hooks.LocaleHook, TymeslotWeb.Hooks.ClientInfoHook] do
      live "/report/:username", AbuseReportLive, :new
    end

    # Public guest RSVP (accept/decline) from the tokenised email link.
    # GET renders a confirmation landing page (no mutation, so safe for link prefetchers).
    # POST performs the RSVP write (CSRF-protected via the pipeline).
    get "/guest/:token/:response", GuestRsvpController, :confirm
    post "/guest/:token/:response", GuestRsvpController, :submit

    # Public group-booking seat management from the tokenised email link.
    # Same two-step pattern as guest RSVP: GET confirms, POST mutates.
    # The reschedule link redirects into the public booking picker.
    get "/seat/:token/cancel", SeatController, :cancel_confirm
    post "/seat/:token/cancel", SeatController, :cancel_submit
    get "/seat/:token/reschedule", SeatController, :reschedule

    # A host's personal invitation link for an invitation-only meeting type.
    # It redirects to the booking page, or to the host's page with a notice
    # the guest reads there.
    get "/invite/:token", BookingInvitationController, :show
  end

  # =============================================================================
  # Authentication Routes
  # =============================================================================

  scope "/", TymeslotWeb do
    pipe_through :browser

    # LiveView authentication routes with route bundle loading. A signed-in
    # user is sent on from the login and sign-up screens; the emailed-link
    # screens (password reset, email verification) stay reachable. A page a
    # guarded route sent the visitor from is kept for after sign-in. When SSO
    # is the only way in, the login page starts it straight away.
    scope "/" do
      pipe_through [
        TymeslotWeb.Plugs.ReturnTo,
        TymeslotWeb.Plugs.AutoOAuthRedirect,
        TymeslotWeb.Plugs.SignupBrowser
      ]

      live_session :auth,
        session: {TymeslotWeb.Plugs.LocalePlug, :live_session_data, []},
        on_mount: [
          {TymeslotWeb.Hooks.LocaleHook, :admin},
          {TymeslotWeb.Hooks.AuthLiveSessionHook,
           {:redirect_if_authenticated, actions: [:login, :signup], events: ["submit_signup"]}},
          TymeslotWeb.Hooks.RouteBundleHook
        ] do
        live "/auth/login", AuthLive, :login
        live "/auth/signup", AuthLive, :signup
        live "/auth/verify-email", AuthLive, :verify_email
        live "/auth/reset-password", AuthLive, :reset_password
        live "/auth/reset-password-sent", AuthLive, :reset_password_sent
        live "/auth/reset-password/:token", AuthLive, :reset_password_form
        live "/auth/complete-registration", AuthLive, :complete_registration
        live "/auth/password-reset-success", AuthLive, :password_reset_success
      end
    end

    # Convenience redirects for mistyped auth slugs. Defined before the
    # `/:username` booking-page catch-all so they resolve here rather than as a
    # username lookup. See TymeslotWeb.AuthAliasController.
    get "/login", AuthAliasController, :login
    get "/signin", AuthAliasController, :login
    get "/sign-in", AuthAliasController, :login
    get "/signup", AuthAliasController, :signup
    get "/sign-up", AuthAliasController, :signup
    get "/register", AuthAliasController, :signup

    # Emailed one-time links (email change here, verification below): GET only
    # renders a confirmation page, so link prefetchers cannot consume the
    # token; POST performs the change (CSRF-protected via :browser).
    get "/email-change/:token", EmailChangeController, :confirm
    post "/email-change/:token", EmailChangeController, :verify

    # An admin's invitation from the emailed link. GET renders the page to
    # choose how to sign in; POST spends the token with a password, and the
    # provider route starts a social sign-in that spends it on the callback
    # (a POST, so another site cannot start one with an invitation it holds).
    get "/auth/invitation/:token", InvitationController, :show
    post "/auth/invitation/:token", InvitationController, :accept
    post "/auth/invitation/:token/:provider", InvitationController, :social

    # The one page an account pending deletion can reach while signed in.
    # It has to come before "/auth/:provider", which would otherwise take it.
    get "/auth/restore", AccountRestoreController, :show
    post "/auth/restore", AccountRestoreController, :restore

    # Where an identity provider sends the visitor back after signing them out.
    # Also before "/auth/:provider".
    scope "/" do
      pipe_through TymeslotWeb.Plugs.RedirectIfAuthenticated

      get "/auth/signed-out", SessionController, :signed_out
    end

    # OAuth routes (must remain as controllers for external redirects). Starting
    # a sign-in keeps a page named by `?redirect_to=`, so a signed-in user who
    # confirms who they are by signing in again comes back to it.
    scope "/" do
      pipe_through TymeslotWeb.Plugs.ReturnTo

      get "/auth/:provider", OAuthController, :request
    end

    get "/auth/:provider/callback", OAuthController, :callback
    post "/auth/complete", OAuthController, :complete
    get "/auth/oauth/confirm/:token", SocialSignupController, :show
    post "/auth/oauth/confirm/:token", SocialSignupController, :create
    get "/auth/oauth/confirm/:token/sign-in", SocialSignupController, :sign_in

    # Calendar, video and email sending OAuth callbacks
    get "/auth/google/calendar/callback", CalendarOAuthController, :google_callback
    get "/auth/outlook/calendar/callback", CalendarOAuthController, :outlook_callback
    get "/auth/google/video/callback", VideoOAuthController, :google_callback
    get "/auth/teams/video/callback", VideoOAuthController, :teams_callback
    get "/auth/zoom/video/callback", VideoOAuthController, :zoom_callback
    get "/auth/google/sending/callback", EmailSendingOAuthController, :google_callback
    get "/auth/outlook/sending/callback", EmailSendingOAuthController, :outlook_callback

    # Session management routes
    get "/auth/verify-complete/:token", SessionController, :confirm_verification
    post "/auth/verify-complete/:token", SessionController, :verify_and_login
  end

  # The password login form posts here. A signed-in user is sent on rather
  # than authenticated a second time.
  scope "/", TymeslotWeb do
    pipe_through [:browser, TymeslotWeb.Plugs.RedirectIfAuthenticated]

    post "/auth/session", SessionController, :create
  end

  # Signing out skips the CSRF check. Its token goes stale whenever the session
  # changes (signed out in another tab, cookie expired), and a stale Sign Out
  # should still sign out rather than fail. Nothing is lost: the worst a forged
  # request could do is sign someone out, and the SameSite=Lax session cookie
  # is not sent on a cross-site form post anyway. The skip below covers Sobelow's
  # Config.CSRF finding for the deliberate omission and its Config.CSP false
  # positive (SecurityHeadersPlug sets the policy); unlike a .sobelow-skips
  # entry, it does not go stale when lines above it move.
  # sobelow_skip ["Config.CSRF", "Config.CSP"]
  pipeline :sign_out do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {TymeslotWeb.Layouts, :root}
    plug :put_secure_browser_headers
    plug TymeslotWeb.Plugs.SecurityHeadersPlug
    plug TymeslotWeb.Plugs.FetchCurrentUser, keep_dead_token: true
    plug TymeslotWeb.Plugs.SetLoggerMetadata
    plug TymeslotWeb.Plugs.LocalePlug, prefer_user_locale: true, surface: :admin
  end

  scope "/", TymeslotWeb do
    pipe_through :sign_out

    delete "/auth/logout", SessionController, :delete
  end

  # =============================================================================
  # Authenticated Routes
  # =============================================================================

  # Dashboard routes
  scope "/", TymeslotWeb do
    pipe_through [
      :browser,
      :require_authenticated_user,
      TymeslotWeb.Plugs.AdditionalDashboardPlugs
    ]

    live_session :authenticated,
      session: {TymeslotWeb.Plugs.LocalePlug, :live_session_data, []},
      on_mount: {TymeslotWeb.Hooks.DashboardHooks, :dashboard} do
      live "/dashboard", DashboardLive, :calendar
      live "/dashboard/overview", DashboardLive, :overview
      live "/dashboard/settings", DashboardLive, :settings
      live "/dashboard/availability", DashboardLive, :availability
      live "/dashboard/account", AccountLive
      live "/dashboard/meeting-settings", DashboardLive, :meeting_settings
      live "/dashboard/locations", DashboardLive, :locations
      live "/dashboard/languages", DashboardLive, :languages
      live "/dashboard/languages/:language", DashboardLive, :languages
      live "/dashboard/calendar", DashboardLive, :calendar
      live "/dashboard/calendar-integration", DashboardLive, :calendar_integration
      live "/dashboard/video-integration", DashboardLive, :video_integration
      live "/dashboard/integrations", DashboardLive, :integrations
      live "/dashboard/automation", DashboardLive, :automation
      live "/dashboard/pages", DashboardLive, :theme
      live "/dashboard/pages/customize/:theme_id", DashboardLive, :theme_customization
      live "/dashboard/meetings", DashboardLive, :meetings
      live "/dashboard/polls", DashboardLive, :polls
      live "/dashboard/embed", DashboardLive, :embed
      live "/dashboard/analytics", Dashboard.AnalyticsLive, :index
      live "/dashboard/payments", DashboardLive, :payments
    end

    get "/dashboard/contacts/search", Dashboard.ContactSearchController, :search

    # Where Stripe sends the host back; must equal `Stripe.OAuth.redirect_uri/0`.
    get "/dashboard/payments/connect/callback", Dashboard.PaymentsController, :callback

    # The booking pages screen is also reached by these older addresses, which
    # live on in bookmarks and sent emails.
    get "/dashboard/theme", Dashboard.PagesRedirectController, :pages
    get "/dashboard/theme/customize/:theme_id", Dashboard.PagesRedirectController, :customize
  end

  # =============================================================================
  # Admin Routes (self-hosted only — locked down in SaaS via enable_admin_ui)
  # =============================================================================
  scope "/admin", TymeslotWeb do
    pipe_through [
      :browser,
      :require_authenticated_user,
      TymeslotWeb.Plugs.RequireAdminUiEnabled,
      TymeslotWeb.Plugs.RequireAdmin
    ]

    live_session :admin,
      session: {TymeslotWeb.Plugs.LocalePlug, :live_session_data, []},
      on_mount: [
        {TymeslotWeb.Hooks.AuthLiveSessionHook, :ensure_authenticated},
        TymeslotWeb.Hooks.AppLocaleHook,
        TymeslotWeb.Hooks.EnsureAdminHook
      ] do
      # One route per tab; `TymeslotWeb.AdminLive.Tabs` is the list these must
      # match. `/settings` is kept as an alias for the old single-tab URL so
      # existing bookmarks still land somewhere sensible.
      live "/", AdminLive, :authentication
      live "/settings", AdminLive, :authentication
      live "/authentication", AdminLive, :authentication
      live "/email", AdminLive, :email
      live "/general", AdminLive, :general
      live "/users", AdminLive, :users
    end
  end

  # The metrics and errors dashboards, behind the same checks as the admin
  # pages above.
  scope "/admin" do
    pipe_through [
      :browser,
      :require_authenticated_user,
      TymeslotWeb.Plugs.RequireAdminUiEnabled,
      TymeslotWeb.Plugs.RequireAdmin
    ]

    admin_dashboards()
  end

  # Onboarding routes. The deployment's additional dashboard gates (plugs and
  # on_mount hooks) apply here too; see `TymeslotWeb.Hooks.DashboardHooks`.
  scope "/", TymeslotWeb do
    pipe_through [
      :browser,
      :require_authenticated_user,
      TymeslotWeb.Plugs.AdditionalDashboardPlugs
    ]

    live_session :onboarding,
      session: {TymeslotWeb.Plugs.LocalePlug, :live_session_data, []},
      on_mount: {TymeslotWeb.Hooks.DashboardHooks, :onboarding} do
      live "/onboarding", OnboardingLive, :index
      live "/onboarding/:step", OnboardingLive, :step
    end
  end

  # =============================================================================
  # Theme/Scheduling Routes
  # =============================================================================

  # Meeting management routes
  scope "/", TymeslotWeb do
    pipe_through [:maybe_missing_organiser, :theme_browser]

    live_session :meeting_management,
      session: {__MODULE__, :meeting_management_session, []},
      on_mount: [
        TymeslotWeb.Hooks.LocaleHook,
        TymeslotWeb.Hooks.ThemeHook,
        TymeslotWeb.Hooks.ClientInfoHook
      ] do
      live "/:username/meeting/:meeting_uid/cancel", Themes.Core.Dispatcher, :cancel

      live "/:username/meeting/:meeting_uid/cancel-confirmed",
           Themes.Core.Dispatcher,
           :cancel_confirmed

      live "/:username/meeting/:meeting_uid/reschedule", Themes.Core.Dispatcher, :reschedule

      # Every session of a booking series, for its booker; the series uid
      # is the page's bearer, as a meeting's uid is.
      live "/:username/series/:series_uid", Themes.Core.Dispatcher, :series
    end
  end

  # Booking links without a username: the form handed out while a host had
  # none. They resolve the meeting by its uid and redirect to the host's
  # current page. "meeting" is a reserved username, so nothing else can claim
  # these paths.
  scope "/meeting/:meeting_uid", TymeslotWeb do
    pipe_through :theme_browser

    get "/cancel", MeetingLinkController, :cancel
    get "/reschedule", MeetingLinkController, :reschedule
  end

  # A series page link without a username, resolved the same way: "series"
  # is a reserved username too.
  scope "/series/:series_uid", TymeslotWeb do
    pipe_through :theme_browser

    get "/", MeetingLinkController, :series
  end

  # Payment return pages (the Stripe Checkout success and cancel URLs). One
  # pair of LiveViews serves every theme; the slug selects it. Stripe stores
  # these URLs on each Checkout Session, so their shape must never change.
  scope "/", TymeslotWeb do
    pipe_through :theme_browser

    live_session :payment_return,
      session: {TymeslotWeb.Plugs.LocalePlug, :live_session_data, []},
      on_mount: [
        TymeslotWeb.Hooks.LocaleHook,
        TymeslotWeb.Hooks.ClientInfoHook
      ] do
      live "/themes/:theme_slug/payment-processing/:meeting_id",
           Themes.Shared.PaymentReturnLive.Processing

      live "/themes/:theme_slug/payment-cancelled/:meeting_id",
           Themes.Shared.PaymentReturnLive.Cancelled

      # A held group seat's checkout returns here. Stripe stores these URLs
      # with each session, so their shape never changes once shipped.
      live "/themes/:theme_slug/payment-processing/seat/:seat_hold_id",
           Themes.Shared.PaymentReturnLive.SeatProcessing

      live "/themes/:theme_slug/payment-cancelled/seat/:seat_hold_id",
           Themes.Shared.PaymentReturnLive.SeatCancelled
    end
  end

  # Public notice shown inside the iframe when an embed is rejected (the
  # embedding origin isn't allow-listed). Must be declared before the
  # `/:username` catch-all so it isn't shadowed by a username route, and runs
  # through its own pipeline so it frames on any origin.
  scope "/", TymeslotWeb do
    pipe_through :embed_notice

    get "/embed-unavailable", EmbedBlockedController, :index
  end

  # Public per-meeting calendar download (.ics). Access is gated by the
  # unguessable meeting UID scoped to the organiser's username (IDOR-safe),
  # or for a group-booking seat by the seat's management token.
  # Runs through :public_feed (accepts the `ics` format) and must be declared
  # before the `/:username` catch-all so it isn't shadowed by a username route.
  scope "/", TymeslotWeb do
    pipe_through :public_feed

    get "/:username/meeting/:meeting_uid/calendar.ics", MeetingCalendarController, :show

    # A group-booking seat's own calendar entry, under its management token
    # (the shared slot's uid is never handed to a participant).
    get "/seat/:token/calendar.ics", MeetingCalendarController, :seat
  end

  # The same entries opened in Google Calendar: a redirect to its prefilled
  # new-event form, gated exactly as the downloads above are. A browser
  # navigation asks for HTML, which `:public_feed` does not offer.
  scope "/", TymeslotWeb do
    pipe_through :public_redirect

    get "/:username/meeting/:meeting_uid/google-calendar", MeetingCalendarController, :google
    get "/seat/:token/google-calendar", MeetingCalendarController, :seat_google
  end

  # Public poll voting page. Declared before `:username_scheduling` so the
  # `/:username/poll/:token` route is matched ahead of the `/:username/:slug`
  # scheduling catch-all, which would otherwise swallow it.
  scope "/", TymeslotWeb do
    pipe_through [:maybe_missing_organiser, :theme_browser]

    live_session :poll_voting,
      session: {TymeslotWeb.Plugs.LocalePlug, :live_session_data, []},
      on_mount: [
        TymeslotWeb.Hooks.LocaleHook,
        TymeslotWeb.Hooks.ThemeHook,
        TymeslotWeb.Hooks.ClientInfoHook
      ] do
      live "/:username/poll/:token", Themes.Core.Dispatcher, :poll_voting
    end
  end

  # Username-based scheduling routes (must be before catch-all)
  scope "/", TymeslotWeb do
    pipe_through [
      :maybe_missing_organiser,
      :theme_browser,
      TymeslotWeb.Plugs.CaptureReferrerPlug
    ]

    live_session :username_scheduling,
      session: {__MODULE__, :scheduling_session, []},
      on_mount: [
        TymeslotWeb.Hooks.EmbedAuthHook,
        TymeslotWeb.Hooks.LocaleHook,
        # Settles the booking URL before `ThemeHook`, which reads the
        # organiser it found rather than looking them up again.
        TymeslotWeb.Live.Scheduling.PageAddress,
        TymeslotWeb.Hooks.ThemeHook,
        TymeslotWeb.Hooks.ClientInfoHook,
        TymeslotWeb.Hooks.PageViewHook
      ] do
      live "/:username", Themes.Core.Dispatcher, :overview
      live "/:username/thank-you", Themes.Core.Dispatcher, :confirmation
      # A meeting type of the username's page, or the start page of one of its
      # booking pages: `TymeslotWeb.Live.Scheduling.PageAddress` tells them
      # apart, since a page's slug and a type's never meet within a profile.
      live "/:username/:slug", Themes.Core.Dispatcher, :schedule
      # Before `/:username/:page/:slug`. Where `:slug` is a page's,
      # `PageAddress` reads it as that page's type slugged "book".
      live "/:username/:slug/book", Themes.Core.Dispatcher, :booking
      # A booking page's flow, `/:username/:page` being its start page above.
      # "thank-you" is no type's or page's slug, so its route goes first.
      live "/:username/:page/thank-you", Themes.Core.Dispatcher, :confirmation
      live "/:username/:page/:slug", Themes.Core.Dispatcher, :schedule
      live "/:username/:page/:slug/book", Themes.Core.Dispatcher, :booking
    end
  end

  # =============================================================================
  # Catch-all Route
  # =============================================================================

  scope "/", TymeslotWeb do
    pipe_through [:missing_page, :browser]

    get "/*path", FallbackController, :index
  end

  @doc false
  @spec scheduling_session(Plug.Conn.t()) :: map()
  def scheduling_session(conn) do
    conn
    |> LocalePlug.live_session_data()
    |> Map.merge(%{
      "embed_token" => conn.assigns[:embed_token],
      "scheduling_referrer" => Conn.get_session(conn, "scheduling_referrer"),
      # Forwarded so PageViewHook can recognise an organiser viewing their own
      # booking page and skip logging that self-visit. Only the id travels:
      # this map is signed, not encrypted, into the public page's HTML, so the
      # session token must never be put here.
      "viewer_user_id" => viewer_user_id(conn)
    })
  end

  @doc false
  @spec meeting_management_session(Plug.Conn.t()) :: map()
  def meeting_management_session(conn) do
    # Lets the page tell its organiser from the attendee, whose link the
    # organiser's own reminder email carries too.
    conn
    |> LocalePlug.live_session_data()
    |> Map.put("viewer_user_id", viewer_user_id(conn))
  end

  defp viewer_user_id(conn) do
    case conn.assigns[:current_user] do
      %{id: id} -> id
      _anonymous -> nil
    end
  end
end
