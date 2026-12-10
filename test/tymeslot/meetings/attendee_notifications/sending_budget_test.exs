defmodule Tymeslot.Meetings.AttendeeNotifications.SendingBudgetTest do
  @moduledoc """
  Notices about a calendar event go from the platform in the organiser's
  name, so the guests they never invited through Tymeslot (those of an
  event made in another calendar and synced in) are charged to their
  sending budget before anything is sent, and guests they did invite cost
  nothing again.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :meetings
  @moduletag :notifications
  @moduletag :security

  alias Ecto.Changeset
  alias Tymeslot.Meetings.AttendeeNotifications
  alias Tymeslot.Meetings.AttendeeNotifications.Charges
  alias Tymeslot.Meetings.AttendeeNotifications.Worker
  alias Tymeslot.Repo
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Workers.EmailWorker

  setup do
    user = insert(:user, email: "owner@x.com")
    integration = insert(:calendar_integration, user: user)

    # Synced in with no ORGANIZER line, so it counts as the user's own.
    event =
      insert(:provider_calendar_event,
        calendar_integration: integration,
        summary: "Standup",
        attendees: [
          %{"email" => "a@x.com"},
          %{"email" => "B@x.com"},
          %{"email" => "owner@x.com"},
          %{"email" => "no@x.com", "response_status" => "declined"}
        ]
      )

    %{user: user, event: event}
  end

  defp room(user), do: RateLimiter.remaining(:sending_budget_new, user.id)

  defp spend(user, count),
    do: assert(:ok = RateLimiter.consume(:sending_budget_new, user.id, count))

  defp guests(event), do: Enum.map(event.attendees, &%{email: &1["email"]})

  describe "charge/3" do
    test "charges the guests a notice would reach, once", %{user: user, event: event} do
      assert :ok = Charges.charge(event, guests(event), user.id)
      # a@x.com and b@x.com: not the owner, not the guest who declined.
      assert room(user) == 28

      assert :ok = Charges.charge(event, guests(event), user.id)
      assert room(user) == 28
    end

    test "costs nothing for guests the organiser invited through Tymeslot", %{
      user: user,
      event: event
    } do
      invited!(user, ["a@x.com", "b@x.com"])
      before = room(user)

      assert :ok = Charges.charge(event, guests(event), user.id)
      assert room(user) == before
    end

    test "is refused whole when the guests do not fit", %{user: user, event: event} do
      spend(user, 29)

      assert {:error, :sending_limit, message} =
               Charges.charge(event, guests(event), user.id)

      assert message =~ "you can invite 1 more person for now"
      assert room(user) == 1
    end

    test "charges nothing for an event someone else organises", %{user: user, event: event} do
      event = %{event | organiser: %{"email" => "boss@elsewhere.example"}}

      assert :ok = Charges.charge(event, guests(event), user.id)
      assert room(user) == 30
    end
  end

  describe "the send paths" do
    test "a cancellation charges the guests never invited before it is queued", %{
      user: user,
      event: event
    } do
      assert {:ok, :sent} = AttendeeNotifications.event_deleted_confirm(event, user.id, :series)

      assert room(user) == 28

      assert all_enqueued(worker: EmailWorker)
             |> Enum.map(& &1.args["attendee_email"])
             |> Enum.sort() ==
               ["B@x.com", "a@x.com"]
    end

    test "a cancellation whose guests do not fit sends nothing", %{user: user, event: event} do
      spend(user, 29)

      assert {:error, {:sending_limit, _message}} =
               AttendeeNotifications.event_deleted_confirm(event, user.id, :series)

      assert all_enqueued(worker: EmailWorker) == []
    end

    test "a removal notice whose guest does not fit sends nothing", %{user: user, event: event} do
      spend(user, 30)

      assert {:error, {:sending_limit, _message}} =
               AttendeeNotifications.attendees_removed(event, [%{email: "a@x.com"}], user.id)

      assert all_enqueued(worker: EmailWorker) == []
    end

    test "an update of every occurrence whose guests do not fit sends nothing", %{
      user: user,
      event: event
    } do
      spend(user, 29)
      updated = %{event | summary: "Standup, moved"}

      assert {:error, {:sending_limit, _message}} =
               AttendeeNotifications.series_updated_confirm(event, updated, user.id, :all)

      assert all_enqueued(worker: EmailWorker) == []
    end
  end

  describe "the held update" do
    test "reaches only the guests charged by the time it goes out", %{user: user, event: event} do
      assert :ok = Charges.charge(event, guests(event), user.id)

      # A guest a sync adds while the update is held was never charged.
      event
      |> Changeset.change(
        summary: "Standup, renamed",
        attendees: event.attendees ++ [%{"email" => "late@x.com"}]
      )
      |> Repo.update!()

      assert :ok =
               perform_job(Worker, %{
                 "event_id" => event.id,
                 "kind" => "provider_calendar_event",
                 "action" => "update"
               })

      assert [job] = all_enqueued(worker: EmailWorker)
      assert Enum.sort(job.args["attendee_emails"]) == ["B@x.com", "a@x.com"]
    end
  end
end
