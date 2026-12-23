defmodule Tymeslot.Emails.LinkRoutesTest do
  @moduledoc """
  Every link builder an email or notification takes its URLs from, run
  through the router to the page the link reaches.

  Asserting only that a link matches some route proves nothing: the booking
  page's catch-all (`/:username/:slug`) answers almost any two-segment path,
  so `/dashboard/booking-page` matches as readily as `/dashboard/meetings`.
  Each row therefore names the route pattern it must reach and the LiveView
  or controller action behind it. `route_info/4` ignores the query string,
  so an integrations link's `?tab=` is checked against the tabs the hub
  opens; other query parameters (`?intent=`, `?p=`) are not checked here.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :emails

  import Tymeslot.Factory

  alias Phoenix.Router
  alias Tymeslot.BookingPages
  alias Tymeslot.Emails.Shared.IntegrationLabels
  alias Tymeslot.MeetingPayments.Providers.Stripe.OAuth
  alias Tymeslot.Meetings.MeetingLinks
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.Recipient
  alias Tymeslot.Utils.UrlBuilder

  alias TymeslotWeb.{
    AuthLive,
    BookingVerificationLive,
    DashboardLive,
    EmailChangeController,
    GuestRsvpController,
    InvitationController,
    MeetingCalendarController,
    MeetingLinkController,
    MeetingRequestLive,
    RootRedirectController,
    SeatController,
    SessionController,
    SocialSignupController
  }

  alias TymeslotWeb.Dashboard.{IntegrationsHubComponent, PaymentsController}
  alias TymeslotWeb.Themes.Core.Dispatcher

  @uid "8a1f6f0e-6c47-4f0e-9d6e-3b1c2a7d9e10"
  @meeting_id "2b7c4d1e-0f5a-4c3b-8e9d-6a1b2c3d4e5f"

  describe "account and dashboard links" do
    test "each reaches its page" do
      assert_routes([
        {UrlBuilder.booking_url("alice"), {"/:username", Dispatcher, :overview}},
        {UrlBuilder.booking_url(nil), {"/", RootRedirectController, :index}},
        {UrlBuilder.email_change_url("tok"),
         {"/email-change/:token", EmailChangeController, :confirm}},
        {UrlBuilder.email_verification_url("tok"),
         {"/auth/verify-complete/:token", SessionController, :confirm_verification}},
        {UrlBuilder.password_reset_url("tok"),
         {"/auth/reset-password/:token", AuthLive, :reset_password_form}},
        {UrlBuilder.password_reset_request_url(),
         {"/auth/reset-password", AuthLive, :reset_password}},
        {UrlBuilder.invitation_url("tok"),
         {"/auth/invitation/:token", InvitationController, :show}},
        {UrlBuilder.sign_in_url(), {"/auth/login", AuthLive, :login}},
        {UrlBuilder.oauth_signup_confirmation_url("tok"),
         {"/auth/oauth/confirm/:token", SocialSignupController, :show}},
        {UrlBuilder.poll_url("alice", "ptok"),
         {"/:username/poll/:token", Dispatcher, :poll_voting}},
        {UrlBuilder.poll_url("alice", "ptok", p: "participant"),
         {"/:username/poll/:token", Dispatcher, :poll_voting}},
        {IntegrationLabels.settings_url(:calendar),
         {"/dashboard/integrations", DashboardLive, :integrations}},
        {IntegrationLabels.settings_url(:video),
         {"/dashboard/integrations", DashboardLive, :integrations}},
        {OAuth.redirect_uri(),
         {"/dashboard/payments/connect/callback", PaymentsController, :callback}}
      ])
    end

    test "every dashboard page reaches its page" do
      pages = %{
        home: {"/dashboard", DashboardLive, :calendar},
        integrations: {"/dashboard/integrations", DashboardLive, :integrations},
        meeting_settings: {"/dashboard/meeting-settings", DashboardLive, :meeting_settings},
        meetings: {"/dashboard/meetings", DashboardLive, :meetings},
        pages: {"/dashboard/pages", DashboardLive, :theme},
        payments: {"/dashboard/payments", DashboardLive, :payments},
        polls: {"/dashboard/polls", DashboardLive, :polls},
        settings: {"/dashboard/settings", DashboardLive, :settings}
      }

      # A page added to the builder without a row here fails, not skips.
      assert Enum.sort(Map.keys(pages)) == Enum.sort(UrlBuilder.dashboard_pages())

      assert_routes(for {page, route} <- pages, do: {UrlBuilder.dashboard_url(page), route})
    end
  end

  describe "booking links" do
    test "an organiser with a username gets their public pages" do
      links = MeetingLinks.build("alice", @uid)
      calendar = MeetingLinks.calendar_urls(%{uid: @uid}, %{username: "alice"})

      assert_routes([
        {links.view_url, {"/dashboard/meetings", DashboardLive, :meetings}},
        {links.reschedule_url,
         {"/:username/meeting/:meeting_uid/reschedule", Dispatcher, :reschedule}},
        {links.cancel_url, {"/:username/meeting/:meeting_uid/cancel", Dispatcher, :cancel}},
        {calendar.calendar_ics_url,
         {"/:username/meeting/:meeting_uid/calendar.ics", MeetingCalendarController, :show}},
        {calendar.google_calendar_url,
         {"/:username/meeting/:meeting_uid/google-calendar", MeetingCalendarController, :google}},
        {MeetingLinks.series_url(%{uid: @uid}, %{username: "alice"}),
         {"/:username/series/:series_uid", Dispatcher, :series}}
      ])
    end

    test "an organiser without a username gets the uid-only forms" do
      links = MeetingLinks.build(nil, @uid)

      assert_routes([
        {links.reschedule_url,
         {"/meeting/:meeting_uid/reschedule", MeetingLinkController, :reschedule}},
        {links.cancel_url, {"/meeting/:meeting_uid/cancel", MeetingLinkController, :cancel}}
      ])
    end

    test "the host's view, review and verification links reach their pages" do
      approval = MeetingLinks.approval_urls("tok")

      assert_routes([
        {MeetingLinks.host_view_url(@meeting_id),
         {"/dashboard/meetings", DashboardLive, :meetings}},
        {MeetingLinks.verification_url("tok"),
         {"/verify-booking/:token", BookingVerificationLive, :show}},
        {approval.review_url, {"/meeting-request/:token", MeetingRequestLive, :show}},
        {approval.approve_url, {"/meeting-request/:token", MeetingRequestLive, :show}},
        {approval.decline_url, {"/meeting-request/:token", MeetingRequestLive, :show}}
      ])
    end

    test "the link to book again reaches the page the meeting can be booked from" do
      user = insert(:user)
      username = "linkroutes-#{System.unique_integer([:positive])}"
      profile = insert(:profile, user: user, username: username)
      page = insert(:booking_page, profile: profile, slug: "audits")
      listed = insert(:meeting_type, user: user, name: "ISO audit")
      :ok = BookingPages.set_meeting_type(page, listed.id, true)
      private = insert(:meeting_type, user: user, name: "Quiet chat", is_private: true)

      booked = &struct(%MeetingSchema{organizer_user_id: user.id}, &1)

      rows = [
        {rebooking_url(booked.([]), profile), {"/:username", Dispatcher, :overview}},
        {rebooking_url(booked.(booking_page_id: page.id), profile),
         {"/:username/:slug", Dispatcher, :schedule}},
        {rebooking_url(booked.(meeting_type_id: private.id), profile),
         {"/:username/:slug", Dispatcher, :schedule}},
        {rebooking_url(booked.([]), %{profile | username: nil}),
         {"/", RootRedirectController, :index}}
      ]

      assert_routes(rows)
    end

    test "a guest's RSVP links answer the invitation" do
      urls = MeetingLinks.guest_rsvp_urls("tok")

      assert resolve(urls.accept_url) ==
               {"/guest/:token/:response", GuestRsvpController, :confirm}

      assert resolve(urls.decline_url) ==
               {"/guest/:token/:response", GuestRsvpController, :confirm}

      # The response segment is a parameter, so the route alone cannot tell
      # a valid answer from a misspelt one.
      assert path_params(urls.accept_url)["response"] == "accept"
      assert path_params(urls.decline_url)["response"] == "decline"
    end

    test "a guest's calendar links reach their entry, not the RSVP page beside it" do
      urls = MeetingLinks.guest_calendar_urls("tok")

      assert_routes([
        {urls.calendar_ics_url,
         {"/guest/:token/calendar.ics", MeetingCalendarController, :guest}},
        {urls.google_calendar_url,
         {"/guest/:token/google-calendar", MeetingCalendarController, :guest_google}}
      ])
    end
  end

  describe "a group participant's seat links" do
    test "each reaches the seat's own page" do
      recipient = %Recipient{kind: :participant, email: "p@example.com", management_token: "tok"}
      seen = Recipient.as_seen_by(%MeetingSchema{uid: @uid}, recipient)

      assert_routes([
        {seen.cancel_url, {"/seat/:token/cancel", SeatController, :cancel_confirm}},
        {seen.reschedule_url, {"/seat/:token/reschedule", SeatController, :reschedule}},
        {Recipient.seat_calendar_url("tok"),
         {"/seat/:token/calendar.ics", MeetingCalendarController, :seat}},
        {Recipient.seat_google_calendar_url("tok"),
         {"/seat/:token/google-calendar", MeetingCalendarController, :seat_google}}
      ])
    end
  end

  defp rebooking_url(meeting, profile),
    do: meeting |> BookingPages.rebooking_address(profile) |> UrlBuilder.booking_url()

  # Compares the whole table at once, so a failure lists every wrong link
  # with the page it reached instead.
  defp assert_routes(rows) do
    assert Enum.map(rows, fn {url, _target} -> {url, resolve(url)} end) == rows
  end

  defp resolve(url) do
    case route_info(url) do
      %{phoenix_live_view: {view, action, _opts, _live_session}, route: route} ->
        {route, view, action}

      %{plug: controller, plug_opts: action, route: route} ->
        {route, controller, action}

      :error ->
        :no_route
    end
  end

  defp path_params(url), do: route_info(url).path_params

  defp route_info(url) do
    base = UrlBuilder.base_url()
    assert String.starts_with?(url, base), "#{url} is not on #{base}"

    %URI{host: host, path: path} = uri = URI.parse(url)
    assert_known_tab(uri)
    Router.route_info(TymeslotWeb.Router, "GET", path || "/", host)
  end

  # `route_info/4` ignores the query string, and the integrations hub opens
  # its Calendars tab for any `?tab=` it does not know, so a misspelt tab
  # would otherwise pass unseen.
  defp assert_known_tab(%URI{path: "/dashboard/integrations", query: query} = uri) do
    tab = URI.decode_query(query || "")["tab"]

    assert tab in [nil | IntegrationsHubComponent.tab_params()],
           "#{URI.to_string(uri)} names a tab the integrations hub does not have"
  end

  defp assert_known_tab(_uri), do: :ok
end
