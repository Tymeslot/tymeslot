defmodule Tymeslot.FreeBusy.BookingsTest do
  @moduledoc """
  The organiser's own bookings in their published free/busy feed, whether or
  not a calendar holds a copy of them, and in the busy time they are shown
  themselves (`Tymeslot.Polls.HostAvailability`).
  """
  use Tymeslot.DataCase, async: true

  @moduletag :availability
  @moduletag :bookings

  import Tymeslot.Factory

  alias Tymeslot.FreeBusy
  alias Tymeslot.Polls.HostAvailability

  @from ~U[2030-06-01 00:00:00Z]
  @to ~U[2030-07-31 00:00:00Z]
  @nine ~U[2030-06-03 09:00:00Z]
  @noon ~U[2030-06-03 12:00:00Z]

  setup do
    profile = insert(:profile, timezone: "Etc/UTC")
    %{profile: profile, user: profile.user}
  end

  defp book(user, attrs \\ []) do
    insert(
      :meeting,
      Keyword.merge(
        [organizer_user_id: user.id, start_time: @nine, end_time: DateTime.add(@nine, 1, :hour)],
        attrs
      )
    )
  end

  # The copy of `meeting` a sync cached, at `start`.
  defp mirror(meeting, integration, start, attrs \\ []) do
    insert(
      :provider_calendar_event,
      Keyword.merge(
        [
          calendar_integration: integration,
          provider: integration.provider,
          uid: "ical-of-the-provider",
          provider_event_id: meeting.provider_event_id,
          start_at: start,
          end_at: DateTime.add(start, 1, :hour)
        ],
        attrs
      )
    )
  end

  defp google(user), do: insert(:calendar_integration, user: user, provider: "google")

  # The starts the feed publishes, one for each period.
  defp published(profile) do
    {:ok, feed} = FreeBusy.feed(profile, now: @from)

    ~r/FREEBUSY;FBTYPE=BUSY:(\S+)\/\S+/
    |> Regex.scan(feed, capture: :all_but_first)
    |> List.flatten()
  end

  defp shown(user), do: HostAvailability.for_window(user.id, @from, @to).busy

  test "a booking is busy time for a host with no calendar connected", %{
    profile: profile,
    user: user
  } do
    book(user)

    assert published(profile) == ["20300603T090000Z"]
    assert shown(user) == [{@nine, ~U[2030-06-03 10:00:00Z]}]
  end

  test "somebody else's booking is not", %{profile: profile} do
    book(insert(:user))

    assert published(profile) == []
  end

  test "a booking not yet written to the calendar is published beside its events", ctx do
    insert(:provider_calendar_event,
      calendar_integration: google(ctx.user),
      start_at: @noon,
      end_at: DateTime.add(@noon, 1, :hour)
    )

    book(ctx.user)

    assert Enum.sort(published(ctx.profile)) == ["20300603T090000Z", "20300603T120000Z"]
  end

  test "a booking and its copy on the calendar are one busy period", ctx do
    ctx.user |> book(provider_event_id: "evt-1") |> mirror(google(ctx.user), @nine)

    assert published(ctx.profile) == ["20300603T090000Z"]
  end

  # Until the sync has settled which of the two times holds, only one of them
  # may be taken: the booking's, as on the booking page.
  test "a copy moved in the calendar does not make two times busy", ctx do
    ctx.user |> book(provider_event_id: "evt-1") |> mirror(google(ctx.user), @noon)

    assert published(ctx.profile) == ["20300603T090000Z"]
  end

  test "a booking counts although its copy sits on a calendar that does not block", ctx do
    integration =
      insert(:calendar_integration,
        user: ctx.user,
        provider: "google",
        calendar_list: [
          %{id: "work", selected: true},
          %{id: "bookings", selected: true, blocks_availability: false}
        ]
      )

    ctx.user
    |> book(provider_event_id: "evt-1")
    |> mirror(integration, @nine, provider_calendar_id: "bookings")

    assert published(ctx.profile) == ["20300603T090000Z"]
  end

  describe "a booking shown as free on the calendar" do
    test "is left out before it reaches the calendar and after", ctx do
      meeting = book(ctx.user, show_as_free: true, provider_event_id: "evt-1")
      assert published(ctx.profile) == []

      mirror(meeting, google(ctx.user), @nine, transparency: "transparent")

      assert published(ctx.profile) == []
      assert shown(ctx.user) == []
    end

    test "is left out with a copy the calendar counts as busy", ctx do
      ctx.user
      |> book(show_as_free: true, provider_event_id: "evt-1")
      |> mirror(google(ctx.user), @nine)

      assert published(ctx.profile) == []
    end
  end

  describe "the state of a booking" do
    for {status, attrs} <- [
          confirmed: [],
          pending: [],
          awaiting_approval: [],
          awaiting_payment: [],
          awaiting_verification: [verification_deadline_at: ~U[2030-06-01 01:00:00Z]]
        ] do
      test "#{status} takes its time in the feed", ctx do
        book(ctx.user, [status: unquote(status)] ++ unquote(Macro.escape(attrs)))

        assert published(ctx.profile) == ["20300603T090000Z"]
      end
    end

    for {what, attrs} <- [
          {"cancelled or declined", [status: :cancelled]},
          {"a request or hold that expired", [status: :expired]},
          {"waiting for the guest to pick a new time",
           [status: :confirmed, reschedule_requested_at: ~U[2030-05-31 09:00:00Z]]}
        ] do
      test "#{what} leaves its time free", ctx do
        book(ctx.user, unquote(Macro.escape(attrs)))

        assert published(ctx.profile) == []
      end
    end

    # The bookings list and the calendar hide these from the host, so busy time
    # there would have no explanation.
    test "a time held for payment or verification is not shown to the host as busy", ctx do
      book(ctx.user, status: :awaiting_payment)

      book(ctx.user,
        status: :awaiting_verification,
        verification_deadline_at: ~U[2030-06-01 01:00:00Z],
        start_time: @noon,
        end_time: DateTime.add(@noon, 1, :hour)
      )

      assert length(published(ctx.profile)) == 2
      assert shown(ctx.user) == []
    end
  end

  test "a group session with seats left is busy time, once however many joined", ctx do
    session =
      insert(:group_meeting,
        organizer_user_id: ctx.user.id,
        start_time: @nine,
        end_time: DateTime.add(@nine, 1, :hour)
      )

    insert(:participant, meeting: session)
    insert(:participant, meeting: session)

    assert published(ctx.profile) == ["20300603T090000Z"]
  end

  test "every session of a series is busy time, without the buffers around it", ctx do
    type =
      insert(:meeting_type, user: ctx.user, buffer_before_minutes: 15, buffer_after_minutes: 15)

    for week <- 0..2 do
      start = DateTime.add(@nine, 7 * week, :day)

      book(ctx.user,
        meeting_type_id: type.id,
        start_time: start,
        end_time: DateTime.add(start, 1, :hour)
      )
    end

    {:ok, ics} = FreeBusy.feed(ctx.profile, now: @from)

    for period <- ~w(20300603T090000Z/20300603T100000Z 20300610T090000Z/20300610T100000Z
                     20300617T090000Z/20300617T100000Z) do
      assert ics =~ "FREEBUSY;FBTYPE=BUSY:#{period}\r\n"
    end

    assert length(published(ctx.profile)) == 3
  end
end
