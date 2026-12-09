defmodule TymeslotWeb.E2E.FolioBookingTest do
  @moduledoc """
  A booking through Folio, the continuous page (`journey: :custom` on
  `Navigators.Continuous`), in a real browser, from the overview to the
  confirmation: choosing a way to work opens the calendar below it, picking a
  day and then a time opens the details below that with no Next, and the
  submit replaces everything under the masthead with the confirmation. The
  journey ends in the database, at the day and time the visitor clicked.

  The LiveView suites walk Folio through `BookingDriver`; this is the one
  place its moments open one below the other in a browser, through its own
  JavaScript (the reveal on a day's click, the focus moves) and its own
  stylesheet.
  """
  use TymeslotWeb.BrowserCase, async: false

  alias Ecto.Changeset
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  alias TymeslotWeb.ThemeTestMatrix

  @moduletag :e2e
  @moduletag :themes
  @moduletag sync: :browser

  @email "folio-booker@example.com"
  @type_name "Folio Portfolio Review"

  test "a visitor books through Folio's continuous page", %{conn: conn} do
    {profile, slug} = create_folio_host()

    conn =
      conn
      |> resize_window(1280, 900)
      |> visit("/#{profile.username}")
      |> wait_for_live()
      |> assert_has(".journey--continuous")
      |> assert_has("#offer-step[data-moment-state='current']")

    # Nothing below the ways to work until one is chosen.
    refute_attached(conn, "#when-step")

    # Choosing the type opens the calendar below, with the type in the
    # masthead's summary bar.
    conn =
      conn
      |> click("[data-fact='meeting_type'][data-value='#{slug}']")
      |> assert_has("#when-step[data-moment-state='current']")
      |> assert_has("[data-testid='folio-summary-bar']", text: @type_name)

    {date, time, label} = pick_slot(conn)

    # The details open below on their own, naming the time the visitor
    # picked; Folio has no Next anywhere on the way.
    conn =
      conn
      |> assert_has("#you-step[data-moment-state='current']")
      |> assert_has("[data-testid='folio-you-when']", text: label)
      |> assert_has("#folio-details [data-testid='booking-form']")

    refute_attached(conn, "[data-testid='next-step']")

    conn
    |> fill_field("input[name='booking[name]']", "Folio Booker")
    |> fill_field("input[name='booking[email]']", @email)
    |> click("[data-testid='submit-booking']")
    |> assert_has("[data-testid='folio-confirmation'] [data-testid='confirmation-heading']")
    |> assert_has("[data-testid='chosen-meeting-type']", text: @type_name)
    |> refute_attached("#when-step")

    assert_booked_at(date, time)
  end

  # ── Setup ──────────────────────────────────────────────────────────────

  # A host on Folio with a connected calendar and one 30-minute type of its
  # own beside the seeded ones. Returns the profile and the type's slug.
  defp create_folio_host do
    user = create_onboarded_user()
    insert(:calendar_integration, user_id: user.id, user: user)

    {:ok, meeting_type} =
      MeetingTypes.create_meeting_type(%{
        user_id: user.id,
        name: @type_name,
        duration_minutes: 30,
        is_active: true
      })

    profile =
      user.id
      |> Profiles.get_profile()
      |> Changeset.change(booking_theme: folio_id())
      |> Repo.update!()

    {profile, MeetingTypes.effective_slug(meeting_type)}
  end

  defp folio_id do
    %{id: id} = Enum.find(ThemeTestMatrix.all(), &(&1.key == :folio))
    id
  end

  # ── Steps ──────────────────────────────────────────────────────────────

  # Picks the first free day and waits for it to be the chosen one, so the
  # times read next are that day's and not the landing day's, then clicks
  # its first time. Returns the day, the time the button sends, and the time
  # as the button shows it.
  defp pick_slot(conn) do
    day_selector = "#when-step [data-fact='date']:not([disabled])"
    [date | _rest] = conn |> assert_has(day_selector) |> attrs(day_selector, "data-value")

    conn
    |> click("#when-step [data-fact='date'][data-value='#{date}']")
    |> assert_has("#when-step [data-fact='date'][data-value='#{date}'][aria-pressed='true']")
    |> assert_has("#when-step [data-fact='time']")

    [time | _rest] = attrs(conn, "#when-step [data-fact='time']", "data-value")
    [label | _rest] = texts(conn, "#when-step [data-fact='time']")
    click(conn, "#when-step [data-fact='time'][data-value='#{time}']")

    {date, time, label}
  end

  # The meeting starts at `date` and `time` in the booker's own timezone.
  defp assert_booked_at(date, time) do
    meeting = Repo.get_by!(MeetingSchema, attendee_email: @email)
    local = DateTime.shift_zone!(meeting.start_time, meeting.attendee_timezone)

    assert {Date.to_iso8601(DateTime.to_date(local)), Calendar.strftime(local, "%-I:%M %p")} ==
             {date, time}

    assert meeting.status == :confirmed
  end
end
