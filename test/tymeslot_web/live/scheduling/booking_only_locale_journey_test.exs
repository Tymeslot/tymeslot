defmodule TymeslotWeb.Live.Scheduling.BookingOnlyLocaleJourneyTest do
  @moduledoc """
  Dutch, the booking-only locale the configuration ships, end to end and with
  that configuration as it stands (no test helper puts it in place): an
  organiser offers it only once they add it, even while offering every
  interface language, and adds it on the Languages page; a guest of an
  organiser who has added it books in Dutch and is written to in Dutch while
  the organiser's copy stays in the host's language; an organiser who
  restricts the languages can leave it out; the guest's
  verification page follows the booking's language, and a meeting guest's
  reply page a Dutch browser's; and nothing the host
  uses as an interface (the dashboard, the account's interface language, the
  instance's interface default) offers or renders it.

  Every Dutch string expected here is read from the catalogue and checked to
  differ from the English, so a missing translation cannot pass. The unit
  rules behind each step (the two locale tiers, the guest pipeline, the admin
  defaults) are covered by `Tymeslot.LocalesTest`,
  `TymeslotWeb.RouterGuestPipelineTest` and
  `TymeslotWeb.AdminLiveLocaleDefaultsTest`.
  """

  use TymeslotWeb.LiveCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :integration
  @moduletag :i18n
  @moduletag :scheduling

  import Mox
  import Tymeslot.AdminPageHelpers, only: [admin_conn: 1]
  import Tymeslot.AppSettingsEnvHelpers, only: [restore_app_settings_env: 1]
  import Tymeslot.AuthTestHelpers, only: [log_in_user: 2]
  import Tymeslot.DashboardTestHelpers, only: [setup_dashboard_user: 1]
  import Tymeslot.Factory, only: [insert: 2]
  import Tymeslot.JourneyFixtureHelpers, only: [seed_organiser: 3]

  alias Ecto.Changeset
  alias Phoenix.HTML
  alias Tymeslot.AppSettings
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.ContentTranslations.Languages
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Locales
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.BookingDriver.Page

  @attendee %{name: "Sanne de Vries", email: "sanne@example.com"}

  # The queues a booking's work runs on; reminders are scheduled for later and
  # stay put, since draining leaves future jobs alone.
  @queues [:calendar_events, :video_rooms, :emails]

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    RateLimiter.clear_all()
    AvailabilityCache.clear_all()
    TestMocks.setup_subscription_mocks()

    recaptcha = Application.get_env(:tymeslot, :recaptcha, [])
    Application.put_env(:tymeslot, :recaptcha, Keyword.put(recaptcha, :booking_enabled, false))

    # The real email service, so the emails the jobs send are the ones a
    # person would receive; Swoosh's test adapter hands them to this process.
    email_service = Application.get_env(:tymeslot, :email_service_module)
    Application.put_env(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)
    Application.put_env(:swoosh, :shared_test_process, self())

    on_exit(fn ->
      Application.put_env(:tymeslot, :recaptcha, recaptcha)
      Application.put_env(:tymeslot, :email_service_module, email_service)
      Application.delete_env(:swoosh, :shared_test_process)
    end)

    Tymeslot.CalendarMock
    |> stub(:get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)
    |> stub(:get_booking_integration_info, fn _context -> {:error, :no_integration} end)
    |> stub(:create_event, fn _event_data, _context ->
      {:ok, CreatedEvent.new("dutch-journey-event-uid")}
    end)
    |> stub(:update_event, fn _uid, _event_data, _context -> :ok end)

    :ok
  end

  test "Dutch is a booking language and never an interface language" do
    assert "nl" in Locales.supported_codes(:booking)
    refute "nl" in Locales.supported_codes(:admin)
  end

  describe "offering Dutch" do
    setup do
      seed_organiser("1", "dutch-offer", [])
    end

    test "an unrestricted host does not offer Dutch until they add it", %{
      conn: conn,
      profile: profile
    } do
      assert profile.offer_all_locales

      {:ok, view, _html} = live(conn, "/#{profile.username}")
      view |> element("button[phx-click='toggle_language_dropdown']") |> render_click()
      assert has_element?(view, "button[phx-click='change_locale'][phx-value-locale='de']")
      refute has_element?(view, "button[phx-click='change_locale'][phx-value-locale='nl']")

      # A ?locale=nl falls back to the original, as any language not offered.
      assert {:error, {:redirect, %{to: to}}} = live(conn, "/#{profile.username}?locale=nl")
      assert URI.decode_query(URI.parse(to).query)["locale"] == "en"

      # So does a Dutch browser.
      {:ok, browser_view, _html} =
        conn |> put_req_header("accept-language", "nl") |> live("/#{profile.username}")

      assert has_element?(browser_view, ~s([data-locale="en"]))
    end

    test "a host who adds Dutch offers it", %{conn: conn, user: user, profile: profile} do
      user =
        Repo.update!(Changeset.change(user, onboarding_completed_at: DateTime.utc_now(:second)))

      host = conn |> init_test_session(%{}) |> log_in_user(user)

      {:ok, languages, _html} = live(host, ~p"/dashboard/languages")
      refute has_element?(languages, "#language-nl[checked]")

      languages |> element("#language-nl") |> render_click()

      assert Repo.reload!(profile).translation_locales == ["nl"]
      assert Repo.reload!(profile).offer_all_locales
      assert has_element?(languages, "#language-nl[checked]")
      assert has_element?(languages, "#languages-tabs-tab-translations")

      {:ok, view, _html} = live(build_conn(), "/#{profile.username}")
      view |> element("button[phx-click='toggle_language_dropdown']") |> render_click()

      assert has_element?(
               view,
               "button[phx-click='change_locale'][phx-value-locale='nl']",
               "Nederlands"
             )

      {:ok, dutch_view, _html} = live(build_conn(), "/#{profile.username}?locale=nl")
      assert has_element?(dutch_view, ~s([data-locale="nl"]))
    end
  end

  describe "a guest's booking" do
    setup do
      seed_organiser("1", "dutch-journey",
        types: [
          [name: "Quick Chat", slug: "quick-chat", duration_minutes: 30],
          [
            name: "Verified Chat",
            slug: "verified-chat",
            duration_minutes: 30,
            requires_email_verification: true
          ]
        ]
      )
    end

    # Dutch is booking-only, so the organiser opts in to it.
    setup %{profile: profile} do
      {:ok, profile} = Profiles.update_booking_languages(profile, %{translation_locales: ["nl"]})
      %{profile: profile}
    end

    @tag :capture_log
    test "a guest books in Dutch and receives Dutch email", %{
      conn: conn,
      user: user,
      profile: profile
    } do
      path = "/#{profile.username}/quick-chat?locale=nl"

      assert conn |> get(path) |> html_response(200) =~ ~s(<html lang="nl")

      {:ok, view, _html} = live(conn, path)
      assert has_element?(view, ~s([data-locale="nl"]))
      assert_shows(render(view), dutch("booking", "Select a Date & Time"))

      BookingDriver.book(view, attendee: @attendee)

      assert has_element?(
               view,
               "[data-intent='restart']",
               dutch("booking_confirmation", "Schedule Another Meeting")
             )

      meeting = Repo.get_by!(MeetingSchema, organizer_user_id: user.id)
      assert meeting.attendee_locale == "nl"

      drain()
      emails = drain_mailbox()

      attendee_email = email_to(emails, @attendee.email)

      assert String.starts_with?(
               attendee_email.subject,
               dutch_prefix(
                 "emails_booking",
                 "Appointment Confirmed - %{date} with %{name}",
                 :date
               )
             )

      assert attendee_email.text_body =~
               dutch("emails_booking", "Looking forward to meeting you!")

      organiser_email = email_to(emails, user.email)
      new_appointment = "New Appointment: %{name} - %{date}"

      assert String.starts_with?(
               organiser_email.subject,
               english_prefix("emails_booking", new_appointment, :name)
             )

      refute String.starts_with?(
               organiser_email.subject,
               dutch_prefix("emails_booking", new_appointment, :name)
             )
    end

    @tag :capture_log
    test "a guest who booked in Dutch keeps Dutch email after the host removes it", %{
      conn: conn,
      user: user,
      profile: profile
    } do
      {:ok, view, _html} = live(conn, "/#{profile.username}/quick-chat?locale=nl")
      BookingDriver.book(view, attendee: @attendee)
      drain()
      drain_mailbox()

      {:ok, profile} = Profiles.update_booking_languages(profile, %{translation_locales: []})
      refute "nl" in Languages.offered(profile)

      meeting = Repo.get_by!(MeetingSchema, organizer_user_id: user.id)
      assert {:ok, _cancelled} = Cancel.execute(meeting, caller: :organizer)
      drain()

      attendee_email = email_to(drain_mailbox(), @attendee.email)
      cancelled = "Meeting Cancelled - %{date} with %{name}"

      assert String.starts_with?(
               attendee_email.subject,
               dutch_prefix("emails_booking_changes", cancelled, :date)
             )

      refute String.starts_with?(
               attendee_email.subject,
               english_prefix("emails_booking_changes", cancelled, :date)
             )
    end

    @tag :capture_log
    test "the guest verification page renders Dutch", %{conn: conn, profile: profile} do
      {:ok, view, _html} = live(conn, "/#{profile.username}/verified-chat?locale=nl")
      BookingDriver.book(view, attendee: @attendee)
      drain()

      assert [verification] = drain_mailbox()

      assert String.starts_with?(
               verification.subject,
               dutch_prefix(
                 "emails_booking_requests",
                 "Confirm your booking with %{organizer}",
                 :organizer
               )
             )

      # A fresh browser with no language of its own: the page speaks the
      # booking's language.
      {:ok, verify_view, _html} = live(build_conn(), verify_path(verification))

      assert has_element?(
               verify_view,
               "[data-testid='confirm-booking']",
               dutch("booking_manage", "Confirm booking")
             )

      html = verify_view |> element("[data-testid='confirm-booking']") |> render_click()
      assert_shows(html, dutch("booking_manage", "Your booking is confirmed"))
    end

    # The reply link in the invitation carries no language, so the page
    # follows the guest's browser, on the booking surface's locales.
    test "a meeting guest's reply page renders Dutch", %{user: user} do
      meeting = insert(:meeting, organizer_user_id: user.id, attendee_locale: "nl")
      {:ok, [guest]} = Guests.create_for_meeting(meeting.id, ["joost@example.com"])

      html =
        build_conn()
        |> put_req_header("accept-language", "nl")
        |> get(~p"/guest/#{guest.rsvp_token}/accept")
        |> html_response(200)

      assert html =~ ~s(<html lang="nl")
      assert_shows(html, dutch("booking_manage", "You're about to accept"))
    end

    # A reply page is the guest's own, not the host's booking page, so which
    # languages the host offers there has no say in it.
    test "a meeting guest's reply page renders Dutch whatever the host offers", %{
      user: user,
      profile: profile
    } do
      {:ok, profile} = Profiles.update_booking_languages(profile, %{translation_locales: []})
      refute "nl" in Languages.offered(profile)

      meeting = insert(:meeting, organizer_user_id: user.id, attendee_locale: "nl")
      {:ok, [guest]} = Guests.create_for_meeting(meeting.id, ["joost@example.com"])

      html =
        build_conn()
        |> put_req_header("accept-language", "nl")
        |> get(~p"/guest/#{guest.rsvp_token}/accept")
        |> html_response(200)

      assert html =~ ~s(<html lang="nl")
      assert_shows(html, dutch("booking_manage", "You're about to accept"))
    end

    test "the booking page's language switcher offers Dutch", %{conn: conn, profile: profile} do
      {:ok, view, _html} = live(conn, "/#{profile.username}")
      view |> element("button[phx-click='toggle_language_dropdown']") |> render_click()

      assert has_element?(
               view,
               "button[phx-click='change_locale'][phx-value-locale='nl']",
               "Nederlands"
             )

      {:ok, conn} =
        view
        |> element("button[phx-click='change_locale'][phx-value-locale='nl']")
        |> render_click()
        |> follow_redirect(conn)

      {:ok, dutch_view, _html} = live(conn)
      assert has_element?(dutch_view, ~s([data-locale="nl"]))
    end

    test "a host can restrict offered languages to exclude Dutch", %{
      conn: conn,
      profile: profile
    } do
      profile
      |> Changeset.change(
        offer_all_locales: false,
        content_locale: "en",
        translation_locales: ["de"]
      )
      |> Repo.update!()

      {:ok, view, _html} = live(conn, "/#{profile.username}")
      view |> element("button[phx-click='toggle_language_dropdown']") |> render_click()
      assert has_element?(view, "button[phx-click='change_locale'][phx-value-locale='de']")
      refute has_element?(view, "button[phx-click='change_locale'][phx-value-locale='nl']")

      # A ?locale=nl the organiser does not offer reloads the page in the
      # original.
      assert {:error, {:redirect, %{to: to}}} = live(conn, "/#{profile.username}?locale=nl")
      assert URI.decode_query(URI.parse(to).query)["locale"] == "en"

      {:ok, original, _html} = live(conn, to)
      assert has_element?(original, ~s([data-locale="en"]))
    end
  end

  describe "the host's interface" do
    setup :setup_dashboard_user

    test "the dashboard never renders Dutch", %{conn: conn} do
      conn = put_req_header(conn, "accept-language", "nl")

      assert conn |> get("/dashboard?locale=nl") |> html_response(200) =~ ~s(<html lang="en")

      {:ok, view, _html} = live(conn, "/dashboard?locale=nl")
      assert Page.assigns(view).locale == "en"
    end

    test "the account's interface language does not list Dutch", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/dashboard/account")

      assert has_element?(view, "button[phx-click='change_language'][phx-value-locale='de']")
      refute has_element?(view, "button[phx-click='change_language'][phx-value-locale='nl']")
      refute render(view) =~ "Nederlands"
    end

    test "a forged request to make Dutch the interface language is refused", %{
      conn: conn,
      user: user
    } do
      {:ok, view, _html} = live(conn, "/dashboard/account")

      html = render_click(view, "change_language", %{"locale" => "nl"})

      assert html =~ "Could not save language preference."
      assert Repo.reload!(user).locale == user.locale
      assert Page.assigns(view).locale == "en"
    end

    test "the Languages tab offers Dutch for the booking pages", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/dashboard/languages")

      assert has_element?(view, "#language-nl")
      assert render(view) =~ "Nederlands"
    end
  end

  describe "the instance's language defaults" do
    setup :restore_app_settings_env
    setup %{conn: conn}, do: %{conn: init_test_session(conn, %{})}
    setup :admin_conn

    test "the booking default can be Dutch, the interface default cannot", %{conn: conn} do
      {:ok, lv, _html} = live(conn, ~p"/admin/general")

      refute has_element?(
               lv,
               "button[phx-value-key='admin_default_locale'][phx-value-locale='nl']"
             )

      lv
      |> element("button[phx-value-key='booking_default_locale'][phx-value-locale='nl']")
      |> render_click()

      assert %{booking_default_locale: "nl"} = AppSettings.get!()

      # A guest with no language of their own now gets Dutch.
      %{profile: profile} = seed_organiser("1", "dutch-default", [])
      {:ok, view, _html} = live(build_conn(), "/#{profile.username}")
      assert has_element?(view, ~s([data-locale="nl"]))

      # The interface default refuses Dutch even when asked directly.
      render_click(lv, "set_locale", %{"key" => "admin_default_locale", "locale" => "nl"})
      assert %{admin_default_locale: nil} = AppSettings.get!()
    end
  end

  # -- helpers ---------------------------------------------------------------

  # `msgid`'s Dutch msgstr, refused when it reads as the English does.
  defp dutch(domain, msgid, bindings \\ %{}) do
    translated = translate("nl", domain, msgid, bindings)
    english = translate("en", domain, msgid, bindings)

    refute translated == english,
           "#{domain}: #{inspect(msgid)} has no Dutch translation"

    translated
  end

  # The text a translation of `msgid` carries before `placeholder`: a
  # subject's fixed opening, ahead of the date or name filled into it.
  defp dutch_prefix(domain, msgid, placeholder) do
    prefix(dutch(domain, msgid, placeholders(msgid)), placeholder)
  end

  defp english_prefix(domain, msgid, placeholder) do
    prefix(translate("en", domain, msgid, placeholders(msgid)), placeholder)
  end

  defp prefix(text, placeholder) do
    [before | _rest] = String.split(text, "%{#{placeholder}}")
    refute before == "", "the translation opens with %{#{placeholder}}"
    before
  end

  # Binds each of `msgid`'s placeholders to itself, so the translation keeps
  # them where they stand.
  defp placeholders(msgid) do
    ~r/%\{(\w+)\}/
    |> Regex.scan(msgid, capture: :all_but_first)
    |> Map.new(fn [name] -> {String.to_existing_atom(name), "%{#{name}}"} end)
  end

  defp translate(locale, domain, msgid, bindings) do
    Gettext.with_locale(TymeslotWeb.Gettext, locale, fn ->
      Gettext.dgettext(TymeslotWeb.Gettext, domain, msgid, bindings)
    end)
  end

  defp assert_shows(html, text) do
    escaped = text |> HTML.html_escape() |> HTML.safe_to_string()
    assert html =~ escaped
  end

  defp verify_path(email) do
    case Regex.run(~r{/verify-booking/[^\s"'<>]+}, email.text_body) do
      [path] -> path
      nil -> flunk("no verification link in the email's text body:\n#{email.text_body}")
    end
  end

  # Runs the booking queues until a pass runs nothing, since one job enqueues
  # the next.
  defp drain do
    ran =
      Enum.reduce(@queues, 0, fn queue, acc ->
        %{success: success, failure: failure} =
          Oban.drain_queue(queue: queue, with_recursion: true)

        assert failure == 0, "a #{queue} job failed"
        acc + success
      end)

    if ran > 0, do: drain()
  end

  defp email_to(emails, address) do
    case Enum.find(emails, fn email -> Enum.any?(email.to, &match?({_, ^address}, &1)) end) do
      nil -> flunk("no email to #{address}; received: #{inspect(Enum.map(emails, & &1.to))}")
      email -> email
    end
  end

  defp drain_mailbox(acc \\ []) do
    receive do
      {:email, email} -> drain_mailbox([email | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
