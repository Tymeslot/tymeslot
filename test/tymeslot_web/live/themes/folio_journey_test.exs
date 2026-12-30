defmodule TymeslotWeb.Live.Themes.FolioJourneyTest do
  @moduledoc """
  Folio's booking page as one continuous page (`Navigators.Continuous`):
  the masthead, then the meeting types, then the calendar once a type is
  chosen, then the details once a time is, with the summary bar of what is
  chosen; the confirmation below the masthead; a meeting type's own link
  showing that type alone.
  """
  use TymeslotWeb.LiveCase, async: true

  @moduletag :themes
  @moduletag :bookings
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.JourneyFixtureHelpers

  alias Tymeslot.BookingTestHelpers
  alias Tymeslot.CalendarMock
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes.LocationOption
  alias Tymeslot.Repo
  alias Tymeslot.Test.ClockHelpers
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.Themes.Shared.LocalizationHelpers

  @theme_id "4"

  @company %{
    "id" => "cf-company",
    "type" => "short_text",
    "label" => "Company",
    "required" => true,
    "position" => 0
  }

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()

    CalendarMock
    |> stub(:get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)
    |> stub(:get_booking_integration_info, fn _user_id -> {:error, :no_integration} end)

    :ok
  end

  # The path of the page's address after its last patch; the choices the
  # path cannot say ride in its query (`Shared.ChoicesInUrl`).
  defp patched_path(view), do: URI.parse(BookingTestHelpers.last_patched_url(view)).path

  defp ahead, do: Date.utc_today() |> Date.add(3) |> Date.to_iso8601()

  test "opens on the masthead and the meeting types, nothing below them yet", %{conn: conn} do
    %{profile: profile} = seed_organiser(@theme_id, "folio-open")
    {:ok, view, _html} = live(conn, "/#{profile.username}")

    assert has_element?(view, ".journey--continuous #masthead-step .folio-masthead--full")
    assert has_element?(view, "#offer-step [data-fact='meeting_type'][data-value='quick-chat']")
    refute has_element?(view, "#when-step")
    refute has_element?(view, "[data-testid='summary-bar']")
    refute has_element?(view, "[data-testid='next-step']")
  end

  test "a chosen type opens the calendar below and the summary bar above", %{conn: conn} do
    %{profile: profile} = seed_organiser(@theme_id, "folio-choose")
    {:ok, view, _html} = live(conn, "/#{profile.username}")

    BookingDriver.choose_meeting_type(view, "quick-chat")
    assert patched_path(view) == "/#{profile.username}/quick-chat"

    assert has_element?(view, "#offer-step[data-moment-state='done']")
    assert has_element?(view, "#when-step [data-fact='date']")
    assert has_element?(view, "#when-step h2", "When suits you?")

    # The stylesheet marks the chosen type by this attribute.
    assert has_element?(
             view,
             "#offer-step [data-fact='meeting_type'][data-value='quick-chat'][aria-current='true']"
           )

    assert has_element?(
             view,
             "#masthead-step [data-testid='summary-bar-meeting-type']",
             "Quick Chat"
           )

    refute has_element?(view, "#you-step")
  end

  @tag :capture_log
  test "a picked time opens the details, and the booking ends below the masthead",
       %{conn: conn} do
    %{user: user, profile: profile} = seed_organiser(@theme_id, "folio-book")
    {:ok, view, _html} = live(conn, "/#{profile.username}")

    BookingDriver.choose_meeting_type(view, "quick-chat")
    assert patched_path(view) == "/#{profile.username}/quick-chat"
    {day, _time} = BookingDriver.pick_first_slot(view, on: ahead())
    assert patched_path(view) == "/#{profile.username}/quick-chat/book"

    assert has_element?(view, "#you-step form[data-fact='attendee']")
    assert has_element?(view, "#you-step h2", "A little about you")
    assert has_element?(view, "[data-testid='summary-bar-slot']")

    BookingDriver.submit(view, %{name: "Mia Laurent", email: "mia@example.com"})
    await(view, "[data-testid='confirmation-heading']")

    date = Date.from_iso8601!(day)
    weekday = date |> Date.day_of_week() |> LocalizationHelpers.mid_sentence_weekday()

    assert has_element?(
             view,
             "[data-testid='confirmation-heading']",
             "See you on #{weekday} #{LocalizationHelpers.format_date(date)}, Mia"
           )

    assert has_element?(view, "[data-testid='schedule-another']", "Book another session")

    # The row stacks in markup order on a phone: the primary action first.
    assert has_element?(
             view,
             "[data-testid='folio-confirmation'] .folio-actions--in-order [data-testid='schedule-another']"
           )

    assert has_element?(view, ".folio-masthead--full")
    refute has_element?(view, "#offer-step")

    meeting =
      Repo.get_by!(MeetingSchema, organizer_user_id: user.id, attendee_email: "mia@example.com")

    assert Date.to_iso8601(DateTime.to_date(meeting.start_time)) == day
  end

  describe "another day picked while the details are open" do
    test "keeps what was typed, makes a fresh token, and leaves the focus on the calendar",
         %{conn: conn} do
      %{profile: profile} = seed_organiser(@theme_id, "folio-new-day")
      {:ok, view, _html} = live(conn, "/#{profile.username}/quick-chat")

      BookingDriver.pick_first_slot(view, on: ahead())
      assert live_assigns(view).journey_focus == :you

      BookingDriver.fill_attendee(view, %{
        name: "Mia Laurent",
        email: "mia@example.com",
        message: "About the spring issue"
      })

      first_token = live_assigns(view).submission_token

      BookingDriver.pick_date(view, another_free_date(view, live_assigns(view).selected_date))

      refute has_element?(view, "#you-step")
      assert has_element?(view, "#when-step[data-moment-state='current']")
      assert live_assigns(view).journey_focus != :when
      refute has_element?(view, "#when-heading-current[phx-mounted]")

      BookingDriver.pick_time(view, await_first_time(view))

      assert has_element?(view, "#you-step input[name='booking[name]'][value='Mia Laurent']")
      assert has_element?(view, "#you-step input[name='booking[email]'][value='mia@example.com']")

      assert has_element?(
               view,
               "#you-step textarea[name='booking[message]']",
               "About the spring issue"
             )

      assert has_element?(view, "#you-heading-current[phx-mounted]")

      second_token = live_assigns(view).submission_token
      assert byte_size(second_token) > 0
      assert second_token != first_token
    end

    @tag :capture_log
    test "a booking made and another started opens an empty form", %{conn: conn} do
      %{profile: profile} = seed_organiser(@theme_id, "folio-new-day-again")
      {:ok, view, _html} = live(conn, "/#{profile.username}/quick-chat")

      BookingDriver.pick_first_slot(view, on: ahead())
      BookingDriver.submit(view, %{name: "Mia Laurent", email: "mia@example.com"})
      await(view, "[data-testid='confirmation-heading']")

      BookingDriver.restart(view)
      BookingDriver.pick_first_slot(view, on: ahead())

      assert has_element?(view, "#you-step form[data-fact='attendee']")
      refute has_element?(view, "#you-step input[value='Mia Laurent']")
      refute has_element?(view, "#you-step input[value='mia@example.com']")
    end
  end

  @tag :capture_log
  test "asks the meeting type's questions in the details before the form", %{conn: conn} do
    %{user: user, profile: profile} =
      seed_organiser(@theme_id, "folio-questions",
        types: [[name: "Quick Chat", duration_minutes: 30, custom_fields: [@company]]]
      )

    {:ok, view, _html} = live(conn, "/#{profile.username}")
    BookingDriver.choose_meeting_type(view, "quick-chat")
    BookingDriver.pick_first_slot(view, on: ahead())

    assert has_element?(view, "#you-step [data-fact='answer'][data-question='cf-company']")
    refute has_element?(view, "form[data-fact='attendee']")

    BookingDriver.answer(view, "cf-company", "Acme")
    BookingDriver.continue(view)

    assert has_element?(view, "#you-step form[data-fact='attendee']")

    BookingDriver.submit(view, %{name: "Mia Laurent", email: "mia-questions@example.com"})
    await(view, "[data-testid='confirmation-heading']")

    meeting =
      Repo.get_by!(MeetingSchema,
        organizer_user_id: user.id,
        attendee_email: "mia-questions@example.com"
      )

    assert meeting.custom_field_answers == %{"cf-company" => "Acme"}
  end

  describe "focus when the questions close" do
    @role %{
      "id" => "cf-role",
      "type" => "short_text",
      "label" => "Role",
      "required" => true,
      "position" => 1
    }

    defp open_questions(conn, slug, fields) do
      %{profile: profile} =
        seed_organiser(@theme_id, slug,
          types: [[name: "Quick Chat", duration_minutes: 30, custom_fields: fields]]
        )

      {:ok, view, _html} = live(conn, "/#{profile.username}")
      BookingDriver.choose_meeting_type(view, "quick-chat")
      BookingDriver.pick_first_slot(view, on: ahead())
      view
    end

    test "the details take the focus after the last Continue, not before", %{conn: conn} do
      view = open_questions(conn, "folio-focus-last", [@company])

      refute has_element?(view, "#folio-details")
      refute has_element?(view, "#folio-question-0[phx-mounted]")

      BookingDriver.answer(view, "cf-company", "Acme")
      BookingDriver.continue(view)

      assert has_element?(view, "#you-step #folio-details[phx-mounted*='focus']")
    end

    test "Back to the first question focuses its label, a fresh mount does not", %{conn: conn} do
      view = open_questions(conn, "folio-focus-back", [@company, @role])

      assert has_element?(view, "#folio-question-0")
      refute has_element?(view, "#folio-question-0[phx-mounted]")

      BookingDriver.answer(view, "cf-company", "Acme")
      BookingDriver.continue(view)

      assert has_element?(view, "#folio-question-1")
      refute has_element?(view, "#folio-question-1[phx-mounted]")

      # Every question moves on with Continue, not Next.
      assert has_element?(view, "#you-step [data-intent='continue']", "Continue")
      refute has_element?(view, "#you-step [data-intent='continue']", "Next")

      BookingDriver.back(view)

      assert has_element?(view, "#folio-question-0[phx-mounted*='focus']")
    end

    test "a deep link to the details does not move the focus", %{conn: conn} do
      %{profile: profile} = seed_organiser(@theme_id, "folio-focus-deep")

      {:ok, view, _html} =
        live(
          conn,
          "/#{profile.username}/quick-chat/book?date=#{ahead()}&time=10:00%20AM&timezone=Etc%2FUTC"
        )

      assert has_element?(view, "#folio-details")
      refute has_element?(view, "#folio-details[phx-mounted]")
    end
  end

  test "a meeting type's own link shows that type alone, with the calendar open",
       %{conn: conn} do
    %{profile: profile} =
      seed_organiser(@theme_id, "folio-link",
        types: [
          [name: "Quick Chat", duration_minutes: 30],
          [name: "Long Talk", duration_minutes: 60]
        ]
      )

    {:ok, view, _html} = live(conn, "/#{profile.username}/long-talk")

    assert has_element?(view, "#offer-step .folio-meeting--chosen", "Long Talk")
    refute has_element?(view, "[data-fact='meeting_type']")
    assert has_element?(view, "#when-step [data-fact='date']")
  end

  describe "a meeting type offering several lengths" do
    setup do
      seed_organiser(@theme_id, "folio-lengths-#{System.unique_integer([:positive])}",
        types: [[name: "Quick Chat", duration_minutes: 30, extra_lengths_minutes: [60, 15]]]
      )
    end

    test "its entry names the span, and choosing it opens the lengths before the calendar",
         %{conn: conn, profile: profile} do
      {:ok, view, _html} = live(conn, "/#{profile.username}")

      assert has_element?(
               view,
               "#offer-step [data-value='quick-chat'] .folio-meeting__duration",
               "15–60 min"
             )

      BookingDriver.choose_meeting_type(view, "quick-chat")

      assert has_element?(view, "#length-step[data-moment-state='current'] h2")
      assert BookingDriver.lengths(view) == ["15", "30", "60"]
      refute has_element?(view, "#when-step")

      BookingDriver.choose_length(view, 60)

      assert has_element?(view, "#length-step[data-moment-state='done']")
      assert has_element?(view, "#when-step [data-fact='date']")
      assert live_assigns(view).duration_minutes == 60
    end

    test "another length after a time is picked takes the time away", %{
      conn: conn,
      profile: profile
    } do
      {:ok, view, _html} = live(conn, "/#{profile.username}")
      BookingDriver.choose_meeting_type(view, "quick-chat")
      BookingDriver.choose_length(view, 15)
      BookingDriver.pick_first_slot(view, on: ahead())
      assert has_element?(view, "#you-step")

      BookingDriver.choose_length(view, 60)

      assert live_assigns(view).selected_time == nil
      refute has_element?(view, "#you-step")
      assert has_element?(view, "[data-fact='length'][data-value='60'][aria-current='true']")
    end
  end

  test "each entry names its length, where it is held and its price", %{conn: conn} do
    %{user: user, profile: profile} =
      seed_organiser(@theme_id, "folio-facts",
        types: [
          [
            name: "Strategy Session",
            duration_minutes: 60,
            payment_required: true,
            price_cents: 12_000,
            locations: [
              %LocationOption{id: "office", kind: :in_person, label: "My studio", position: 0}
            ]
          ]
        ]
      )

    # A paid type is offered, and so priced, only while the organiser can
    # take payments (`Tymeslot.MeetingTypes.PaymentAccess`).
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    insert(:connect_account, user: user, default_currency: "chf", charges_enabled: true)
    {:ok, view, _html} = live(conn, "/#{profile.username}")

    entry = "#offer-step [data-fact='meeting_type'][data-value='strategy-session']"
    assert has_element?(view, "#{entry} .folio-meeting__duration")
    assert has_element?(view, "#{entry} [data-testid='folio-meeting-location']", "My studio")
    assert has_element?(view, "#{entry} .folio-meeting__price", "CHF 120.00")
  end

  test "the bar carries the organiser, and the masthead links down to the offers",
       %{conn: conn} do
    %{profile: profile} = seed_organiser(@theme_id, "folio-person")
    {:ok, view, _html} = live(conn, "/#{profile.username}")

    # A short (or no) bio leaves the ways to work in view: no link.
    refute has_element?(view, "[data-testid='folio-jump-to-offer']")

    BookingDriver.choose_meeting_type(view, "quick-chat")

    assert has_element?(view, "[data-testid='folio-summary-bar'] .folio-summary-bar__portrait")
    assert has_element?(view, "[data-testid='folio-summary-bar'] [data-testid='summary-bar']")
    refute has_element?(view, "[data-testid='folio-jump-to-offer']")
    refute has_element?(view, "#when-step", "Duration:")
  end

  test "a long bio gets a link down to the offers, between the headline and the bio",
       %{conn: conn} do
    bio = String.duplicate("Clear, kind feedback is a skill anyone can learn. ", 8)

    %{profile: profile} =
      seed_organiser(@theme_id, "folio-long-bio",
        profile: [headline: "Coach for managers", bio: bio]
      )

    {:ok, view, _html} = live(conn, "/#{profile.username}")

    assert has_element?(
             view,
             "#masthead-step .folio-identity .folio-identity__after a[href='#offer-step'][data-testid='folio-jump-to-offer']"
           )

    # It sits above the bio, so the first screen holds it.
    html = view |> element("#masthead-step .folio-identity") |> render()
    {link_at, _length} = :binary.match(html, "folio-jump-to-offer")
    {bio_at, _length} = :binary.match(html, "profile-bio")
    assert link_at < bio_at

    BookingDriver.choose_meeting_type(view, "quick-chat")
    refute has_element?(view, "[data-testid='folio-jump-to-offer']")
  end

  @tag :capture_log
  test "a paid type's price is in the actions row, before the submit it describes",
       %{conn: conn} do
    %{user: user, profile: profile} =
      seed_organiser(@theme_id, "folio-paid-actions",
        types: [
          [
            name: "Strategy Session",
            duration_minutes: 60,
            payment_required: true,
            price_cents: 12_000
          ]
        ]
      )

    # A paid type is offered, and so priced, only while the organiser can
    # take payments (`Tymeslot.MeetingTypes.PaymentAccess`).
    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    insert(:connect_account, user: user, default_currency: "chf", charges_enabled: true)
    {:ok, view, _html} = live(conn, "/#{profile.username}")
    BookingDriver.choose_meeting_type(view, "strategy-session")
    BookingDriver.pick_first_slot(view, on: ahead())

    assert has_element?(
             view,
             "#you-step .folio-actions > #submit-price-amount[data-testid='submit-price']",
             "CHF 120.00"
           )

    assert has_element?(
             view,
             "#you-step .folio-actions > [data-testid='submit-booking'][aria-describedby='submit-price-amount']"
           )
  end

  describe "a month with no free day" do
    @empty "#when-step [data-testid='folio-month-empty']"
    @later "#when-step [data-intent='later']"

    # The calendar reads two busy events: all of today, so the first free day
    # is tomorrow whatever the time of day (and a month-end evening lands in
    # the next month), and all of the month after that day's, which is the
    # empty month under test. Returns that month's first day.
    defp block_next_month do
      today = Date.utc_today()
      first = today |> Date.add(1) |> Date.beginning_of_month() |> Date.shift(month: 1)

      stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
        {:ok,
         [
           busy("busy-today", today, Date.add(today, 1)),
           busy("busy-next-month", first, Date.shift(first, month: 1))
         ]}
      end)

      first
    end

    defp busy(uid, from, until) do
      %{
        uid: uid,
        start_time: DateTime.new!(from, ~T[00:00:00], "Etc/UTC"),
        end_time: DateTime.new!(until, ~T[00:00:00], "Etc/UTC"),
        status: :confirmed,
        transparency: "opaque",
        summary: "Busy"
      }
    end

    defp page_later(view) do
      view |> element(@later) |> render_click()
      await_availability(view)
    end

    defp page_to_window_end(view) do
      if has_element?(view, @later <> ":not([disabled])") do
        page_later(view)
        page_to_window_end(view)
      end
    end

    test "says there are no free times only at the end of the booking window",
         %{conn: conn} do
      %{profile: profile} =
        seed_organiser(@theme_id, "folio-window", days: [], advance_booking_days: 45)

      {:ok, view, _html} = live(conn, "/#{profile.username}/quick-chat")
      await_availability(view)

      page_to_window_end(view)
      assert has_element?(view, @later <> "[disabled]")
      assert has_element?(view, @empty, "I have no free times at the moment.")
      refute has_element?(view, "[data-testid='folio-next-free-day']")
    end

    test "a link to an empty month with a later month free is not told there is nothing",
         %{conn: conn} do
      first = block_next_month()

      %{profile: profile} =
        seed_organiser(@theme_id, "folio-link-empty", advance_booking_days: 90)

      linked = Date.add(first, 9)

      {:ok, view, _html} = live(conn, "/#{profile.username}/quick-chat?date=#{linked}")
      await_availability(view)

      assert has_element?(view, @empty, "I'm fully booked this month.")
      refute has_element?(view, @empty, "I have no free times at the moment.")
      refute has_element?(view, "[data-testid='folio-next-free-day']")
    end

    test "a booked last month is not called having no free times while an earlier one has some",
         %{conn: conn} do
      ClockHelpers.freeze_clock(~U[2026-12-22 10:00:00Z])

      stub(CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
        {:ok, [busy("busy-january", ~D[2027-01-01], ~D[2027-02-01])]}
      end)

      %{profile: profile} =
        seed_organiser(@theme_id, "folio-earlier-free", advance_booking_days: 14)

      {:ok, view, _html} = live(conn, "/#{profile.username}/quick-chat?date=2026-12-23")
      await_availability(view)
      assert has_element?(view, "#when-step [data-fact='date'][data-value='2026-12-28']")

      page_later(view)

      assert has_element?(view, @later <> "[disabled]")
      assert has_element?(view, @empty, "I'm fully booked this month.")
    end

    test "the button to the next free day selects it and lists its times", %{conn: conn} do
      block_next_month()
      %{profile: profile} = seed_organiser(@theme_id, "folio-next-day", advance_booking_days: 90)
      {:ok, view, _html} = live(conn, "/#{profile.username}/quick-chat")
      await_availability(view)

      %{selected_date: landing_day} = live_assigns(view)
      assert landing_day =~ ~r/^\d{4}-\d{2}-\d{2}$/

      page_later(view)
      assert has_element?(view, @empty, "I'm fully booked this month.")
      assert live_assigns(view).selected_date == nil

      view |> element("[data-testid='folio-next-free-day']") |> render_click()
      await_availability(view)
      await(view, "#when-step [data-fact='time']")

      assert live_assigns(view).selected_date == landing_day

      assert has_element?(
               view,
               "#when-step [data-fact='date'][data-value='#{landing_day}'][aria-pressed='true']"
             )

      refute has_element?(view, @empty)
    end
  end

  test "says so in its own words when there are no meeting types", %{conn: conn} do
    %{profile: profile} = seed_organiser(@theme_id, "folio-none", types: [])
    {:ok, view, _html} = live(conn, "/#{profile.username}")

    assert has_element?(
             view,
             "#offer-step .folio-empty",
             "I'm not taking new bookings at the moment."
           )

    refute has_element?(view, "#offer-step", "No meeting types available")
  end
end
