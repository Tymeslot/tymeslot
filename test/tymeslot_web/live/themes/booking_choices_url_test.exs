defmodule TymeslotWeb.Live.Themes.BookingChoicesUrlTest do
  @moduledoc """
  A booking page keeps its URL in step with the visitor's choices
  (`ChoicesInUrl`), so a socket that reconnects, which mounts the LiveView
  again from the URL in the address bar, lands where the visitor was: the
  same moment, with the same meeting type, length, day and time. Run on the
  classic themes, whose paged journey carries the moment on screen as
  `step`, and on Fixture Scroll (`"96"`), a page that moves on by itself.
  """
  use TymeslotWeb.LiveCase, async: true

  @moduletag :bookings
  @moduletag :themes
  @moduletag :integration

  import Mox
  import Tymeslot.Factory, only: [insert: 2]
  import Tymeslot.JourneyFixtureHelpers
  import Tymeslot.PackageTestHelpers, only: [at: 1, package_type: 2, plan!: 2]

  alias Ecto.Changeset
  alias Tymeslot.BookingTestHelpers
  alias Tymeslot.CalendarMock
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Repo
  alias Tymeslot.TestHelpers.Eventually
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.Themes.Shared.Journey.Navigators.Reveal
  alias TymeslotWeb.Themes.Shared.Journey.Progress

  @attendee %{name: "Ada Lovelace", email: "ada@example.com"}
  @question %{
    "id" => "cf-goal",
    "type" => "short_text",
    "label" => "What would you like to make?",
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

  defp query(url), do: url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

  # A reconnect: a fresh LiveView mounted from the URL in the address bar. A
  # type the overview does not offer sends the visitor on to its own page.
  defp remount(url) do
    case live(build_conn(), url) do
      {:ok, view, _html} -> view
      {:error, {:redirect, %{to: to}}} -> remount(to)
    end
  end

  defp a_few_days_ahead, do: Date.utc_today() |> Date.add(3) |> Date.to_iso8601()

  for {theme, theme_id} <- [quill: "1", rhythm: "2"] do
    describe "#{theme}, a paged journey" do
      @tag :capture_log
      test "a remount lands on the details with the type, length, day and time chosen",
           %{conn: conn} do
        %{profile: profile, user: user} =
          seed_organiser(unquote(theme_id), "url-paged-#{unquote(theme)}",
            types: [[name: "Quick Chat", duration_minutes: 30, extra_lengths_minutes: [60, 15]]]
          )

        {:ok, view, _html} = live(conn, ~p"/#{profile.username}")
        BookingDriver.choose_meeting_type(view, "quick-chat")
        BookingDriver.choose_length(view, 15)
        BookingDriver.continue(view)
        {day, time} = BookingDriver.pick_first_slot(view, on: a_few_days_ahead())
        BookingDriver.continue(view)
        assert live_assigns(view).current_state == :booking

        url = BookingTestHelpers.last_patched_url(view)
        assert URI.parse(url).path == "/#{profile.username}"

        assert %{
                 "duration" => "quick-chat",
                 "minutes" => "15",
                 "date" => ^day,
                 "time" => ^time,
                 "step" => "booking"
               } = query(url)

        view = remount(url)
        assigns = live_assigns(view)

        assert assigns.current_state == :booking
        assert assigns.selected_duration == "quick-chat"
        assert assigns.chosen_length_minutes == 15
        assert {assigns.selected_date, assigns.selected_time} == {day, time}
        # The route is still the one the visit started on.
        assert assigns.entered_via_overview

        BookingDriver.submit(view, @attendee)
        meeting = Repo.get_by!(MeetingSchema, organizer_user_id: user.id)
        assert meeting.duration == 15
      end

      # A patch runs `handle_params/3` again; the page's own must not enter
      # the moment again, which would issue a fresh submission token and
      # start the details over.
      test "the page's own patch leaves the moment on screen as it is", %{conn: conn} do
        %{profile: profile} = seed_organiser(unquote(theme_id), "url-own-#{unquote(theme)}")
        {:ok, view, _html} = live(conn, ~p"/#{profile.username}")
        BookingDriver.book(view, meeting_type: "quick-chat", until: :attendee)
        token = live_assigns(view).submission_token
        assert token not in [nil, ""]

        send(view.pid, {:step_event, :booking, :change_timezone, "America/New_York"})
        Eventually.eventually(fn -> live_assigns(view).user_timezone == "America/New_York" end)

        BookingTestHelpers.await_patched_url(
          view,
          &(query(&1)["visitor_timezone"] == "America/New_York")
        )

        assert live_assigns(view).current_state == :booking
        assert live_assigns(view).submission_token == token
      end

      test "a booking made leaves no choice in the URL", %{conn: conn} do
        %{profile: profile} = seed_organiser(unquote(theme_id), "url-booked-#{unquote(theme)}")
        {:ok, view, _html} = live(conn, ~p"/#{profile.username}")
        BookingDriver.book(view, meeting_type: "quick-chat", until: :attendee)
        assert query(BookingTestHelpers.last_patched_url(view))["step"] == "booking"

        BookingDriver.submit(view, @attendee)
        assert live_assigns(view).current_state == :confirmation

        url = BookingTestHelpers.last_patched_url(view)
        assert URI.parse(url).path == "/#{profile.username}"
        assert URI.parse(url).query in [nil, ""]
      end
    end
  end

  describe "a meeting type's own link" do
    # A direct link never shows the organiser's other types, so a URL naming
    # the overview resumes no further back than the calendar.
    test "never resumes on the overview", %{conn: conn} do
      %{profile: profile} = seed_organiser("1", "url-direct")
      {:ok, view, _html} = live(conn, "/#{profile.username}/quick-chat?step=overview")

      assigns = live_assigns(view)
      assert assigns.current_state == :schedule
      refute assigns.entered_via_overview
    end
  end

  describe "a page reached with a doubled slash" do
    # The router reads `//username` as `/username`, but navigation refuses
    # a path starting `//` (a protocol-relative URL), so the page's patch
    # must name its route, not the address bar's spelling of it.
    test "patches to the overview's own path", %{conn: conn} do
      %{profile: profile} = seed_organiser("1", "url-doubled")
      {:ok, view, _html} = live(conn, "http://www.example.com//#{profile.username}")

      BookingDriver.choose_meeting_type(view, "quick-chat")

      url = BookingTestHelpers.last_patched_url(view)
      assert URI.parse(url).path == "/#{profile.username}"
      assert query(url)["duration"] == "quick-chat"
    end

    test "patches to a meeting type's own path", %{conn: conn} do
      %{profile: profile} = seed_organiser("1", "url-doubled-type")

      {:ok, view, _html} =
        live(conn, "http://www.example.com//#{profile.username}//quick-chat")

      BookingDriver.pick_first_slot(view)

      url = BookingTestHelpers.await_patched_url(view, &is_binary(query(&1)["time"]))
      assert URI.parse(url).path == "/#{profile.username}/quick-chat"
    end
  end

  describe "an embedded page" do
    test "keeps the embed's parameters and its own path in each patch", %{conn: conn} do
      %{profile: profile} = seed_organiser("1", "url-embed")

      profile
      |> Changeset.change(allowed_embed_domains: ["embedder.test"])
      |> Repo.update!()

      embed = %{
        "embed" => "1",
        "parent-origin" => "https://embedder.test",
        "theme" => "2",
        "layout" => "column"
      }

      {:ok, view, _html} = live(conn, "/#{profile.username}?#{URI.encode_query(embed)}")
      assert live_assigns(view).embedded

      BookingDriver.choose_meeting_type(view, "quick-chat")

      url = BookingTestHelpers.last_patched_url(view)
      assert URI.parse(url).path == "/#{profile.username}"
      assert Map.merge(query(url), embed) == query(url)
      assert query(url)["duration"] == "quick-chat"
    end
  end

  describe "a page that moves on by itself" do
    @theme_id "96"

    test "a remount lands on the details with the type, day and time chosen", %{conn: conn} do
      %{profile: profile} =
        seed_organiser(@theme_id, "url-scroll",
          types: [
            [name: "Quick Chat", duration_minutes: 30],
            [name: "Long Chat", duration_minutes: 60]
          ]
        )

      {:ok, view, _html} = live(conn, ~p"/#{profile.username}")
      BookingDriver.choose_meeting_type(view, "long-chat")
      {day, time} = BookingDriver.pick_first_slot(view, on: a_few_days_ahead())

      # Its address follows the facts: the path names the type, the query
      # the day and time, and that the visit came through the types.
      url = BookingTestHelpers.last_patched_url(view)
      assert URI.parse(url).path == "/#{profile.username}/long-chat/book"
      assert %{"date" => ^day, "time" => ^time, "via" => "overview"} = query(url)
      refute Map.has_key?(query(url), "step")

      view = remount(url)

      Eventually.eventually(
        fn -> first_value(view, "#you-step", "data-moment-state") == "current" end,
        timeout: 5000
      )

      assigns = live_assigns(view)
      assert assigns.selected_duration == "long-chat"
      assert {assigns.selected_date, assigns.selected_time} == {day, time}
      assert assigns.entered_via_overview
    end
  end

  # The dates of a package are the host's: the URL names the package and the
  # page reads them, so it lands past them as past a time picked. `asking` is
  # the moment a question waits on, whose answer no URL carries; Paper and
  # Folio ask it beside the details, Fixture Talk before the dates.
  for {theme, theme_id, details, asking} <- [
        {"quill", "1", :booking, :questions},
        {"rhythm", "2", :booking, :questions},
        {"paper", "3", :schedule, :schedule},
        {"folio", "4", :you, :you},
        {"fixture talk", "95", :you, :ask}
      ] do
    describe "a package on #{theme}" do
      @describetag theme_id: theme_id
      @describetag :capture_log

      test "a remount lands on the details with every date", %{conn: conn, theme_id: theme_id} do
        %{profile: profile} = seed_package(theme_id, "url-package-#{theme_id}")
        view = open_package(conn, profile)
        url = BookingTestHelpers.last_patched_url(view)

        view = remount(url)
        assert_past_dates(view, unquote(details))
        assert live_assigns(view).entered_via_overview

        BookingDriver.submit(view, @attendee)
        BookingDriver.await_confirmation(view)
        assert Repo.aggregate(ParticipantSchema, :count) == 2
      end

      test "a remount after a date moved shows the dates again and says so",
           %{conn: conn, theme_id: theme_id} do
        %{profile: profile, type: type} = seed_package(theme_id, "url-package-moved-#{theme_id}")
        view = open_package(conn, profile)
        url = BookingTestHelpers.last_patched_url(view)

        [first | _rest] = PlannedSessions.list(type)
        {:ok, _moved} = PlannedSessions.move(first, type.user_id, at(6), nil)

        view = remount(url)
        assert render(view) =~ "The dates of this package have changed."
        assert at_dates?(view)

        assert Enum.map(live_assigns(view).planned_sessions.entries, & &1.starts_at) ==
                 [at(6), at(12)]

        # The focus follows only a visitor taken back a page. Where the form
        # stays on screen it would leave the field the browser is restoring.
        assert Map.has_key?(live_assigns(view).planned_sessions, :focus) ==
                 unquote(theme in ["quill", "rhythm"])
      end

      test "a remount after a date filled up says the package is gone",
           %{conn: conn, theme_id: theme_id} do
        %{profile: profile, type: type} = seed_package(theme_id, "url-package-full-#{theme_id}")
        view = open_package(conn, profile)
        url = BookingTestHelpers.last_patched_url(view)

        [first | _rest] = PlannedSessions.list(type)
        for _seat <- 1..3, do: insert(:participant, meeting: first)

        view = remount(url)
        assert render(view) =~ "This package can no longer be booked"
        assert at_dates?(view)
      end

      test "a remount after the package ended asks for a date", %{conn: conn, theme_id: theme_id} do
        %{profile: profile, type: type} = seed_package(theme_id, "url-package-ended-#{theme_id}")
        view = open_package(conn, profile)
        url = BookingTestHelpers.last_patched_url(view)

        {:ok, _singly} = MeetingTypes.update_meeting_type(type, %{"series_mode" => nil})

        view = remount(url)
        assert render(view) =~ "This meeting type is no longer booked as a package."
        # The package's first time is not theirs to book.
        assert live_assigns(view).selected_time == nil
        assert at_dates?(view)
      end

      test "a remount after the dates became a package shows them all",
           %{conn: conn, theme_id: theme_id} do
        %{profile: profile, type: type} = seed_package(theme_id, "url-package-new-#{theme_id}")
        {:ok, singly} = MeetingTypes.update_meeting_type(type, %{"series_mode" => nil})

        {:ok, view, _html} = live(conn, ~p"/#{profile.username}")
        BookingDriver.book(view, meeting_type: "pottery-course", until: :attendee)
        url = BookingTestHelpers.last_patched_url(view)
        {:ok, _package} = MeetingTypes.update_meeting_type(singly, %{"series_mode" => "package"})

        view = remount(url)
        assert render(view) =~ "now booked together, as one package"
        assert at_dates?(view)
      end

      test "a language switch lands on the details", %{conn: conn, theme_id: theme_id} do
        %{profile: profile} = seed_package(theme_id, "url-package-de-#{theme_id}")
        view = conn |> open_package(profile) |> switch_language("de")

        assert live_assigns(view).locale == "de"
        assert_past_dates(view, unquote(details))
      end

      test "a remount lands on the question a package asks", %{conn: conn, theme_id: theme_id} do
        %{profile: profile} =
          seed_package(theme_id, "url-package-ask-#{theme_id}", [@question])

        view = open_package(conn, profile, %{"cf-goal" => "A bowl"})
        remounted = view |> BookingTestHelpers.last_patched_url() |> remount()

        for view <- [remounted, switch_language(view, "de")] do
          assert live_assigns(view).current_state == unquote(asking)
          assert has_element?(view, "[data-fact='answer'][data-question='cf-goal']")
        end
      end
    end
  end

  defp seed_package(theme_id, username, questions \\ []) do
    seeded = seed_organiser(theme_id, username)
    type = package_type(%{user: seeded.user}, [])

    {:ok, type} =
      if questions == [],
        do: {:ok, type},
        else: MeetingTypes.update_meeting_type(type, %{"custom_fields" => questions})

    plan!(type, at(5))
    plan!(type, at(12))
    Map.put(seeded, :type, type)
  end

  # From the overview to the details of the package.
  defp open_package(conn, profile, answers \\ %{}) do
    {:ok, view, _html} = live(conn, ~p"/#{profile.username}")
    BookingDriver.book(view, meeting_type: "pottery-course", answers: answers, until: :attendee)
    view
  end

  # On the dates, whether the page goes back to them or shows them all along.
  defp at_dates?(view) do
    assigns = live_assigns(view)

    Reveal.journey?(assigns.journey) or Progress.collecting_now?(assigns, :slot)
  end

  defp assert_past_dates(view, moment) do
    assigns = live_assigns(view)
    assert assigns.current_state == moment
    assert assigns.selected_duration == "pottery-course"
    assert has_element?(view, "form[data-fact='attendee']")
  end

  # The switch is a full redirect, so only the URL carries the choices.
  defp switch_language(view, locale) do
    {:error, {:redirect, %{to: to}}} = render_hook(view, "change_locale", %{"locale" => locale})
    remount(to)
  end

  describe "the visitor's timezone" do
    # A link copied from the address bar and sent on must show its reader
    # times in their own zone, not the sender's.
    test "is left out of the URL while it is the browser's own", %{conn: conn} do
      %{profile: profile} = seed_organiser("1", "url-zone-own")

      {:ok, view, _html} =
        conn
        |> put_connect_params(%{"timezone" => "Europe/Berlin"})
        |> live(~p"/#{profile.username}")

      BookingDriver.book(view, meeting_type: "quick-chat", until: :attendee)
      assert live_assigns(view).user_timezone == "Europe/Berlin"

      url = BookingTestHelpers.last_patched_url(view)
      assert query(url)["date"]
      refute Map.has_key?(query(url), "visitor_timezone")

      {:ok, reader, _html} =
        build_conn()
        |> put_connect_params(%{"timezone" => "Asia/Tokyo"})
        |> live(url)

      assert live_assigns(reader).user_timezone == "Asia/Tokyo"
    end

    test "goes in the URL once the visitor chooses another, and wins on a remount", %{
      conn: conn
    } do
      %{profile: profile} = seed_organiser("1", "url-zone-chosen")

      {:ok, view, _html} =
        conn
        |> put_connect_params(%{"timezone" => "Europe/Berlin"})
        |> live(~p"/#{profile.username}")

      BookingDriver.book(view, meeting_type: "quick-chat", until: :attendee)
      send(view.pid, {:step_event, :booking, :change_timezone, "America/New_York"})
      Eventually.eventually(fn -> live_assigns(view).user_timezone == "America/New_York" end)

      url = BookingTestHelpers.last_patched_url(view)
      assert query(url)["visitor_timezone"] == "America/New_York"

      {:ok, remounted, _html} =
        build_conn()
        |> put_connect_params(%{"timezone" => "Europe/Berlin"})
        |> live(url)

      assert live_assigns(remounted).user_timezone == "America/New_York"
    end
  end
end
