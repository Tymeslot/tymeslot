defmodule Tymeslot.Meetings.AttendeeNotifications.LateGuestsTest do
  @moduledoc """
  A guest invited to an event after its first update email is told of the
  changes that follow, like those who were on it all along, and hears of
  nothing twice.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :notifications
  @moduletag :integration

  alias Ecto.Changeset
  alias Tymeslot.Meetings.AttendeeNotifications
  alias Tymeslot.Meetings.AttendeeNotifications.ChangeNotice
  alias Tymeslot.Meetings.AttendeeNotifications.LastNotifiedState
  alias Tymeslot.Meetings.AttendeeNotifications.Worker
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.EmailWorker

  @start ~U[2027-03-01 10:00:00.000000Z]

  setup do
    user = insert(:user)
    integration = insert(:calendar_integration, user: user, provider: "google")

    # Addresses of the test's own: how often one is emailed is limited.
    [ann, ben] = for name <- ["ann", "ben"], do: "#{name}-#{user.id}@example.com"

    event =
      insert(:provider_calendar_event,
        calendar_integration: integration,
        provider: "google",
        summary: "Review",
        location: "",
        description: "",
        start_at: @start,
        end_at: DateTime.add(@start, 1, :hour),
        attendees: [%{"email" => ann}],
        ical_sequence: 1,
        last_notified_state:
          LastNotifiedState.serialise(
            %{
              title: "Review",
              starts_at: @start,
              ends_at: DateTime.add(@start, 1, :hour),
              location: "",
              description: ""
            },
            [%{email: ann}]
          )
      )

    %{user: user, event: event, ann: ann, ben: ben}
  end

  test "is told of the next change", %{user: user, event: event, ann: ann, ben: ben} do
    event = change_guests(event, [ann, ben], user)
    assert tell(edited(event, location: "Room 4")) == [ann, ben]
    assert tell(edited(event, location: "Room 5")) == [ann, ben]
  end

  test "is told of the next change when removed and invited again", ctx do
    %{user: user, event: event, ann: ann, ben: ben} = ctx

    event =
      event
      |> change_guests([ann, ben], user)
      |> change_guests([ann], user)

    assert tell(edited(event, location: "Room 4")) == [ann]

    event = change_guests(event, [ann, ben], user)
    assert tell(edited(event, location: "Room 5")) == [ann, ben]
  end

  test "is not told of a change their invitation already stated", ctx do
    %{user: user, event: event, ann: ann, ben: ben} = ctx

    event = event |> edited(location: "Room 4") |> change_guests([ann, ben], user)
    assert tell(event) == [ann]

    assert tell(edited(event, location: "Room 5")) == [ann, ben]
  end

  test "counts as told only once the invitation is on its way", ctx do
    %{user: user, event: event, ann: ann, ben: ben} = ctx
    with_ben = edited(event, attendees: guests([ann, ben]))

    JobRefusal.refuse_inserts(JobRefusal.worker(EmailWorker))

    assert %{added: {:error, _reason}} =
             AttendeeNotifications.membership_changed(event, with_ben, user.id)

    assert Repo.reload!(event).last_notified_state == event.last_notified_state
  end

  test "is not told of it either on an event nobody was told a change of", ctx do
    %{user: user, event: event, ann: ann, ben: ben} = ctx

    event =
      event
      |> edited(last_notified_state: %{}, location: "Room 4")
      |> change_guests([ann, ben], user)

    # Ann was never told anything, and is told the event as it is.
    assert LastNotifiedState.empty?(Repo.reload!(event).last_notified_state)
    assert tell(event) == [ann]

    assert tell(edited(event, location: "Room 5")) == [ann, ben]
  end

  # A sync leaves the notes of an Exchange event out, so the cached row lacks
  # those the invitation stated.
  test "is not told of the notes of an Exchange event again", ctx do
    %{user: user, event: event, ann: ann, ben: ben} = ctx
    with_notes = Map.put(event.last_notified_state, "description", "Agenda")

    event =
      event
      |> edited(provider: "exchange", last_notified_state: with_notes, location: "Room 4")
      |> change_guests([ann, ben], user)

    assert tell(event) == [ann]
    assert tell(edited(event, description: "New agenda")) == [ann, ben]
  end

  test "is told by an update that read the event before the invitation went out", ctx do
    %{user: user, event: event, ann: ann, ben: ben} = ctx
    before = event.last_notified_state

    event = event |> change_guests([ann, ben], user) |> edited(location: "Room 4")
    invited_guests!(event)
    Repo.delete_all(Oban.Job)

    read_before = %{Repo.preload(event, :calendar_integration) | last_notified_state: before}

    assert {:ok, :ok} =
             Repo.transaction(fn -> ChangeNotice.send(read_before, nil, :cached_row) end)

    assert [%{args: %{"attendee_emails" => told}}] = all_enqueued(worker: EmailWorker)
    assert Enum.sort(told) == [ann, ben]
    assert Repo.reload!(event).last_notified_state["attendees"] == [ann, ben]
  end

  defp guests(addresses), do: Enum.map(addresses, &%{"email" => &1})

  defp edited(event, changes),
    do: event |> Repo.reload!() |> Changeset.change(changes) |> Repo.update!()

  # A write of the guest list the calendar accepted.
  defp change_guests(event, addresses, user) do
    updated = edited(event, attendees: guests(addresses))
    AttendeeNotifications.membership_changed(event, updated, user.id)
    updated
  end

  # Whom "Tell guests" emails about the event as it is now.
  defp tell(event) do
    invited_guests!(event)
    Repo.delete_all(Oban.Job)

    args = %{"event_id" => event.id, "kind" => "provider_calendar_event", "action" => "update"}
    assert :ok = perform_job(Worker, args)

    [worker: EmailWorker]
    |> all_enqueued()
    |> Enum.flat_map(& &1.args["attendee_emails"])
    |> Enum.sort()
  end
end
