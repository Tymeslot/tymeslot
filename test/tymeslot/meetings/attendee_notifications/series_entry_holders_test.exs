defmodule Tymeslot.Meetings.AttendeeNotifications.SeriesEntryHoldersTest do
  @moduledoc """
  Which guests an email about every occurrence of a series changes a date for,
  once a date was emailed about to one of them alone, followed to the
  delivered attachment (`Tymeslot.Test.AttendeeEmailDelivery`).
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :integration
  @moduletag :meetings
  @moduletag :notifications
  @moduletag :emails

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.AttendeeEmailDelivery

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar.SeriesRuleQueries
  alias Tymeslot.Meetings.AttendeeNotifications
  alias Tymeslot.Meetings.AttendeeNotifications.Worker
  alias Tymeslot.SendingBudgetHelpers
  alias Tymeslot.Workers.EmailWorker

  @first ~U[2026-11-03 09:30:00.000000Z]
  @second ~U[2026-11-10 09:30:00.000000Z]
  @third ~U[2026-11-17 09:30:00.000000Z]

  # Ann and Ben were invited to the whole series; `date` is emailed about
  # apart from it.
  setup do
    with_scoped_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)

    user = insert(:user, name: "Olive Organiser")
    integration = insert(:calendar_integration, user: user, provider: "google")
    cache_rule(integration)

    guests = [%{"email" => "ann@example.com"}, %{"email" => "ben@example.com"}]
    original = google_occurrence(integration, @second, guests)
    date = google_occurrence(integration, @third, guests)

    %{user: user, original: original, date: date, date_uid: "series-g_20261117T093000Z"}
  end

  test "an edit of every occurrence gives nobody a date a guest was removed from",
       %{user: user} = context do
    without_ben(context.date, user)

    emails = edit_all(context.original, user)

    assert entry_uids(emails["ben@example.com"]) == ["series-g_20261110T093000Z", "series-g"]
    assert entry_uids(emails["ann@example.com"]) == ["series-g_20261110T093000Z", "series-g"]
  end

  test "an edit of every occurrence moves a date the others still hold, for them alone",
       %{user: user, date_uid: date_uid} = context do
    context.date |> moved() |> SendingBudgetHelpers.invited_guests!()
    assert :ok = perform_job(Worker, update_args(context.date))
    clear_jobs()
    without_ben(Repo.reload!(context.date), user)

    emails = edit_all(context.original, user)

    refute date_uid in entry_uids(emails["ben@example.com"])
    assert date_uid in entry_uids(emails["ann@example.com"])
  end

  test "an edit of every occurrence moves the date of a guest invited back, above the cancellation",
       %{user: user, date_uid: date_uid} = context do
    cancelled = without_ben(context.date, user)

    assert {:ok, :sent} =
             AttendeeNotifications.attendees_added(
               context.date,
               [%{email: "ben@example.com"}],
               user.id
             )

    [invitation] = deliver_all("send_calendar_invitation")
    assert [{^date_uid, invited}] = entry_sequences(invitation)
    assert invited > cancelled
    clear_jobs()

    emails = edit_all(context.original, user)

    assert {_uid, moved} = List.keyfind(entry_sequences(emails["ben@example.com"]), date_uid, 0)
    assert moved > invited
    refute date_uid in entry_uids(emails["ann@example.com"])
  end

  test "an edit of every occurrence leaves the first date with the guests still invited to it",
       %{user: user} = context do
    context.original.calendar_integration
    |> google_occurrence(@first, context.original.attendees)
    |> without_ben(user)

    emails = edit_all(context.original, user)

    assert entry_uids(emails["ben@example.com"]) == ["series-g_20261110T093000Z"]
    assert entry_uids(emails["ann@example.com"]) == ["series-g_20261110T093000Z", "series-g"]
  end

  test "cancelling the series leaves out a date nobody holds any more",
       %{user: user, date: date, original: original} do
    without_ben(date, user)

    assert {:ok, :sent} = AttendeeNotifications.event_deleted_confirm(original, user.id, :series)

    for email <- deliver_all("send_calendar_invitation"),
        do: assert(entry_uids(email) == ["series-g_20261110T093000Z", "series-g"])
  end

  test "cancelling the series removes a date from the guests who hold it alone",
       %{user: user, date: date, date_uid: date_uid, original: original} do
    date |> moved() |> SendingBudgetHelpers.invited_guests!()
    assert :ok = perform_job(Worker, update_args(date))
    clear_jobs()
    without_ben(Repo.reload!(date), user)

    # The calendar may spell a guest's address with capitals.
    original =
      original
      |> Changeset.change(
        attendees: [%{"email" => "Ann@example.com"}, %{"email" => "Ben@example.com"}]
      )
      |> Repo.update!()

    assert {:ok, :sent} = AttendeeNotifications.event_deleted_confirm(original, user.id, :series)

    emails =
      Map.new(deliver_all("send_calendar_invitation"), fn %{to: [{_name, to}]} = email ->
        {String.downcase(to), entry_uids(email)}
      end)

    assert date_uid in emails["ann@example.com"]
    refute date_uid in emails["ben@example.com"]
  end

  test "cancelling the series from a date reaches a guest who was taken off that date",
       %{user: user, date: date, date_uid: date_uid, original: original} do
    date |> moved() |> SendingBudgetHelpers.invited_guests!()
    assert :ok = perform_job(Worker, update_args(date))
    clear_jobs()
    without_ben(original, user)

    assert {:ok, :sent} =
             AttendeeNotifications.event_deleted_confirm(
               Repo.reload!(original),
               user.id,
               :series
             )

    emails = deliver_all("send_calendar_invitation")
    assert date_uid in (emails |> Enum.find(&sent_to?(&1, "ben@example.com")) |> entry_uids())
  end

  describe "an edit of every occurrence made from a date a guest was taken off" do
    setup %{user: user, date: date, original: original} do
      date |> moved() |> SendingBudgetHelpers.invited_guests!()
      assert :ok = perform_job(Worker, update_args(date))
      clear_jobs()
      without_ben(original, user)

      %{original: Repo.reload!(original)}
    end

    test "tells them of the dates they are still on, and not of that one",
         %{user: user, date: date, date_uid: date_uid, original: original} do
      own_uid = original.uid
      emails = tell_all(original, user)

      assert [ben] = emails["ben@example.com"]
      assert [ann] = emails["ann@example.com"]

      assert %{^date_uid => told} = entry_starts(ben)
      assert told == DateTime.add(date.start_at, 1, :hour)
      refute own_uid in entry_uids(ben)
      refute ben.html_body =~ "10 November"
      assert own_uid in entry_uids(ann)
      assert date_uid in entry_uids(ann)
    end

    test "sends every entry above the one they hold", %{user: user, original: original} do
      [first] = tell_all(original, user)["ben@example.com"]
      clear_jobs()
      [second] = tell_all(original, user)["ben@example.com"]

      assert [{uid, before}] = entry_sequences(first)
      assert [{^uid, later}] = entry_sequences(second)
      assert later > before
    end

    test "tells everybody of the other dates when nobody is on that one",
         %{user: user, date_uid: date_uid, original: original} do
      alone = original |> Changeset.change(attendees: []) |> Repo.update!()
      emails = tell_all(alone, user)

      assert Map.keys(emails) == ["ann@example.com", "ben@example.com"]

      for {_address, [email]} <- emails, do: assert(entry_uids(email) == [date_uid])
    end

    test "leaves out a guest no date lists any more",
         %{user: user, date: date, original: original} do
      date
      |> Changeset.change(attendees: [%{"email" => "ann@example.com"}])
      |> Repo.update!()

      assert Map.keys(tell_all(original, user)) == ["ann@example.com"]
    end

    test "leaves out a guest who declined the other dates",
         %{user: user, date: date, original: original} do
      declined = %{"email" => "ben@example.com", "response_status" => "declined"}

      date
      |> Changeset.change(attendees: [%{"email" => "ann@example.com"}, declined])
      |> Repo.update!()

      assert Map.keys(tell_all(original, user)) == ["ann@example.com"]
    end
  end

  # Every email an edit of all occurrences from `original` sends, by address.
  defp tell_all(original, user) do
    updated = %{
      original
      | start_at: DateTime.add(original.start_at, 1, :hour),
        end_at: DateTime.add(original.end_at, 1, :hour)
    }

    assert {:ok, :sent} =
             AttendeeNotifications.series_updated_confirm(original, updated, user.id, :all)

    for job <- enqueued_jobs("send_event_update_notification"),
        do: assert(:ok = perform_job(EmailWorker, job.args))

    Enum.group_by(received_emails(), fn %{to: [{_name, address}]} -> address end)
  end

  defp received_emails do
    receive do
      {:email, email} -> [email | received_emails()]
    after
      0 -> []
    end
  end

  defp sent_to?(%{to: recipients}, address), do: Enum.any?(recipients, &(elem(&1, 1) == address))

  defp clear_jobs, do: Repo.delete_all(Oban.Job)

  # Removes Ben from `date` and answers the SEQUENCE its cancellation carried.
  defp without_ben(date, user) do
    date =
      date
      |> Changeset.change(attendees: Enum.reject(date.attendees, &(&1["email"] =~ "ben")))
      |> Repo.update!()

    ben = %{email: "ben@example.com"}
    assert {:ok, :sent} = AttendeeNotifications.attendees_removed(date, [ben], user.id)
    [cancellation] = deliver_all("send_calendar_invitation")
    assert [{_uid, sequence}] = entry_sequences(cancellation)
    clear_jobs()
    sequence
  end

  # Moves every occurrence an hour later from `original`, tells the guests, and
  # answers each guest's email by address.
  defp edit_all(original, user) do
    updated = %{
      original
      | start_at: DateTime.add(original.start_at, 1, :hour),
        end_at: DateTime.add(original.end_at, 1, :hour)
    }

    assert {:ok, :sent} =
             AttendeeNotifications.series_updated_confirm(original, updated, user.id, :all)

    [job] = enqueued_jobs("send_event_update_notification")
    assert :ok = perform_job(EmailWorker, job.args)

    Map.new(updated.attendees, fn _guest ->
      assert_received {:email, %{to: [{_name, address}]} = email}
      {address, email}
    end)
  end

  defp update_args(event),
    do: %{"event_id" => event.id, "kind" => "provider_calendar_event", "action" => "update"}

  defp cache_rule(integration) do
    {:ok, _row} =
      SeriesRuleQueries.put(integration.id, "master-g", %{
        rule: "FREQ=WEEKLY;BYDAY=TU",
        master_start: @first,
        ical_uid: nil,
        fetched_at: DateTime.utc_now()
      })
  end

  # Google files an occurrence under the series' iCalUID and its original
  # start in UTC, and keeps the iCalUID in its raw event.
  defp google_occurrence(integration, start, guests) do
    stamp = Calendar.strftime(start, "%Y%m%dT%H%M%SZ")

    insert_timed_event(integration,
      provider: "google",
      uid: "series-g_#{stamp}",
      provider_event_id: "master-g_#{stamp}",
      recurring_event_id: "master-g",
      recurrence_rule: "FREQ=WEEKLY;BYDAY=TU",
      provider_metadata: %{"iCalUID" => "series-g", "recurringEventId" => "master-g"},
      start_at: start,
      end_at: DateTime.add(start, 1, :hour),
      attendees: guests
    )
  end

  # The occurrence retitled since it was last announced, so the worker has a
  # change to send.
  defp moved(event) do
    event
    |> Changeset.change(summary: "Weekly sync (moved room)")
    |> Repo.update!()
  end
end
