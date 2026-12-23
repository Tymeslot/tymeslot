defmodule Tymeslot.Integrations.Calendar.CalDAV.UnreadableEventAvailabilityTest do
  @moduledoc """
  An event a CalDAV server lists but whose data cannot be read, on the booking
  page and on submit: the time it was last cached at stays taken, and the rest
  of the calendar stays open.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :availability
  @moduletag :calendar
  @moduletag :bookings
  @moduletag :integration
  @moduletag :capture_log

  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.CalDAVSyncTestFixtures, only: [caldav_report_xml: 1]
  import Tymeslot.ConfigTestHelpers

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Availability.Offer
  alias Tymeslot.Bookings.Create
  alias Tymeslot.TestMocks

  @path "/calendars/host/personal/"

  setup do
    TestMocks.setup_all_mocks()
    with_scoped_config(:tymeslot, :calendar_module, nil)
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})

    %{user: user, profile: profile} = create_bookable_profile(timezone: "Etc/UTC")

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "caldav",
        base_url: "https://dav.example.com",
        is_active: true,
        calendar_paths: [@path],
        calendar_list: [%{id: @path, path: @path, name: "Personal", selected: true}]
      )

    %{
      user: user,
      profile: profile,
      integration: integration,
      meeting_type: insert(:meeting_type, user: user, duration_minutes: 30),
      date: next_bookable_weekday()
    }
  end

  # The calendar holds a readable event at 10:00 beside the `unreadable` hrefs,
  # whose data is garbled in every answer.
  defp serve(date, unreadable) do
    listing = [
      {@path <> "readable.ics", ical(date)} | Enum.map(unreadable, &{&1, "not a calendar"})
    ]

    ReqTest.stub(:tymeslot_http, fn conn ->
      conn
      |> Conn.put_resp_header("content-type", "application/xml")
      |> Conn.send_resp(207, caldav_report_xml(listing))
    end)
  end

  defp ical(date) do
    day = Date.to_iso8601(date, :basic)

    """
    BEGIN:VCALENDAR
    VERSION:2.0
    BEGIN:VEVENT
    UID:readable
    DTSTART:#{day}T100000Z
    DTEND:#{day}T103000Z
    END:VEVENT
    END:VCALENDAR
    """
  end

  defp cache(ctx, uid, href, time, attrs \\ []) do
    start_at = DateTime.new!(ctx.date, time)

    insert(
      :provider_calendar_event,
      Keyword.merge(
        [
          calendar_integration: ctx.integration,
          provider: "caldav",
          provider_calendar_id: @path,
          uid: uid,
          provider_event_id: href,
          start_at: start_at,
          end_at: DateTime.add(start_at, 30, :minute)
        ],
        attrs
      )
    )
  end

  defp slots(%{profile: profile, date: date}) do
    assert {:ok, slots} =
             Offer.slots_for_date(
               %{profile: profile, user_timezone: "Etc/UTC"},
               Date.to_iso8601(date),
               30
             )

    # The readable event is weighed whatever becomes of the others.
    refute "10:00 AM" in slots
    slots
  end

  defp book(ctx, time) do
    Create.execute(
      %{
        date: ctx.date,
        time: time,
        duration: "30min",
        user_timezone: "Etc/UTC",
        organizer_user_id: ctx.user.id,
        meeting_type_id: ctx.meeting_type.id
      },
      %{"name" => "Ada Attendee", "email" => "ada@example.com", "message" => ""}
    )
  end

  test "its last known time is neither offered nor bookable, and the rest of the day is", ctx do
    href = @path <> "broken.ics"
    cache(ctx, "broken", href, ~T[14:00:00])
    serve(ctx.date, [href])

    slots = slots(ctx)
    refute "2:00 PM" in slots
    assert "12:00 PM" in slots

    assert {:error, :slot_taken} = book(ctx, "14:00")
    assert {:ok, _meeting} = book(ctx, "12:00")
  end

  test "every occurrence of a series counts, however the server spells its href", ctx do
    cache(ctx, "series_1", @path <> "team@work.ics", ~T[12:00:00])
    cache(ctx, "series_2", @path <> "team@work.ics", ~T[14:00:00])
    serve(ctx.date, ["https://dav.example.com" <> @path <> "team%40work.ics"])

    slots = slots(ctx)
    refute "12:00 PM" in slots
    refute "2:00 PM" in slots
  end

  test "a cached event that takes no time, or that the server no longer lists, leaves it free",
       ctx do
    free = @path <> "free.ics"
    cache(ctx, "free", free, ~T[12:00:00], transparency: "transparent")
    cache(ctx, "deleted", @path <> "deleted.ics", ~T[14:00:00])
    serve(ctx.date, [free])

    slots = slots(ctx)
    assert "12:00 PM" in slots
    assert "2:00 PM" in slots
  end

  test "one never cached does not close the calendar", ctx do
    serve(ctx.date, [@path <> "unknown.ics"])

    assert "2:00 PM" in slots(ctx)
  end
end
