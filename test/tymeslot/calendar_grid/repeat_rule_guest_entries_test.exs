defmodule Tymeslot.CalendarGrid.RepeatRuleGuestEntriesTest do
  @moduledoc """
  A single event is given a repeat rule, or a series loses its own, while its
  guests keep the calendar entry they were emailed. What the organiser does
  with it afterwards is carried to the delivered attachment, which must name
  that entry, with a SEQUENCE above the last one the guest was sent.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :notifications
  @moduletag :emails
  @moduletag :integration

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.AttendeeEmailDelivery

  alias Ecto.Changeset
  alias Tymeslot.CalendarGrid.Changes
  alias Tymeslot.Integrations.Calendar.SeriesRuleQueries
  alias Tymeslot.Meetings.AttendeeNotifications
  alias Tymeslot.Meetings.AttendeeNotifications.MovedEntries

  @start ~U[2026-11-03 09:30:00.000000Z]
  @rule "FREQ=WEEKLY;BYDAY=TU"

  setup :verify_on_exit!

  setup do
    with_scoped_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)
    %{user: insert(:user)}
  end

  describe "a single event given a repeat rule" do
    for provider <- ["google", "outlook", "caldav"] do
      test "keeps the revision of its guests' entry on a #{provider} calendar", %{user: user} do
        integration = calendar(user, unquote(provider))
        single = insert_row(integration, "review", %{})
        [invited] = invite(single, user)
        [removed] = remove(single, user)

        first = repeat(single, integration, user)
        [invited_again] = invite(first, user)

        assert Enum.map([invited, removed, invited_again], &elem(&1, 0)) ==
                 ["review", "review", "review"]

        assert elem(invited, 1) < elem(removed, 1)
        assert elem(removed, 1) < elem(invited_again, 1)
      end
    end

    test "after a move to another calendar, still changes the entry the guests hold", %{
      user: user
    } do
      source = calendar(user, "google")
      integration = calendar(user, "google")
      original = insert_row(source, "review", %{})
      [invited] = invite(original, user)

      moved = insert_row(integration, "copy", %{})
      original |> MovedEntries.held(user.id) |> MovedEntries.carry_event(moved)
      first = repeat(moved, integration, user)

      [cancelled] = cancel(first, user)
      assert {"review", sequence} = cancelled
      assert sequence > elem(invited, 1)
    end
  end

  # A calendar server need not name the resource it created the event in.
  test "an event invited to before its id is known keeps the revision once it is", %{user: user} do
    created = user |> calendar("caldav") |> insert_row("review", %{provider_event_id: nil})
    invite(created, user)
    [removed] = remove(created, user)

    synced = created |> Changeset.change(provider_event_id: "/cal/review.ics") |> Repo.update!()

    [invited_again] = invite(synced, user)
    assert elem(invited_again, 1) > elem(removed, 1)
  end

  test "a series that loses its repeat rule keeps the revision of the entry", %{user: user} do
    integration = calendar(user, "google")
    single = insert_row(integration, "review", %{})
    first = repeat(single, integration, user)
    invite(first, user)
    [removed] = remove(first, user)

    # The series' id is the event's again once its host stops it repeating.
    Repo.delete!(first)
    single = insert_row(integration, "review", %{})

    [invited_again] = invite(single, user)
    assert {"review", sequence} = invited_again
    assert sequence > elem(removed, 1)
  end

  defp calendar(user, provider),
    do: insert(:calendar_integration, user: user, provider: provider, calendar_paths: ["/cal/"])

  defp insert_row(integration, uid, attrs) do
    insert_timed_event(
      integration,
      Keyword.merge(
        [
          provider: integration.provider,
          uid: uid,
          provider_event_id: "#{uid}-id",
          start_at: @start,
          end_at: DateTime.add(@start, 1, :hour),
          # An address of the test's own: how often one is emailed is limited.
          attendees: [%{"email" => "guest-#{integration.user_id}@example.com"}],
          sync_state: "synced"
        ],
        Enum.to_list(attrs)
      )
    )
  end

  # The organiser gives the event a repeat rule, and the sync that follows
  # brings the series' first occurrence in its place.
  defp repeat(event, integration, user) do
    expect(Tymeslot.CalendarMock, :update_event, fn _uid, _payload, _context -> :ok end)
    assert {:ok, _updated} = Changes.update_event(user.id, event, %{recurrence_rule: @rule})

    Repo.delete!(event)
    first_occurrence(integration, event.uid, event.provider_event_id)
  end

  defp first_occurrence(%{provider: "caldav"} = integration, uid, href) do
    insert_row(integration, "#{uid}_20261103T093000", %{
      provider_event_id: href,
      recurrence_rule: @rule,
      provider_metadata: %{"uid" => uid},
      raw_ical: """
      BEGIN:VCALENDAR
      VERSION:2.0
      BEGIN:VEVENT
      UID:#{uid}
      DTSTAMP:20261101T090000Z
      DTSTART:20261103T093000Z
      DTEND:20261103T103000Z
      RRULE:#{@rule}
      SUMMARY:Review
      END:VEVENT
      END:VCALENDAR
      """
    })
  end

  defp first_occurrence(integration, uid, master_id) do
    {:ok, _row} =
      SeriesRuleQueries.put(integration.id, master_id, %{
        rule: @rule,
        master_start: @start,
        ical_uid: uid,
        fetched_at: DateTime.utc_now()
      })

    insert_row(integration, "#{uid}_20261103T093000Z", %{
      provider_event_id: "#{master_id}_20261103T093000Z",
      recurring_event_id: master_id,
      recurrence_rule: @rule,
      provider_metadata: %{
        "iCalUID" => uid,
        "type" => "occurrence",
        "originalStart" => DateTime.to_iso8601(@start)
      }
    })
  end

  defp invite(event, user) do
    assert %{added: {:ok, :sent}} =
             AttendeeNotifications.membership_changed(%{event | attendees: []}, event, user.id)

    delivered()
  end

  defp remove(event, user) do
    assert %{removed: {:ok, :sent}} =
             AttendeeNotifications.membership_changed(event, %{event | attendees: []}, user.id)

    delivered()
  end

  defp cancel(event, user) do
    assert {:ok, :sent} = AttendeeNotifications.event_deleted_confirm(event, user.id, :occurrence)
    delivered()
  end

  # The entries, by uid and SEQUENCE, the one queued email changes.
  defp delivered do
    [email] = deliver_all("send_calendar_invitation")
    Repo.delete_all(Oban.Job)
    entry_sequences(email)
  end
end
