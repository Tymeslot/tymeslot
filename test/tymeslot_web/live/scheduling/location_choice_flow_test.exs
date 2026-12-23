defmodule TymeslotWeb.Live.Scheduling.LocationChoiceFlowTest do
  @moduledoc """
  End-to-end integration test for the booker choosing a location, on every
  shipped theme (`ThemeTestMatrix.all/0`, the theme from each describe's
  `:theme` tag).

  Exercises the full journey when a meeting type offers more than one place
  to meet:

    * The picker renders, one option per location, with the host's first
      preselected so the form is never submittable in an unanswered state.
    * Choosing an option moves the selection.
    * A phone option that asks for the booker's number reveals a number
      input, and submitting without one is refused with an inline error
      rather than creating a half-addressed meeting.
    * Submitting persists the chosen location on the meeting, verified by
      reading the row back.
    * A meeting type with a single location asking nothing renders no picker, and
      still records that location on the booking.
    * A reschedule offers the same picker, opened on where the meeting
      already is, and moving it persists on the existing meeting. With a
      single location there is nothing to choose, and the meeting keeps its
      location even if the host has replaced that location since.
    * A page that loses its connection and mounts again keeps the choice, and
      on a reschedule never turns an unpicked venue into a pick.

  Events are driven through the parent LiveView's `{:step_event, step, …}`
  message path, the same path the step holding the details form uses to relay
  picker events from the LiveComponent to the root LiveView, under the step
  on show (`form_event/3`: the booking step on the classic journey, the
  schedule screen on Paper's). `guest_booking_flow_test.exs` covers the
  equivalent journey for the guest field.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :integration
  @moduletag :scheduling
  @moduletag :live

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.BookingTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.AppEnv
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes.GroupLocationRule
  alias Tymeslot.MeetingTypes.LocationOption
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias TymeslotWeb.Themes.Shared.BookingLocation
  alias TymeslotWeb.ThemeTestMatrix

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)

    captcha = AppEnv.get_env(:tymeslot, :captcha, [])
    with_scoped_config(:tymeslot, :captcha, Keyword.put(captcha, :booking_enabled, false))

    TestMocks.setup_all_mocks()

    user = insert(:user)

    profile =
      insert(:profile,
        user: user,
        username: "locationbooker",
        booking_theme: Map.fetch!(tags, :theme),
        timezone: "America/New_York"
      )

    schedule =
      insert(:availability_schedule,
        profile: profile,
        is_default: true,
        advance_booking_days: 30,
        min_advance_hours: 0,
        buffer_before_minutes: 0,
        buffer_after_minutes: 0
      )

    Enum.each(1..7, fn day_of_week ->
      insert(:weekly_availability,
        schedule: schedule,
        day_of_week: day_of_week,
        is_available: true,
        start_time: ~T[09:00:00],
        end_time: ~T[17:00:00]
      )
    end)

    insert(:calendar_integration, user: user, is_active: true)

    %{profile: profile, user: user}
  end

  defp office do
    %LocationOption{
      id: "loc-office",
      kind: :in_person,
      label: "Our office",
      position: 0
    }
  end

  defp call_me do
    %LocationOption{
      id: "loc-call",
      kind: :phone,
      label: "Phone call",
      collect_from_guest: true,
      position: 1
    }
  end

  defp submit(view, email) do
    view
    |> form("form[phx-submit='submit']", %{
      "booking" => %{"name" => "Booker", "email" => email, "message" => ""}
    })
    |> render_submit()

    _drain = :sys.get_state(view.pid)
    render(view)
  end

  defp submit_reschedule(view, meeting, original_start) do
    submit(view, meeting.attendee_email)

    wait_until(fn ->
      Repo.get!(MeetingSchema, meeting.id).start_time != original_start
    end)

    Repo.get!(MeetingSchema, meeting.id)
  end

  defp booked_by_phone do
    %{
      location: "Phone call (+1 555 0100)",
      location_kind: :phone,
      location_option_id: "loc-call",
      attendee_phone: "+1 555 0100"
    }
  end

  defp confirmed?(view), do: has_element?(view, "[data-testid='confirmation-heading']")

  # A details-form event, sent under the step on show: the booking step on
  # the classic journey, the schedule screen that holds the form on Paper's.
  defp form_event(view, event, data) do
    step = :sys.get_state(view.pid).socket.assigns.current_state
    send(view.pid, {:step_event, step, event, data})
  end

  for theme <- ThemeTestMatrix.all() do
    describe "#{theme.name}: a meeting type offering several locations" do
      @describetag theme: theme.id

      setup %{user: user} do
        meeting_type =
          insert(:meeting_type,
            user: user,
            duration_minutes: 30,
            name: "Consultation",
            is_active: true,
            locations: [office(), call_me()]
          )

        %{meeting_type: meeting_type}
      end

      @tag :capture_log
      test "renders one option per location, with the host's first preselected",
           %{conn: conn, profile: profile} do
        view = navigate_to_booking_form(conn, profile, nil)

        assert has_element?(view, "[data-testid='location-field']")
        assert has_element?(view, "[data-location-id='loc-office']")
        assert has_element?(view, "[data-location-id='loc-call']")

        assert has_element?(view, "[data-testid='location-arranged-note']")
        assert :sys.get_state(view.pid).socket.assigns.selected_location_id == "loc-office"
      end

      @tag :capture_log
      test "choosing an option moves the selection", %{conn: conn, profile: profile} do
        view = navigate_to_booking_form(conn, profile, nil)

        form_event(view, :select_location, "loc-call")
        _drain = :sys.get_state(view.pid)

        assert :sys.get_state(view.pid).socket.assigns.selected_location_id == "loc-call"
        assert has_element?(view, "[data-testid='location-phone']")
      end

      @tag :capture_log
      test "shows the detail of the chosen option only", %{conn: conn, profile: profile} do
        view = navigate_to_booking_form(conn, profile, nil)

        assert has_element?(view, "[data-testid='location-arranged-note']")

        form_event(view, :select_location, "loc-call")
        _drain = :sys.get_state(view.pid)

        detail = view |> element("[data-testid='location-detail']") |> render()
        assert detail =~ "We&#39;ll call you"
        refute has_element?(view, "[data-testid='location-arranged-note']")
      end

      @tag :capture_log
      test "an id that is not on offer is ignored rather than stored",
           %{conn: conn, profile: profile} do
        view = navigate_to_booking_form(conn, profile, nil)

        form_event(view, :select_location, "loc-forged")
        _drain = :sys.get_state(view.pid)

        assert :sys.get_state(view.pid).socket.assigns.selected_location_id == "loc-office"
      end

      @tag :capture_log
      test "submitting without the number a phone location asked for is refused",
           %{conn: conn, profile: profile} do
        view = navigate_to_booking_form(conn, profile, nil)

        form_event(view, :select_location, "loc-call")
        _drain = :sys.get_state(view.pid)

        html = submit(view, "nophone@example.com")

        assert has_element?(view, "[data-testid='location-error']")
        assert html =~ "Enter the number we should call you on."
        refute confirmed?(view)
        assert Repo.all_by(MeetingSchema, attendee_email: "nophone@example.com") == []
      end

      @tag :capture_log
      test "the chosen location and the booker's number reach the meeting",
           %{conn: conn, profile: profile} do
        view = navigate_to_booking_form(conn, profile, nil)

        form_event(view, :select_location, "loc-call")
        form_event(view, :location_phone, "+1 555 0100")
        _drain = :sys.get_state(view.pid)

        html = submit(view, "phone@example.com")

        assert confirmed?(view)
        assert html =~ "Phone call (+1 555 0100)"

        assert [meeting] = Repo.all_by(MeetingSchema, attendee_email: "phone@example.com")
        assert meeting.location == "Phone call (+1 555 0100)"
        assert meeting.location_kind == :phone
        assert meeting.location_option_id == "loc-call"
        assert meeting.attendee_phone == "+1 555 0100"
      end

      @tag :capture_log
      test "the choice and the booker's number are kept when the page reconnects",
           %{conn: conn, profile: profile} do
        view = navigate_to_booking_form(conn, profile, nil)

        form_event(view, :select_location, "loc-call")
        _drain = :sys.get_state(view.pid)

        view
        |> element("#location-phone-input")
        |> render_change(%{location_phone: "+1 555 0100"})

        view = reconnect_booking_form(view, %{"name" => "Booker"})

        assert has_element?(view, "[data-location-id='loc-call'] input[checked]")
        assert has_element?(view, "[data-testid='location-phone'][value='+1 555 0100']")

        submit(view, "reconnected@example.com")

        assert [meeting] = Repo.all_by(MeetingSchema, attendee_email: "reconnected@example.com")
        assert meeting.location_option_id == "loc-call"
        assert meeting.attendee_phone == "+1 555 0100"
      end

      @tag :capture_log
      test "a forged id is ignored when the page reconnects", %{conn: conn, profile: profile} do
        view =
          conn
          |> navigate_to_booking_form(profile, nil)
          |> reconnect_booking_form(%{"name" => "Booker"}, %{"location_id" => "loc-forged"})

        assert has_element?(view, "[data-location-id='loc-office'] input[checked]")
      end

      # A change of the form can carry a choice older than the last press.
      @tag :capture_log
      test "an ordinary change of the form leaves the choice alone",
           %{conn: conn, profile: profile} do
        view = navigate_to_booking_form(conn, profile, nil)

        form_event(view, :select_location, "loc-call")
        _drain = :sys.get_state(view.pid)

        view
        |> element("#booking-form")
        |> render_change(%{"booking" => %{"name" => "Ada"}, "location_id" => "loc-office"})

        _drain = :sys.get_state(view.pid)
        assert has_element?(view, "[data-location-id='loc-call'] input[checked]")
      end

      # Enter pressed straight after typing: the browser drops the number
      # field's pending change and sends the number with the submit alone.
      @tag :capture_log
      test "a number that arrives only with the submit is the one booked",
           %{conn: conn, profile: profile} do
        view = navigate_to_booking_form(conn, profile, nil)

        form_event(view, :select_location, "loc-call")
        _drain = :sys.get_state(view.pid)

        view
        |> form("#booking-form", %{
          "booking" => %{"name" => "Booker", "email" => "enter@example.com"},
          "location_phone" => "+1 555 0100"
        })
        |> render_submit()

        _drain = :sys.get_state(view.pid)

        assert [meeting] = Repo.all_by(MeetingSchema, attendee_email: "enter@example.com")
        assert meeting.attendee_phone == "+1 555 0100"
      end

      @tag :capture_log
      test "the host's first location is what an untouched picker books",
           %{conn: conn, profile: profile} do
        view = navigate_to_booking_form(conn, profile, nil)

        submit(view, "default@example.com")
        assert confirmed?(view)

        assert [meeting] = Repo.all_by(MeetingSchema, attendee_email: "default@example.com")
        assert meeting.location == "Our office"
        assert meeting.location_option_id == "loc-office"
      end
    end

    describe "#{theme.name}: a video location offering several providers" do
      @describetag theme: theme.id

      setup %{user: user} do
        first = insert(:video_integration, user: user, name: "Zoom", is_active: true)
        second = insert(:video_integration, user: user, name: "Teams", is_active: true)
        retired = insert(:video_integration, user: user, name: "Retired", is_active: false)

        insert(:meeting_type,
          user: user,
          duration_minutes: 30,
          name: "Video Chat",
          is_active: true,
          locations: [
            video_location([first, retired, second], id: "loc-video", label: "Video call")
          ]
        )

        %{first: first, second: second}
      end

      @tag :capture_log
      test "asks which provider, offering only the active ones, with the first preselected",
           %{conn: conn, profile: profile, first: first, second: second} do
        view = navigate_to_booking_form(conn, profile, nil)

        # A single location is stated, so only the provider question is asked.
        refute has_element?(view, "[data-testid='location-option']")
        assert has_element?(view, "[data-testid='video-provider-field']")

        offered =
          view
          |> render()
          |> Floki.parse_document!()
          |> Floki.attribute("[data-testid='video-provider-option']", "data-video-integration-id")

        assert offered == [to_string(first.id), to_string(second.id)]
        assert :sys.get_state(view.pid).socket.assigns.selected_video_id == first.id
      end

      @tag :capture_log
      test "books the room on the provider the booker picked",
           %{conn: conn, profile: profile, second: second} do
        view = navigate_to_booking_form(conn, profile, nil)

        form_event(view, :select_video_provider, to_string(second.id))
        _drain = :sys.get_state(view.pid)

        html = submit(view, "teams@example.com")

        assert confirmed?(view)
        assert html =~ "Video call (Teams)"

        assert [meeting] = Repo.all_by(MeetingSchema, attendee_email: "teams@example.com")
        assert meeting.location_option_id == "loc-video"
        assert meeting.video_integration_id == second.id
      end

      @tag :capture_log
      test "keeps the provider the booker picked when the page reconnects",
           %{conn: conn, profile: profile, second: second} do
        view = navigate_to_booking_form(conn, profile, nil)

        form_event(view, :select_video_provider, to_string(second.id))
        view = reconnect_booking_form(view, %{"name" => "Booker"})

        assert has_element?(
                 view,
                 "[data-video-integration-id='#{second.id}'] input[checked]"
               )
      end
    end

    # The location keeps naming the disconnected integration until the host
    # next edits the meeting type; the booking must not fail on it.
    describe "#{theme.name}: a video location whose integration the host has disconnected" do
      @describetag theme: theme.id

      setup %{user: user} do
        gone = insert(:video_integration, user: user, name: "Zoom", is_active: true)

        insert(:meeting_type,
          user: user,
          duration_minutes: 30,
          name: "Consultation",
          is_active: true,
          locations: [office(), video_location(gone, id: "loc-video", label: "Video call")]
        )

        assert {:ok, :deleted} = Video.delete_integration(user.id, gone.id)

        :ok
      end

      @tag :capture_log
      test "still books it, without a provider to pick or a room to create",
           %{conn: conn, profile: profile} do
        view = navigate_to_booking_form(conn, profile, nil)

        form_event(view, :select_location, "loc-video")
        _drain = :sys.get_state(view.pid)

        refute has_element?(view, "[data-testid='video-provider-field']")
        submit(view, "gone@example.com")
        assert confirmed?(view)

        assert [meeting] = Repo.all_by(MeetingSchema, attendee_email: "gone@example.com")
        assert meeting.location_option_id == "loc-video"
        assert meeting.location_kind == :video
        assert meeting.video_integration_id == nil
      end
    end

    describe "#{theme.name}: a meeting type offering a single location" do
      @describetag theme: theme.id

      setup %{user: user} do
        meeting_type =
          insert(:meeting_type,
            user: user,
            duration_minutes: 30,
            name: "Office Visit",
            is_active: true,
            locations: [office()]
          )

        %{meeting_type: meeting_type}
      end

      @tag :capture_log
      test "asks nothing, and still records where the meeting is",
           %{conn: conn, profile: profile} do
        view = navigate_to_booking_form(conn, profile, nil)

        refute has_element?(view, "[data-testid='location-field']")

        submit(view, "single@example.com")
        assert confirmed?(view)

        assert [meeting] = Repo.all_by(MeetingSchema, attendee_email: "single@example.com")
        assert meeting.location == "Our office"
        assert meeting.location_kind == :in_person
      end
    end

    # A group type's location is fixed in advance (`GroupLocationRule`), so
    # however the page is reached there is never a picker: every seat in a
    # slot is held at the one place the slot is.
    describe "#{theme.name}: a group meeting type" do
      @describetag theme: theme.id

      setup %{user: user} do
        venue = insert(:venue, user: user, name: "Main Hall", description: "1 Market Square")

        meeting_type =
          insert(:meeting_type,
            user: user,
            duration_minutes: 30,
            name: "Workshop",
            is_active: true,
            max_participants: 4,
            locations: [in_person_location([venue])]
          )

        %{meeting_type: meeting_type}
      end

      test "shows no picker, and states the one location every seat is held at",
           %{conn: conn, profile: profile, meeting_type: meeting_type} do
        assert GroupLocationRule.check_meeting_type(meeting_type) == :ok

        view = navigate_to_booking_form(conn, profile, nil)

        refute has_element?(view, "[data-testid='location-field']")
        refute has_element?(view, "[data-testid='venue-field']")
        refute has_element?(view, "[data-testid='video-provider-field']")
        assert view |> element("[data-testid='location-stated']") |> render() =~ "Main Hall"
      end
    end

    describe "#{theme.name}: rescheduling a meeting" do
      @describetag theme: theme.id

      setup %{user: user} do
        start = DateTime.utc_now() |> DateTime.add(7, :day) |> DateTime.truncate(:second)

        book = fn locations, meeting_attrs ->
          meeting_type =
            insert(:meeting_type,
              user: user,
              duration_minutes: 30,
              name: "Consultation",
              is_active: true,
              locations: locations
            )

          insert(
            :meeting,
            Map.merge(
              %{
                organizer_user_id: user.id,
                meeting_type_id: meeting_type.id,
                attendee_name: "Booker",
                attendee_email: "rebook@example.com",
                attendee_timezone: "America/New_York",
                start_time: start,
                end_time: DateTime.add(start, 30, :minute),
                duration: 30,
                status: :confirmed
              },
              meeting_attrs
            )
          )
        end

        %{book: book, original_start: start}
      end

      @tag :capture_log
      test "the picker opens on the location the meeting was booked at",
           %{conn: conn, profile: profile, book: book} do
        meeting = book.([office(), call_me()], booked_by_phone())

        view = navigate_to_booking_form(conn, profile, nil, reschedule_meeting_uid: meeting.uid)
        assigns = :sys.get_state(view.pid).socket.assigns

        assert assigns.is_rescheduling
        assert has_element?(view, "[data-testid='location-field']")
        assert assigns.selected_location_id == "loc-call"
        assert assigns.location_phone == "+1 555 0100"
      end

      @tag :capture_log
      test "choosing another location moves the existing meeting there",
           %{conn: conn, profile: profile, book: book, original_start: original_start} do
        meeting = book.([office(), call_me()], booked_by_phone())

        view = navigate_to_booking_form(conn, profile, nil, reschedule_meeting_uid: meeting.uid)

        form_event(view, :select_location, "loc-office")
        _drain = :sys.get_state(view.pid)

        moved = submit_reschedule(view, meeting, original_start)

        assert moved.location == "Our office"
        assert moved.location_option_id == "loc-office"
        assert moved.location_kind == :in_person
        assert moved.attendee_phone == nil

        # Moved, not rebooked.
        assert [_only] = Repo.all_by(MeetingSchema, attendee_email: "rebook@example.com")
      end

      @tag :capture_log
      test "a single location asks nothing and keeps the meeting where it was booked",
           %{conn: conn, profile: profile, book: book, original_start: original_start} do
        # The host has replaced the location this meeting was booked against.
        meeting =
          book.([office()], %{
            location: "The old office",
            location_kind: :in_person,
            location_option_id: "loc-old-office"
          })

        view = navigate_to_booking_form(conn, profile, nil, reschedule_meeting_uid: meeting.uid)

        refute has_element?(view, "[data-testid='location-field']")

        moved = submit_reschedule(view, meeting, original_start)

        assert moved.location == "The old office"
        assert moved.location_option_id == "loc-old-office"
      end
    end

    describe "#{theme.name}: rescheduling a meeting at a saved venue" do
      @describetag theme: theme.id

      setup %{user: user} do
        start = DateTime.utc_now() |> DateTime.add(7, :day) |> DateTime.truncate(:second)

        berlin =
          insert(:venue, user: user, name: "Berlin office", description: "Friedrichstrasse 1")

        munich = insert(:venue, user: user, name: "Munich office", description: "Marienplatz 2")
        # Dropped from the location since the meeting was booked there.
        hamburg =
          insert(:venue, user: user, name: "Hamburg office", description: "Jungfernstieg 3")

        option = in_person_location([berlin, munich], id: "loc-offices", label: "Our offices")

        meeting_type =
          insert(:meeting_type,
            user: user,
            duration_minutes: 30,
            name: "Consultation",
            is_active: true,
            locations: [option]
          )

        book = fn venue ->
          insert(:meeting,
            organizer_user_id: user.id,
            meeting_type_id: meeting_type.id,
            attendee_name: "Booker",
            attendee_email: "rebook@example.com",
            attendee_timezone: "America/New_York",
            start_time: start,
            end_time: DateTime.add(start, 30, :minute),
            duration: 30,
            status: :confirmed,
            location: "#{venue.name} (#{venue.description})",
            location_kind: :in_person,
            location_option_id: "loc-offices",
            venue_id: venue.id
          )
        end

        %{book: book, original_start: start, berlin: berlin, munich: munich, hamburg: hamburg}
      end

      @tag :capture_log
      test "the picker opens on the meeting's venue, and a time-only move keeps it",
           %{conn: conn, profile: profile, book: book, munich: munich, original_start: start} do
        meeting = book.(munich)

        view = navigate_to_booking_form(conn, profile, nil, reschedule_meeting_uid: meeting.uid)

        assigns = :sys.get_state(view.pid).socket.assigns

        assert assigns.selected_venue_id == munich.id

        # The venue list is on the page, the meeting's own venue chosen.
        assert has_element?(
                 view,
                 "[data-testid='venue-option'][data-venue-id='#{munich.id}'] input[checked]"
               )

        assert BookingLocation.submitted_venue_id(assigns) == munich.id

        moved = submit_reschedule(view, meeting, start)

        assert moved.venue_id == munich.id
        assert moved.location == "Munich office (Marienplatz 2)"
      end

      @tag :capture_log
      test "a venue no longer offered stays put when the booker only changes the time",
           %{conn: conn, profile: profile, book: book, hamburg: hamburg} = ctx do
        meeting = book.(hamburg)

        view = navigate_to_booking_form(conn, profile, nil, reschedule_meeting_uid: meeting.uid)

        # The picker opens with no venue chosen: the location's first venue
        # was never the booker's choice, so it must not move the meeting there.
        assert :sys.get_state(view.pid).socket.assigns.selected_venue_id == nil

        # The page says where the meeting stays rather than offering the
        # location's venues as though one were already chosen.
        assert has_element?(view, "[data-testid='location-kept']", "Hamburg office")

        moved = submit_reschedule(view, meeting, ctx.original_start)

        assert moved.venue_id == hamburg.id
        assert moved.location == "Hamburg office (Jungfernstieg 3)"
      end

      @tag :capture_log
      test "a page that reconnects keeps the meeting where it is until a venue is picked",
           %{conn: conn, profile: profile, book: book, berlin: berlin, hamburg: hamburg} do
        meeting = book.(hamburg)
        view = navigate_to_booking_form(conn, profile, nil, reschedule_meeting_uid: meeting.uid)

        view = reconnect_booking_form(view, %{"name" => "Booker"})
        assert has_element?(view, "[data-testid='location-kept']", "Hamburg office")
        assert BookingLocation.submitted_venue_id(:sys.get_state(view.pid).socket.assigns) == nil

        view = navigate_to_booking_form(conn, profile, nil, reschedule_meeting_uid: meeting.uid)
        form_event(view, :select_venue, to_string(berlin.id))
        view = reconnect_booking_form(view, %{"name" => "Booker"})

        assert BookingLocation.submitted_venue_id(:sys.get_state(view.pid).socket.assigns) ==
                 berlin.id
      end

      @tag :capture_log
      test "a venue the booker picks moves the meeting there",
           %{conn: conn, profile: profile, book: book, berlin: berlin, hamburg: hamburg} = ctx do
        meeting = book.(hamburg)

        view = navigate_to_booking_form(conn, profile, nil, reschedule_meeting_uid: meeting.uid)

        form_event(view, :select_venue, to_string(berlin.id))
        _drain = :sys.get_state(view.pid)

        moved = submit_reschedule(view, meeting, ctx.original_start)

        assert moved.venue_id == berlin.id
        assert moved.location == "Berlin office (Friedrichstrasse 1)"
      end
    end
  end
end
