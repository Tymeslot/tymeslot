defmodule TymeslotWeb.Dashboard.MeetingSettings.OneOffEventsListTest do
  @moduledoc """
  One-off group events (`Tymeslot.MeetingTypes.OneOffEvents`) on the meeting
  settings page: listed apart from the meeting types with their seats and
  booking link, the link not offered while guests cannot book, deleted with
  their session cancelled and everyone who signed up told, and shown without
  a link once cancelled.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :meeting_types
  @moduletag :live

  import Tymeslot.AuthTestHelpers
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Plug.Test
  alias Tymeslot.AppEnv
  alias Tymeslot.Features.DefaultAccessChecker
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.MeetingTypes.OneOffEvents
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  defmodule DenyPaymentsChecker do
    @behaviour Tymeslot.Features.CheckerBehaviour

    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, :meeting_payments), do: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: :ok
  end

  setup %{conn: conn} do
    TestMocks.setup_all_mocks()
    user = insert(:user, onboarding_completed_at: DateTime.utc_now())
    insert(:profile, user: user, username: "trainer", timezone: "Etc/UTC")
    venue = insert(:venue, user: user, name: "Main Hall")
    # People book a group event on the public page, which needs a calendar.
    insert(:calendar_integration, user: user, is_active: true)
    conn = conn |> Test.init_test_session(%{}) |> fetch_session() |> log_in_user(user)

    starts_at = DateTime.new!(Date.add(Date.utc_today(), 10), ~T[18:00:00], "Etc/UTC")

    {:ok, %{meeting_type: event}} =
      OneOffEvents.create(%{
        user_id: user.id,
        name: "Introduction to X",
        starts_at: starts_at,
        duration_minutes: 90,
        max_participants: 12,
        location: {:venue, venue.id}
      })

    insert(:meeting_type, user: user, name: "Strategy Session")
    {:ok, conn: conn, user: user, event: event}
  end

  test "lists the event apart from the meeting types, with its seats and link", %{
    conn: conn,
    event: event
  } do
    {:ok, lv, _html} = live(conn, ~p"/dashboard/meeting-settings")
    html = render(lv)

    sortable = html |> Floki.parse_document!() |> Floki.find("#meeting-types-sortable-list")
    assert Floki.text(sortable) =~ "Strategy Session"
    refute Floki.text(sortable) =~ "Introduction to X"

    [row] = html |> Floki.parse_document!() |> Floki.find(~s{[data-testid="event-row"]})

    # Laid out as a meeting type card: the name as the card's title.
    assert [title] = Floki.find(row, "h2")
    assert Floki.text(title) =~ "Introduction to X"
    assert Floki.text(row) =~ "Registration open"
    assert Floki.text(row) =~ "0/12 seats taken"

    assert [link] = Floki.attribute(row, "#copy-event-link-#{event.id}", "data-copy-text")
    assert link =~ "/trainer/introduction-to-x"
  end

  test "counts the people signed up, not the seats held for bookers still paying", %{
    conn: conn,
    event: event
  } do
    [session] = PlannedSessions.list(event)
    insert(:participant, meeting: session, email: "ada@example.com")
    insert(:seat_hold, meeting: session, seats: 2, email: "paying@example.com")

    {:ok, lv, _html} = live(conn, ~p"/dashboard/meeting-settings")

    [row] =
      lv |> render() |> Floki.parse_document!() |> Floki.find(~s{[data-testid="event-row"]})

    assert Floki.text(row) =~ "1/12 seats taken"
  end

  test "deleting the event cancels its session and tells who signed up", %{
    conn: conn,
    event: event
  } do
    [session] = PlannedSessions.list(event)
    insert(:participant, meeting: session, email: "ada@example.com")

    {:ok, lv, _html} = live(conn, ~p"/dashboard/meeting-settings")

    lv
    |> element("[phx-click='show_delete_modal'][phx-value-id='#{event.id}']")
    |> render_click()

    assert render(lv) =~ "The 1 person who signed up is told by email."

    lv
    |> element("#delete-meeting-type-modal button", "Delete Meeting Type")
    |> render_click()

    assert Repo.get(MeetingTypeSchema, event.id) == nil
    assert Repo.get!(MeetingSchema, session.id).status == :cancelled
  end

  test "shows a cancelled event without its link", %{conn: conn, event: event, user: user} do
    [session] = PlannedSessions.list(event)
    {:ok, _cancelled} = PlannedSessions.cancel(session, user.id)

    {:ok, lv, _html} = live(conn, ~p"/dashboard/meeting-settings")

    [row] =
      lv |> render() |> Floki.parse_document!() |> Floki.find(~s{[data-testid="event-row"]})

    assert Floki.text(row) =~ "Cancelled"
    assert Floki.find(row, "#copy-event-link-#{event.id}") == []
  end

  describe "the link of an event guests cannot book" do
    test "is not offered while the host may take no group bookings, and says why", ctx do
      assigns = AppEnv.get_env(:tymeslot, :feature_assigns, [])

      with_scoped_config(
        :tymeslot,
        :feature_assigns,
        Keyword.put(assigns, :group_bookings_allowed, false)
      )

      {:ok, lv, _html} = live(ctx.conn, ~p"/dashboard/meeting-settings")

      assert unavailable_reason(lv, "#copy-event-link-#{ctx.event.id}") =~
               "Group bookings are not included in your current plan, so this event"
    end

    test "is not offered while a priced event's host cannot take payments", ctx do
      with_scoped_config(:tymeslot,
        feature_access_checker: DefaultAccessChecker,
        meeting_payments_enabled: true
      )

      price!(ctx.event)
      button = "#copy-event-link-#{ctx.event.id}"

      {:ok, lv, _html} = live(ctx.conn, ~p"/dashboard/meeting-settings")
      assert unavailable_reason(lv, button) =~ "until payments are reconnected"

      # The editor offers the same link.
      lv |> element("#meeting-type-row-edit-#{ctx.event.id}") |> render_click()

      assert unavailable_reason(lv, "#copy-booking-link-#{ctx.event.id}") =~
               "until payments are reconnected"

      refute render(lv) =~ "Anyone with this link can book"

      insert(:connect_account, user: ctx.user, default_currency: "eur", charges_enabled: true)
      {:ok, lv, _html} = live(ctx.conn, ~p"/dashboard/meeting-settings")
      assert has_element?(lv, "#{button}[data-copy-text]:not([aria-disabled])")
    end

    test "names the plan when that leaves out payments", ctx do
      with_scoped_config(:tymeslot, :feature_access_checker, DenyPaymentsChecker)
      insert(:connect_account, user: ctx.user, default_currency: "eur", charges_enabled: true)
      price!(ctx.event)

      {:ok, lv, _html} = live(ctx.conn, ~p"/dashboard/meeting-settings")

      assert unavailable_reason(lv, "#copy-event-link-#{ctx.event.id}") =~
               "Meeting payments are not included in your current plan, so this event"
    end
  end

  test "an event whose registration has closed keeps its link", %{
    conn: conn,
    event: event,
    user: user
  } do
    [session] = PlannedSessions.list(event)

    {:ok, _closed} =
      PlannedSessions.set_registration_close(
        session,
        user.id,
        DateTime.add(DateTime.utc_now(:second), -60)
      )

    {:ok, lv, _html} = live(conn, ~p"/dashboard/meeting-settings")

    assert has_element?(lv, "[data-testid='event-row']", "Registration closed")
    assert has_element?(lv, "#copy-event-link-#{event.id}[data-copy-text]:not([aria-disabled])")
  end

  defp price!(event),
    do: event |> Changeset.change(payment_required: true, price_cents: 5000) |> Repo.update!()

  # What a copy button that copies nothing tells the host: it stays focusable,
  # described by the tooltip that names the reason.
  defp unavailable_reason(lv, button) do
    assert has_element?(lv, "#{button}[aria-disabled='true']:not([disabled])")
    refute has_element?(lv, "#{button}[data-copy-text]")
    refute has_element?(lv, "#{button}[phx-click]")

    [described_by] =
      lv
      |> element(button)
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.attribute("aria-describedby")

    lv |> element("##{described_by}") |> render()
  end
end
