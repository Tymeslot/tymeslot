defmodule TymeslotWeb.Journeys.SharedAddressRepairJourneyTest do
  @moduledoc """
  A visitor of a host two of whose meeting types were saved with one address:
  after the repair, each card on the booking page books its own type, and the
  shared link still leads where it did.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :meeting_types
  @moduletag :scheduling
  @moduletag :integration

  import Mox
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]
  import Tymeslot.Factory

  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.AddressRepair
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.ThemeTestMatrix

  @theme hd(ThemeTestMatrix.registered())

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_email_mocks()
    TestMocks.setup_subscription_mocks()

    Tymeslot.CalendarMock
    |> stub(:get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)
    |> stub(:get_booking_integration_info, fn _user_id -> {:error, :no_integration} end)

    %{user: user, profile: profile} =
      seed_booking_account(@theme.id, "shared-address-host", "Etc/UTC")

    [first] = MeetingTypes.get_all_meeting_types(user.id)
    second = insert(:meeting_type, user: user, name: "Quick: Chat", sort_order: 50)

    %{user: user, profile: profile, first: first, second: second}
  end

  defp book(conn, path, meeting_type, user) do
    {:ok, view, _html} = live(conn, "/#{path}?timezone=Etc/UTC")

    BookingDriver.book(view,
      meeting_type: meeting_type,
      attendee: %{name: "Ada Lovelace", email: "ada-shared@example.com"}
    )

    Repo.get_by!(MeetingSchema, organizer_user_id: user.id)
  end

  @tag :capture_log
  test "the second type's card books the second type", %{conn: conn} = ctx do
    assert MeetingTypes.effective_slug(ctx.second) == MeetingTypes.effective_slug(ctx.first)

    assert %{moved: 1} = AddressRepair.run()

    link = Repo.reload!(ctx.second).slug
    meeting = book(conn, ctx.profile.username, link, ctx.user)
    assert meeting.meeting_type_id == ctx.second.id
  end

  @tag :capture_log
  test "the shared link still books the type it did", %{conn: conn} = ctx do
    AddressRepair.run()

    meeting = book(conn, "#{ctx.profile.username}/quick-chat", "quick-chat", ctx.user)
    assert meeting.meeting_type_id == ctx.first.id
  end
end
