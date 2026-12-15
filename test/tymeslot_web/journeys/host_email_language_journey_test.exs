defmodule TymeslotWeb.HostEmailLanguageJourneyTest do
  @moduledoc """
  The language a host's own booking email arrives in: the one they chose on
  the Account page, else the one their browser asked for when they signed up
  or last visited.
  """

  use TymeslotWeb.ConnCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :i18n
  @moduletag :integration

  import Phoenix.LiveViewTest
  import Tymeslot.AuthTestHelpers, only: [log_in_user: 2]
  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]
  import Tymeslot.Factory

  alias Tymeslot.Auth
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.Repo
  alias Tymeslot.Workers.EmailWorker

  @german "Neuer Termin: "
  @english "New Appointment: "

  setup do
    with_scoped_config(:tymeslot, :email_service_module, EmailService)
  end

  test "someone who signs up in a German browser gets their booking email in German", %{
    conn: conn
  } do
    {:ok, view, _html} = conn |> browser("de-DE,de;q=0.9,en;q=0.5") |> live(~p"/auth/signup")

    view
    |> form("#signup-form", %{
      "user" => %{"email" => "klara@example.com", "password" => "ValidPassword123!"}
    })
    |> render_submit()

    user = Repo.get_by!(UserSchema, email: "klara@example.com")
    assert user.detected_locale == "de"
    # Still "Automatic": the dashboard goes on following the browser.
    assert user.locale == nil

    email = host_email_for_booking(user, days_ahead: 1)
    assert email.subject =~ @german
    # With no clock chosen either, times read as German ones do.
    refute email.html_body =~ ~r/\d (AM|PM)\b/
  end

  test "an account with no known language gets German email after one visit", %{conn: conn} do
    user = host()
    assert host_email_for_booking(user, days_ahead: 1).subject =~ @english

    visit(conn, user, "de")

    assert host_email_for_booking(user, days_ahead: 2).subject =~ @german
    assert Repo.reload!(user).locale == nil
  end

  test "the language chosen on the Account page beats the browser's", %{conn: conn} do
    user = host()
    {:ok, user} = Auth.update_user_locale(user, "en")

    visit(conn, user, "de")

    assert Repo.reload!(user).detected_locale == "de"
    assert host_email_for_booking(user, days_ahead: 1).subject =~ @english
  end

  test "Automatic still follows the browser, and the recorded language follows along", %{
    conn: conn
  } do
    user = host(detected_locale: "de")

    assert visit(conn, user, "fr") =~ ~s(lang="fr")
    assert Repo.reload!(user).detected_locale == "fr"
  end

  test "a language picked in the app beats the browser's, as it does on the dashboard", %{
    conn: conn
  } do
    user = host()

    page =
      conn
      |> log_in_user(user)
      |> browser("de")
      |> get(~p"/dashboard/account?locale=fr")
      |> html_response(200)

    assert page =~ ~s(lang="fr")
    assert %{detected_locale: "fr", locale: nil} = Repo.reload!(user)
  end

  test "a visit that names no language neither records the default nor forgets the last one", %{
    conn: conn
  } do
    unknown = host()
    known = host(detected_locale: "de")

    for user <- [unknown, known] do
      conn |> log_in_user(user) |> get(~p"/dashboard/account") |> html_response(200)
    end

    assert Repo.reload!(unknown).detected_locale == nil
    assert Repo.reload!(known).detected_locale == "de"
  end

  defp host(attrs \\ []) do
    user = insert(:user, [onboarding_completed_at: DateTime.utc_now(:second)] ++ attrs)
    insert(:profile, user: user)
    user
  end

  defp browser(conn, accept_language),
    do: put_req_header(conn, "accept-language", accept_language)

  defp visit(conn, user, accept_language) do
    conn
    |> log_in_user(user)
    |> browser(accept_language)
    |> get(~p"/dashboard/account")
    |> html_response(200)
  end

  # Books a meeting with an English-speaking guest, sends its confirmations
  # and returns the host's. A host cannot hold two meetings at one time, so
  # each booking in a test takes its own day.
  defp host_email_for_booking(user, days_ahead: days) do
    start_time = Date.utc_today() |> Date.add(days) |> DateTime.new!(~T[14:00:00])

    meeting =
      insert(:meeting,
        start_time: start_time,
        end_time: DateTime.add(start_time, 60, :minute),
        organizer_user_id: user.id,
        organizer_email: user.email,
        attendee_locale: "en"
      )

    assert :ok =
             perform_job(EmailWorker, %{
               "action" => "send_confirmation_emails",
               "meeting_id" => meeting.id
             })

    host_address = user.email
    assert_received {:email, %{to: [{_name, ^host_address}]} = email}
    email
  end
end
