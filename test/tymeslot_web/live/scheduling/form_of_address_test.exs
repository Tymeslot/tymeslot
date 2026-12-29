defmodule TymeslotWeb.Live.Scheduling.FormOfAddressTest do
  @moduledoc """
  The booking page addresses its guest in the form the host chose, German *Sie*
  or *du*, from the first render to the confirmation, while the language stays
  German everywhere it is named: the markup, the stored booking.

  The pages a guest opens from a link are covered beside their own tests; the
  form's rules by `Tymeslot.AddressFormTest` and
  `Tymeslot.Profiles.GuestAddressTest`.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :i18n
  @moduletag :scheduling

  import Mox
  import Tymeslot.AddressFormTestHelpers
  import Tymeslot.AuthTestHelpers, only: [log_in_user: 2]
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.AddressForm
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.ThemeTestMatrix

  @attendee %{name: "Jana", email: "jana@example.com"}

  # The scheduling layout's line for a browser without JavaScript, which every
  # theme's first render carries and no later one does.
  @noscript_du "Bitte aktiviere es, um fortzufahren."
  @noscript_sie "Bitte aktivieren Sie es, um fortzufahren."

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()
    with_scoped_config(:tymeslot, :captcha, booking_enabled: false)

    seed_booking_account(
      "1",
      "address-host-#{System.unique_integer([:positive])}",
      "America/New_York"
    )
  end

  defp choose(profile, form),
    do: profile |> Changeset.change(guest_address_form: form) |> Repo.update!()

  defp german(profile), do: "/#{profile.username}?locale=de&timezone=#{profile.timezone}"

  describe "a guest books on an informal German page" do
    setup %{profile: profile}, do: %{profile: choose(profile, "informal")}

    @tag :capture_log
    test "from the overview to the confirmation", %{conn: conn, user: user, profile: profile} do
      {:ok, view, _html} = live(conn, german(profile))
      assert has_element?(view, "[data-locale='de']")

      view
      |> render()
      |> assert_addressed("Wähle eine Option, um zu beginnen.", "Wählen Sie")

      BookingDriver.book(view, until: :attendee)
      assert_addressed(render(view), "Bitte gib deine Daten ein", "Ihre Daten")

      view
      |> BookingDriver.submit(%{name: "", email: ""})
      |> assert_addressed("Bitte korrigiere die untenstehenden Fehler.", "korrigieren Sie")

      BookingDriver.submit(view, @attendee)

      view
      |> BookingDriver.await_confirmation()
      |> assert_addressed("Jana, dein Termin", "Ihr Termin")

      assert has_element?(view, "[data-locale='de']")
      assert [meeting] = Repo.all_by(MeetingSchema, organizer_user_id: user.id)
      assert meeting.attendee_locale == "de"
    end

    @tag :capture_log
    test "and is told in it that the time was taken", %{conn: conn, profile: profile} do
      {:ok, view, _html} = live(conn, german(profile))
      BookingDriver.book(view, until: :attendee)

      stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, from, to ->
        {:ok, [TestMocks.mock_calendar_event(start_time: from, end_time: to)]}
      end)

      view
      |> BookingDriver.submit(@attendee)
      |> assert_addressed("Bitte wähle eine andere Zeit.", "Bitte wählen Sie eine andere Zeit.")
    end

    test "the same host's English page is unchanged", %{conn: conn, profile: profile} do
      {:ok, view, _html} = live(conn, "/#{profile.username}?locale=en")

      html = render(view)
      assert html =~ "Pick an option to get started."
      refute html =~ "Wähle"
    end

    test "switching language on the page keeps the form", %{conn: conn, profile: profile} do
      {:ok, view, _html} = live(conn, "/#{profile.username}?locale=en")
      view |> element("button[phx-click='toggle_language_dropdown']") |> render_click()

      {:ok, conn} =
        view
        |> element("button[phx-click='change_locale'][phx-value-locale='de']")
        |> render_click()
        |> follow_redirect(conn)

      {:ok, german, _html} = live(conn)

      german
      |> render()
      |> assert_addressed("Wähle eine Option, um zu beginnen.", "Wählen Sie")
    end
  end

  test "an unset host keeps Sie", %{conn: conn, profile: profile} do
    without_scoped_config(:tymeslot, :booking_address_form)

    {:ok, view, _html} = live(conn, german(profile))

    view |> render() |> assert_addressed("Wählen Sie eine Option, um zu beginnen.", "Wähle eine")
  end

  test "the instance default applies to a host who never chose", %{conn: conn, profile: profile} do
    with_scoped_config(:tymeslot, :booking_address_form, "informal")

    {:ok, view, _html} = live(conn, german(profile))
    view |> render() |> assert_addressed("Wähle eine Option, um zu beginnen.", "Wählen Sie")

    choose(profile, "usual")

    {:ok, chosen, _html} = live(conn, german(profile))
    chosen |> render() |> assert_addressed("Wählen Sie eine Option", "Wähle eine Option")
  end

  for theme <- ThemeTestMatrix.registered() do
    test "#{theme.slug}: the first render is already in the host's form", %{
      conn: conn,
      profile: profile
    } do
      profile
      |> Changeset.change(booking_theme: unquote(theme.id))
      |> Repo.update!()
      |> choose("informal")

      html = conn |> get(german(profile)) |> html_response(200)

      assert_addressed(html, @noscript_du, @noscript_sie)
      assert html =~ ~s(<html lang="de")
    end
  end

  # Every language with a second form, as `{language, that form, the step of the
  # page to read, what it says there, what the usual form says}`. The step is
  # the guest's details, for the name field's label, except in Polish, whose
  # label addresses nobody.
  @languages [
    {"cs", "informal", :attendee, "Tvoje jméno", "Vaše jméno"},
    {"de", "informal", :attendee, "Dein Name", "Ihr Name"},
    {"es", "formal", :attendee, "Su nombre", "Tu nombre"},
    {"fr", "informal", :attendee, "Ton nom", "Votre nom"},
    {"it", "formal", :attendee, "Il suo nome", "Il tuo nome"},
    {"nl", "formal", :attendee, "Uw naam", "Je naam"},
    {"pl", "formal", :overview, "Prosimy wybrać opcję", "Wybierz opcję"},
    {"uk", "informal", :attendee, "Твоє ім", "Ваше ім"}
  ]

  for {locale, form, step, second, usual} <- @languages do
    test "#{locale}: the page is in the #{form} form only when the host chose it", %{
      conn: conn,
      profile: profile
    } do
      path = "/#{profile.username}?locale=#{unquote(locale)}&timezone=#{profile.timezone}"

      for choice <- ["usual", "informal", "formal"] do
        choose(profile, choice)
        {:ok, view, _html} = live(conn, path)
        if unquote(step) == :attendee, do: BookingDriver.book(view, until: :attendee)

        if choice == unquote(form),
          do: assert_addressed(render(view), unquote(second), unquote(usual)),
          else: assert_addressed(render(view), unquote(usual), unquote(second))
      end
    end
  end

  test "every language with a second form is covered here" do
    configured = for {locale, form} <- AddressForm.alternatives(), do: {locale, to_string(form)}
    covered = for {locale, form, _step, _second, _usual} <- @languages, do: {locale, form}

    assert Enum.sort(configured) == Enum.sort(covered)
  end

  test "a meeting's own page follows the host", %{conn: conn, user: user, profile: profile} do
    choose(profile, "informal")
    meeting = insert(:meeting, organizer_user_id: user.id, attendee_locale: "de")
    path = "/#{profile.username}/meeting/#{meeting.uid}/cancel"

    conn
    |> get(path)
    |> html_response(200)
    |> assert_addressed("Bist du sicher, dass du diesen Termin", "Sind Sie sicher")

    {:ok, view, _html} = live(conn, path)

    view
    |> render()
    |> assert_addressed("Bist du sicher, dass du diesen Termin", "Sind Sie sicher")
  end

  test "a poll's page follows the host", %{conn: conn, user: user, profile: profile} do
    choose(profile, "informal")
    poll = insert(:poll, user: user)
    slot = insert(:poll_time_slot, poll: poll)
    voter = insert(:poll_participant, poll: poll)
    path = "/#{profile.username}/poll/#{poll.token}?locale=de"

    conn
    |> get(path)
    |> html_response(200)
    |> assert_addressed(@noscript_du, @noscript_sie)

    {:ok, view, _html} = live(conn, path <> "&p=#{voter.token}")

    view
    |> render()
    |> assert_addressed("Dies ist dein persönlicher Link.", "Ihr persönlicher Link")

    view
    |> form("form[data-testid='poll-vote-form']", %{"votes" => %{slot.id => "yes"}})
    |> render_submit()
    |> assert_addressed("Danke, deine Antworten zählen jetzt.", "Ihre Antworten")
  end

  test "a series' own page follows the host", %{conn: conn, user: user, profile: profile} do
    choose(profile, "informal")
    series = insert(:booking_series, organizer_user: user, attendee_locale: "de")
    start = DateTime.add(DateTime.utc_now(:second), 7, :day)

    insert(:meeting,
      organizer_user_id: user.id,
      attendee_locale: "de",
      series_id: series.id,
      series_position: 1,
      start_time: start,
      end_time: DateTime.add(start, 30, :minute)
    )

    {:ok, view, _html} = live(conn, "/#{profile.username}/series/#{series.uid}")
    view |> element("[data-testid='series-cancel-all']") |> render_click()

    view
    |> element("[data-testid='series-cancel-all-confirm']")
    |> render_click()
    |> assert_addressed("Deine verbleibenden Termine sind abgesagt.", "Ihre verbleibenden")
  end

  # The requests a test dispatches share one process, as a keep-alive
  # connection's do.
  test "a dashboard request after a booking request on one connection is formal", %{
    conn: conn,
    profile: profile
  } do
    with_scoped_config(:tymeslot, :booking_address_form, "informal")
    choose(profile, "informal")
    host = insert(:user, locale: "de", onboarding_completed_at: DateTime.utc_now(:second))
    insert(:profile, user: host)

    conn |> get(german(profile)) |> html_response(200)
    assert AddressForm.current() == :informal

    build_conn()
    |> init_test_session(%{})
    |> log_in_user(host)
    |> get("/dashboard")
    |> html_response(200)
    |> assert_addressed("Bitte aktivieren Sie es in Ihren", "in deinen")

    assert AddressForm.current() == nil
  end

  # A page with no host to follow speaks the instance's form, not that of the
  # host whose page the same process served before.
  test "a page of no host speaks the instance's form", %{conn: conn, profile: profile} do
    choose(profile, "informal")
    conn |> get(german(profile)) |> html_response(200)

    build_conn()
    |> put_req_header("accept-language", "de")
    |> get("/seat/not-a-token/cancel")
    |> html_response(404)
    |> assert_addressed("Bitte aktivieren Sie es in Ihren", "in deinen")
  end
end
