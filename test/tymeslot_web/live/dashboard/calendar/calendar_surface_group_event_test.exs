defmodule TymeslotWeb.Dashboard.Calendar.CalendarSurfaceGroupEventTest do
  @moduledoc """
  "Group event" in the side panel's New event state: offered on a draft
  without guests to an organiser whose plan includes group bookings, it
  turns the draft into a one-off event people sign up for
  (`Tymeslot.MeetingTypes.OneOffEvents`), with its participant limit,
  place and registration close, and shows the event's booking link once it
  is created.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :calendar
  @moduletag :live

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory, only: [insert: 2]
  import TymeslotWeb.CalendarSurfaceHelpers

  alias Ecto.Changeset
  alias Tymeslot.AppEnv
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.MeetingTypes.OneOffEvents
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  defmodule DenyGroupBookingsChecker do
    @moduledoc false
    @behaviour Tymeslot.Features.CheckerBehaviour

    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :group_bookings_allowed), do: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: :ok
  end

  setup %{conn: conn} do
    context = owner(conn, timezone: "Etc/UTC")
    TestMocks.setup_all_mocks()

    ProfileSchema
    |> Repo.get_by!(user_id: context.user.id)
    |> Changeset.change(username: "trainer")
    |> Repo.update!()

    venue = insert(:venue, user: context.user, name: "Main Hall")
    Map.put(context, :venue, venue)
  end

  defp more_options(lv, integration, extra) do
    lv
    |> element("#calendar-canvas")
    |> render_hook(
      "calendar:more_options",
      Map.merge(
        %{
          "draft" => "d1",
          "title" => "Introduction to X",
          "start" => "2026-10-24T18:00",
          "end" => "2026-10-24T19:30",
          "all_day" => false,
          "calendar" => "#{integration.id}:work",
          "location" => "",
          "guests" => [],
          "free" => false
        },
        extra
      )
    )

    assert_reply(lv, %{opened: true})
  end

  defp new_form(lv), do: form(lv, "#calendar-panel-new-form")

  defp as_group_event(lv, fields \\ %{}),
    do: render_change(new_form(lv), Map.merge(%{"group_event" => "true"}, fields))

  defp create(lv, fields) do
    render_submit(new_form(lv), Map.merge(%{"intent" => "create"}, fields))
    # The flash travels through the parent LiveView; render again to see it.
    render(lv)
  end

  defp open(conn, integration, extra \\ %{}) do
    {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
    more_options(lv, integration, extra)
    lv
  end

  test "is offered on a draft without guests and asks for its details in place of what it cannot use",
       %{conn: conn, integration: integration} do
    lv = open(conn, integration)

    # The box sits inside its own label, beside the text.
    assert has_element?(lv, "#calendar-panel-group-event label", "Group event")
    assert has_element?(lv, "label #calendar-panel-group-event-toggle[type='checkbox']")
    refute has_element?(lv, "#calendar-panel-group-event-fields")

    as_group_event(lv)

    assert has_element?(lv, "#calendar-panel-group-event-fields")
    assert has_element?(lv, "#calendar-panel-group-event-location option", "Main Hall")
    refute has_element?(lv, "#calendar-panel-new-all-day")
    refute has_element?(lv, "#calendar-panel-new-free")
    refute has_element?(lv, "#calendar-panel-new-location")
    refute has_element?(lv, "#calendar-panel-meeting")
  end

  test "is not offered on a draft with guests", %{conn: conn, integration: integration} do
    lv = open(conn, integration, %{"guests" => ["ada@example.com"]})

    refute has_element?(lv, "#calendar-panel-group-event")
  end

  # Ticking the box would hide the guest field, and the group event invites
  # nobody, so a typed address would be dropped unsent.
  test "is not offered while a guest address is typed but not added", %{
    conn: conn,
    integration: integration
  } do
    lv = open(conn, integration)

    render_change(new_form(lv), %{"guest_email" => "ada@example.com"})
    refute has_element?(lv, "#calendar-panel-group-event")

    # A box ticked meanwhile does not take the draft: the address stays to
    # be invited, and Create makes no group event of it.
    as_group_event(lv, %{"guest_email" => "ada@example.com"})
    refute has_element?(lv, "#calendar-panel-group-event-fields")
    assert has_element?(lv, ~s(#calendar-panel-guests input[value="ada@example.com"]))
    assert has_element?(lv, "#calendar-panel-create", "Create and invite")

    create(lv, %{"guest_email" => "ada@example.com"})

    assert Repo.all(MeetingTypeSchema) == []
  end

  # People book a group event on the public page, which needs a calendar.
  test "is not offered without a calendar people can book through", %{
    conn: conn,
    integration: integration
  } do
    Repo.delete_all(CalendarIntegrationSchema)
    lv = open(conn, integration, %{"calendar" => ""})

    assert has_element?(lv, "#calendar-panel-new-form")
    refute has_element?(lv, "#calendar-panel-group-event")
  end

  test "is not offered when group bookings are not allowed", %{
    conn: conn,
    integration: integration
  } do
    assigns = AppEnv.get_env(:tymeslot, :feature_assigns, [])

    with_scoped_config(:tymeslot,
      feature_access_checker: DenyGroupBookingsChecker,
      feature_assigns: Keyword.put(assigns, :group_bookings_allowed, false)
    )

    lv = open(conn, integration)

    refute has_element?(lv, "#calendar-panel-group-event")

    # A forged tick creates a plain event, never a group one.
    render_change(new_form(lv), %{"group_event" => "true"})
    refute has_element?(lv, "#calendar-panel-group-event-fields")
  end

  test "creates the event with its session and shows its booking link", %{
    conn: conn,
    user: user,
    integration: integration,
    venue: venue
  } do
    lv = open(conn, integration)

    as_group_event(lv)

    html =
      create(lv, %{
        "max_participants" => "12",
        "group_location" => "venue:#{venue.id}",
        "closes_at" => "2026-10-23T12:00",
        "description" => "Bring a laptop."
      })

    refute has_element?(lv, "#calendar-panel-new-form")
    assert html =~ "Event created. Its booking link:"
    assert html =~ "/trainer/introduction-to-x"

    assert [type] = Repo.all(MeetingTypeSchema)
    assert type.user_id == user.id
    assert OneOffEvents.one_off?(type)
    assert type.max_participants == 12
    assert type.duration_minutes == 90
    assert type.description == "Bring a laptop."

    assert [session] = PlannedSessions.list(type)
    assert session.start_time == ~U[2026-10-24 18:00:00Z]
    assert session.registration_closes_at == ~U[2026-10-23 12:00:00Z]
  end

  test "says the total of meeting types is reached and creates no event", %{
    conn: conn,
    user: user,
    integration: integration,
    venue: venue
  } do
    with_scoped_config(:tymeslot, :account_totals, meeting_types: 1)
    insert(:meeting_type, user: user, name: "Already here")

    lv = open(conn, integration)
    as_group_event(lv)

    html =
      create(lv, %{
        "max_participants" => "12",
        "group_location" => "venue:#{venue.id}",
        "closes_at" => "2026-10-23T12:00"
      })

    assert html =~
             "An account can have at most 1 meeting type, and you have reached that."

    refute html =~ "Event created."
    assert has_element?(lv, "#calendar-panel-new-form")
    assert [%{name: "Already here"}] = Repo.all(MeetingTypeSchema)
  end

  test "creates an event whose title matches one of the host's booking pages", %{
    conn: conn,
    user: user,
    integration: integration,
    venue: venue
  } do
    insert(:booking_page,
      profile: Repo.get_by!(ProfileSchema, user_id: user.id),
      slug: "workshops"
    )

    lv = open(conn, integration, %{"title" => "Workshops"})
    as_group_event(lv)

    html = create(lv, %{"max_participants" => "12", "group_location" => "venue:#{venue.id}"})

    assert [%{name: "Workshops", slug: slug}] = Repo.all(MeetingTypeSchema)
    assert slug != "workshops"
    assert html =~ "Event created. Its booking link:"
    assert html =~ "/trainer/#{slug}"
  end

  # A booking still awaiting its attendee's email verification holds its
  # slot but is hidden from the host, so the refusal must not speak of a
  # booking they cannot see.
  test "a time held by a hidden booking is refused without naming a booking", %{
    conn: conn,
    user: user,
    integration: integration,
    venue: venue
  } do
    insert(:awaiting_verification_meeting,
      organizer_user_id: user.id,
      start_time: ~U[2026-10-24 18:00:00Z],
      end_time: ~U[2026-10-24 18:30:00Z]
    )

    lv = open(conn, integration)
    as_group_event(lv)

    html = create(lv, %{"max_participants" => "12", "group_location" => "venue:#{venue.id}"})

    assert html =~ "This time is no longer available. Please choose another time."
    refute html =~ "You already have a booking"
    assert has_element?(lv, "#calendar-panel-new-form")
    assert Repo.all(MeetingTypeSchema) == []
    assert Repo.aggregate(MeetingSchema, :count) == 1
  end

  test "a saved location chosen for the plain event and deleted since does not block it", %{
    conn: conn,
    user: user,
    integration: integration,
    venue: venue
  } do
    office = insert(:venue, user: user, name: "Head office")
    lv = open(conn, integration)
    render_change(new_form(lv), %{"location_venue" => "#{office.id}"})
    as_group_event(lv)

    Repo.delete!(office)
    render_change(new_form(lv), %{"max_participants" => "12"})
    refute render(lv) =~ "That location can no longer be used."

    create(lv, %{"max_participants" => "12", "group_location" => "venue:#{venue.id}"})

    assert [_type] = Repo.all(MeetingTypeSchema)
  end

  test "keeps the panel open and says what is missing", %{conn: conn, integration: integration} do
    lv = open(conn, integration)
    as_group_event(lv)

    create(lv, %{"max_participants" => "12", "group_location" => ""})

    assert has_element?(lv, "#calendar-panel-new-form")
    assert render(lv) =~ "Choose where the event takes place."
    assert Repo.all(MeetingTypeSchema) == []
  end

  test "asks for a title", %{conn: conn, integration: integration, venue: venue} do
    lv = open(conn, integration, %{"title" => ""})
    as_group_event(lv)

    create(lv, %{"max_participants" => "12", "group_location" => "venue:#{venue.id}"})

    assert render(lv) =~ "Give the event a title."
    assert Repo.all(MeetingTypeSchema) == []
  end

  test "refuses a registration close after the start", %{
    conn: conn,
    integration: integration,
    venue: venue
  } do
    lv = open(conn, integration)
    as_group_event(lv)

    create(lv, %{
      "max_participants" => "12",
      "group_location" => "venue:#{venue.id}",
      "closes_at" => "2026-10-25T12:00"
    })

    assert render(lv) =~
             "Registration has to close in the future, and no later than the event starts."

    assert Repo.all(MeetingTypeSchema) == []
  end

  test "says why a participant limit out of range is refused", %{
    conn: conn,
    integration: integration,
    venue: venue
  } do
    lv = open(conn, integration)
    as_group_event(lv)

    create(lv, %{"max_participants" => "1", "group_location" => "venue:#{venue.id}"})

    assert render(lv) =~ "Allow between 2 and"
    assert Repo.all(MeetingTypeSchema) == []
  end

  test "says why a length off the 5-minute step is refused", %{
    conn: conn,
    integration: integration,
    venue: venue
  } do
    lv = open(conn, integration, %{"end" => "2026-10-24T19:37"})
    as_group_event(lv)

    create(lv, %{"max_participants" => "12", "group_location" => "venue:#{venue.id}"})

    assert render(lv) =~ "An event lasts a multiple of 5 minutes."
    assert Repo.all(MeetingTypeSchema) == []
  end

  test "stores the description sanitised, as the meeting-type form does", %{
    conn: conn,
    integration: integration,
    venue: venue
  } do
    lv = open(conn, integration)
    as_group_event(lv)

    create(lv, %{
      "max_participants" => "12",
      "group_location" => "venue:#{venue.id}",
      "description" => "Bring a\u0000 laptop."
    })

    assert [%{description: description}] = Repo.all(MeetingTypeSchema)
    refute description =~ "\u0000"
    assert description =~ "laptop."
  end
end
