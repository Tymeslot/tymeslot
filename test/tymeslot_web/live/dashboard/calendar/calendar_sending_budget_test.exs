defmodule TymeslotWeb.Dashboard.Calendar.CalendarSendingBudgetTest do
  @moduledoc """
  The organiser's sending budget (`Tymeslot.AccountLimits.SendingBudget`) on the
  calendar's three ways of inviting people: an event created with guests, a
  guest invited from the side panel, and a quick-add meeting. Each is
  refused before anything is written or sent once the budget is spent, and
  invitations sent from the calendar spend the budget guests added to a
  booking draw from too.

  The notices about an event synced in from another calendar (Tell guests,
  a delete that tells them, a removal) charge its guests the organiser never
  invited through Tymeslot, and are refused the same way.
  """

  use TymeslotWeb.LiveCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :integration
  @moduletag :calendar
  @moduletag :live

  import Mox
  import Phoenix.LiveView, only: [send_update: 3]
  import Tymeslot.Factory, only: [insert: 2]
  import TymeslotWeb.CalendarSurfaceHelpers

  alias Ecto.Changeset
  alias Tymeslot.AccountLimits.AccountStanding
  alias Tymeslot.AccountLimits.SendingBudget
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Meetings.AttendeeNotifications.Worker
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Workers.CalendarEventDeleteWorker
  alias Tymeslot.Workers.EmailWorker
  alias TymeslotWeb.Dashboard.Calendar.CalendarSurface

  @spent "You have reached your sending limit for invitations. Please try again later."

  setup %{conn: conn} do
    context = owner(conn)
    # The account was made today, so it has a new account's budget: 30 an hour.
    assert AccountStanding.tier(context.user) == :new
    test_pid = self()

    stub(Tymeslot.CalendarMock, :create_event, fn event_data, _context ->
      send(test_pid, {:created, event_data})
      {:ok, CreatedEvent.new(event_data.uid, provider_event_id: "g-" <> event_data.uid)}
    end)

    stub(Tymeslot.CalendarMock, :update_event, fn _uid, payload, _context ->
      send(test_pid, {:provider_update, payload})
      :ok
    end)

    context
  end

  defp spend_budget(user, count),
    do: assert(:ok = RateLimiter.consume(:sending_budget_new, user.id, count))

  defp addresses(count), do: for(n <- 1..count, do: "guest#{n}@example.com")

  defp create(lv, integration, guests) do
    canvas_push(lv, "calendar:create", %{
      "draft" => "d1",
      "title" => "Lunch",
      "start" => "2026-10-15T13:00",
      "end" => "2026-10-15T14:00",
      "all_day" => false,
      "calendar" => "#{integration.id}:work",
      "location" => nil,
      "free" => false,
      "guests" => guests
    })
  end

  defp open_panel(conn, event) do
    {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
    canvas_push(lv, "calendar:edit", %{"id" => "event-#{event.id}"})
    lv
  end

  defp invite(lv, email),
    do: lv |> form("#calendar-panel-guest-form") |> render_submit(%{"email" => email})

  defp no_invitation_queued,
    do: refute_enqueued(worker: EmailWorker, args: %{"action" => "send_calendar_invitation"})

  describe "an event created with guests" do
    test "is refused once its guests do not fit, and nothing is written or sent", %{
      conn: conn,
      user: user,
      integration: integration
    } do
      spend_budget(user, 29)
      {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")

      create(lv, integration, ["anna@example.com", "ben@example.com"])

      assert_reply(lv, %{
        accepted: false,
        error:
          "That would pass your sending limit for invitations: you can invite 1 more person for now."
      })

      refute_receive {:created, _event_data}, 100
      no_invitation_queued()
    end

    test "spends the budget guests added to a booking draw from", %{
      conn: conn,
      user: user,
      integration: integration
    } do
      {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")

      create(lv, integration, addresses(25))
      assert_reply(lv, %{accepted: true})
      assert_receive {:created, %{attendees: attendees}}
      assert length(attendees) == 25
      assert_push_event(lv, "calendar:events", %{reset: true})

      meeting =
        insert(:meeting,
          organizer_user_id: user.id,
          organizer_email: user.email,
          start_time: DateTime.add(now(), 2, :day),
          end_time: DateTime.add(now(), 2 * 24 * 60 + 30, :minute)
        )

      six = for n <- 1..6, do: "colleague#{n}@example.com"

      assert {:error, {:sending_limit, message}} =
               Guests.invite_for_organizer(meeting.id, user.id, six)

      assert message =~ "you can invite 5 more people for now"
      assert GuestQueries.list_for_meeting(meeting.id) == []

      refute_enqueued(
        worker: EmailWorker,
        args: %{"action" => "send_guest_invitations", "meeting_id" => meeting.id}
      )

      assert {:ok, [_one, _two, _three, _four, _five]} =
               Guests.invite_for_organizer(meeting.id, user.id, Enum.take(six, 5))
    end
  end

  describe "a guest invited from the side panel" do
    setup %{conn: conn, integration: integration} do
      review = event(integration, "work", "Design review", ~U[2026-10-14 09:00:00Z], 60)
      %{lv: open_panel(conn, review)}
    end

    test "is refused once the budget is spent, and nothing is written or sent", %{
      lv: lv,
      user: user
    } do
      spend_budget(user, 30)

      invite(lv, "grace@example.com")

      assert has_element?(lv, "#app-flash-group", @spent)
      refute_receive {:provider_update, _payload}, 100
      no_invitation_queued()
    end

    test "is refused when the address has had its invitations from other accounts", %{
      lv: lv,
      user: user
    } do
      for _n <- 1..5 do
        sender = insert(:user, onboarding_completed_at: now())
        assert :ok = SendingBudget.charge(sender.id, ["grace@example.com"])
      end

      invite(lv, "grace@example.com")

      assert has_element?(
               lv,
               "#app-flash-group",
               "grace@example.com has been sent too many invitations recently."
             )

      refute_receive {:provider_update, _payload}, 100
      no_invitation_queued()
      assert RateLimiter.remaining(:sending_budget_new, user.id) == 30
    end
  end

  describe "a quick-add meeting" do
    test "is refused once its guests do not fit, and nothing is booked", %{
      conn: conn,
      user: user,
      integration: integration
    } do
      spend_budget(user, 29)
      {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
      open_meeting_draft(lv, integration)
      tick_meeting(lv)
      trace_surface(lv)

      book_meeting(lv)

      assert has_element?(
               lv,
               "#calendar-panel [role=status]",
               "you can invite 1 more person for now"
             )

      refute_receive {:trace, _pid, :receive,
                      {:execute_create_ad_hoc_meeting, _request, _params}},
                     100

      assert Repo.all(MeetingSchema) == []
    end
  end

  describe "notices about an event synced in from another calendar" do
    setup %{integration: integration} do
      # Made in another calendar app with two guests, so the platform never
      # invited them; no ORGANIZER line, so the event counts as the user's.
      standup =
        event(integration, "work", "Standup", ~U[2026-10-14 09:00:00Z], 30,
          attendees: [%{"email" => "ada@example.com"}, %{"email" => "ben@example.com"}]
        )

      %{standup: standup}
    end

    defp change_and_tell(lv, standup) do
      standup |> Changeset.change(location: "Room 9") |> Repo.update!()
      send_update(lv.pid, CalendarSurface, id: "calendar", action: :events_updated)
      send_update(lv.pid, CalendarSurface, id: "calendar", action: :reload)
      lv |> element("#calendar-panel-tell-guests") |> render_click()
    end

    test "Tell guests charges the guests once and is refused when they do not fit", %{
      conn: conn,
      user: user,
      standup: standup
    } do
      spend_budget(user, 29)
      lv = open_panel(conn, standup)

      change_and_tell(lv, standup)

      assert has_element?(lv, "#app-flash-group", "you can invite 1 more person for now")
      refute_enqueued(worker: Worker)
      assert RateLimiter.remaining(:sending_budget_new, user.id) == 1
    end

    test "Tell guests costs nothing for guests invited through Tymeslot", %{
      conn: conn,
      user: user,
      standup: standup
    } do
      invited!(user, standup, ["ada@example.com", "ben@example.com"])
      spend_budget(user, 28)
      lv = open_panel(conn, standup)

      change_and_tell(lv, standup)

      assert has_element?(lv, "#calendar-toast", "Guests will get an update.")
      assert_enqueued(worker: Worker, args: %{"event_id" => standup.id, "action" => "update"})
      assert RateLimiter.remaining(:sending_budget_new, user.id) == 0
    end

    test "a delete that tells the guests is refused when they do not fit, and nothing goes", %{
      conn: conn,
      user: user,
      standup: standup
    } do
      spend_budget(user, 29)
      {:ok, lv, _html} = live(conn, ~p"/dashboard/calendar")
      canvas_push(lv, "calendar:delete", %{"id" => "event-#{standup.id}"})
      assert has_element?(lv, "#calendar-delete-confirm", "It has 2 guests.")

      lv |> element("#calendar-delete-notify") |> render_click()

      assert has_element?(lv, "#app-flash-group", "you can invite 1 more person for now")
      refute_enqueued(worker: CalendarEventDeleteWorker)
      assert Repo.reload(standup)
    end

    test "removing a guest never invited is refused once the budget is spent", %{
      conn: conn,
      user: user,
      standup: standup
    } do
      spend_budget(user, 30)
      lv = open_panel(conn, standup)

      lv
      |> element(~s|#calendar-panel-guests button[phx-value-email="ada@example.com"]|)
      |> render_click()

      lv |> element("#calendar-remove-guest-confirm") |> render_click()

      assert has_element?(lv, "#app-flash-group", @spent)
      refute_receive {:provider_update, _payload}, 100
      refute_enqueued(worker: EmailWorker)
    end
  end
end
