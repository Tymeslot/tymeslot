defmodule Tymeslot.Bookings.ExchangeCreateTimeoutTest do
  @moduledoc """
  A booking's Exchange event create whose answer is lost: the server writes
  the item, but the response arrives after Tymeslot stopped waiting, so the
  job never learns the item's id and retries. The retry must find the item the
  lost attempt wrote rather than write a second, which would block the host's
  time for good, linked to nothing. So must a deletion, for a booking cancelled
  before the retry.

  The search for that item must never cost a booking its calendar event, so
  the tests also run against servers that refuse it, or ignore what it asks
  for.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :bookings
  @moduletag :calendar
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.ExchangeMailbox
  alias Tymeslot.Integrations.Calendar.Events
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Workers.CalendarEventWorker

  setup do
    with_scoped_config(:tymeslot,
      http_client_module: Tymeslot.Infrastructure.HTTPClient,
      calendar_module: Operations
    )

    mailbox = ExchangeMailbox.start()
    user = insert(:user)
    integration = ExchangeMailbox.integration(user)
    insert(:profile, user: user, primary_calendar_integration_id: integration.id)

    start_time = DateTime.utc_now() |> DateTime.add(2, :day) |> DateTime.truncate(:second)

    meeting =
      insert(:meeting,
        organizer_user_id: user.id,
        calendar_integration_id: integration.id,
        calendar_path: "main-folder",
        start_time: start_time,
        end_time: DateTime.add(start_time, 30, :minute)
      )

    %{user: user, meeting: meeting, mailbox: mailbox}
  end

  test "a create whose answer was lost is not written a second time on retry", %{
    meeting: meeting,
    mailbox: mailbox
  } do
    lost_id = lose_create(mailbox, meeting)
    assert reload(meeting).provider_event_id == nil

    assert :ok = run_create(meeting)

    assert [^lost_id] = item_ids(mailbox)
    assert reload(meeting).provider_event_id == lost_id
  end

  test "a meeting moved while the answer was lost has its one item moved", %{
    meeting: meeting,
    mailbox: mailbox
  } do
    lost_id = lose_create(mailbox, meeting)

    # Far enough that a search around either time would miss the item.
    moved_start = DateTime.add(meeting.start_time, 60, :day)

    meeting
    |> Changeset.change(start_time: moved_start, end_time: DateTime.add(moved_start, 30, :minute))
    |> Repo.update!()

    assert :ok = run_create(meeting)

    assert [{^lost_id, item}] = Map.to_list(ExchangeMailbox.items(mailbox))
    assert item["Start"] == DateTime.to_iso8601(moved_start)
    assert reload(meeting).provider_event_id == lost_id
  end

  test "an item deleted in Outlook before the retry is written again", %{
    meeting: meeting,
    mailbox: mailbox
  } do
    lost_id = lose_create(mailbox, meeting)
    ExchangeMailbox.remove(mailbox, lost_id)

    assert :ok = run_create(meeting)

    assert [id] = item_ids(mailbox)
    assert reload(meeting).provider_event_id == id
  end

  test "an event deleted in Outlook once linked is written anew by the next update", %{
    meeting: meeting,
    mailbox: mailbox
  } do
    assert :ok = run_create(meeting)
    [first] = item_ids(mailbox)
    ExchangeMailbox.remove(mailbox, first)

    assert :ok = run_job(meeting, "update")

    assert [second] = item_ids(mailbox)
    assert reload(meeting).provider_event_id == second
  end

  test "an update the EWS address answers with a 404 is retried, not written as a new event", %{
    meeting: meeting,
    mailbox: mailbox
  } do
    assert :ok = run_create(meeting)
    [id] = item_ids(mailbox)
    creates = ExchangeMailbox.requests(mailbox, "CreateItem")

    ExchangeMailbox.fail(mailbox, "UpdateItem", 404)
    assert {:error, :endpoint_not_found} = run_job(meeting, "update")

    assert [^id] = item_ids(mailbox)
    assert [_search_before_the_create] = ExchangeMailbox.requests(mailbox, "FindItem")
    assert ExchangeMailbox.requests(mailbox, "CreateItem") == creates
  end

  test "a meeting moved while the answer was lost has its one item moved by its update", %{
    meeting: meeting,
    mailbox: mailbox
  } do
    lost_id = lose_create(mailbox, meeting)
    moved_start = DateTime.add(meeting.start_time, 1, :day)

    meeting
    |> Changeset.change(start_time: moved_start, end_time: DateTime.add(moved_start, 30, :minute))
    |> Repo.update!()

    assert :ok = run_job(meeting, "update")

    assert [{^lost_id, item}] = Map.to_list(ExchangeMailbox.items(mailbox))
    assert item["Start"] == DateTime.to_iso8601(moved_start)
    assert reload(meeting).provider_event_id == lost_id
  end

  describe "a booking cancelled" do
    test "while the answer was lost leaves no item behind", %{
      meeting: meeting,
      mailbox: mailbox
    } do
      other = ExchangeMailbox.put(mailbox, %{creation_key: "another-create"})
      ExchangeMailbox.lose_answer(mailbox, "CreateItem")
      refute run_create(meeting) == :ok
      assert [_other, _lost] = item_ids(mailbox)

      cancel(meeting)

      assert :ok = run_create(meeting)
      assert :ok = run_job(meeting, "delete")
      assert [^other] = item_ids(mailbox)
    end

    test "while the item of an earlier one was being replaced leaves neither", %{
      meeting: meeting,
      mailbox: mailbox
    } do
      assert :ok = run_create(meeting)
      [first] = item_ids(mailbox)
      ExchangeMailbox.remove(mailbox, first)

      ExchangeMailbox.lose_answer(mailbox, "CreateItem")
      refute run_job(meeting, "update") == :ok
      assert [_lost] = item_ids(mailbox)

      cancel(meeting)

      assert :ok = run_job(meeting, "delete")
      assert item_ids(mailbox) == []
    end

    test "has its deletion retried while the item cannot be looked for", %{
      meeting: meeting,
      mailbox: mailbox
    } do
      lost_id = lose_create(mailbox, meeting)
      cancel(meeting)

      ExchangeMailbox.refuse(mailbox, "FindItem", "ErrorMailboxStoreUnavailable")
      assert {:snooze, _seconds} = run_job(meeting, "delete")

      ExchangeMailbox.fail(mailbox, "FindItem", 503)
      refute run_job(meeting, "delete") == :ok
      assert [^lost_id] = item_ids(mailbox)

      ExchangeMailbox.recover(mailbox)
      assert :ok = run_job(meeting, "delete")
      assert item_ids(mailbox) == []
    end

    # A proxy's 404, or one from an address EWS has left, is not the server
    # saying the item is gone.
    test "has its deletion retried while the EWS address answers 404", %{
      meeting: meeting,
      mailbox: mailbox
    } do
      assert :ok = run_create(meeting)
      [id] = item_ids(mailbox)
      cancel(meeting)

      ExchangeMailbox.fail(mailbox, "DeleteItem", 404)
      assert {:error, :endpoint_not_found} = run_job(meeting, "delete")
      assert [^id] = item_ids(mailbox)

      ExchangeMailbox.recover(mailbox)
      assert :ok = run_job(meeting, "delete")
      assert item_ids(mailbox) == []
    end

    test "is done with when its item is gone already", %{meeting: meeting, mailbox: mailbox} do
      assert :ok = run_create(meeting)
      [id] = item_ids(mailbox)
      ExchangeMailbox.remove(mailbox, id)
      cancel(meeting)

      assert :ok = run_job(meeting, "delete")
    end

    test "deletes nothing else on a server that ignores the restriction", %{
      meeting: meeting,
      mailbox: mailbox
    } do
      other = ExchangeMailbox.put(mailbox, %{creation_key: "another-create"})
      ExchangeMailbox.ignore_restrictions(mailbox)
      cancel(meeting)

      assert :ok = run_job(meeting, "delete")
      assert [^other] = item_ids(mailbox)
    end
  end

  test "a search that times out is retried, not taken for a mailbox without the item", %{
    meeting: meeting,
    mailbox: mailbox
  } do
    lost_id = lose_create(mailbox, meeting)

    ExchangeMailbox.drop(mailbox, "FindItem")
    refute run_create(meeting) == :ok

    assert :ok = run_create(meeting)
    assert [^lost_id] = item_ids(mailbox)
  end

  for {outage, begin} <- [
        {"without its mailbox store",
         quote(do: &ExchangeMailbox.refuse(&1, "FindItem", "ErrorMailboxStoreUnavailable"))},
        {"behind a proxy answering 503", quote(do: &ExchangeMailbox.fail(&1, "FindItem", 503))},
        {"answering a bare 500", quote(do: &ExchangeMailbox.fail(&1, "FindItem", 500))}
      ] do
    test "a server #{outage} at the search is waited for, not written to", %{
      meeting: meeting,
      mailbox: mailbox
    } do
      lost_id = lose_create(mailbox, meeting)

      unquote(begin).(mailbox)
      refute run_create(meeting) == :ok
      assert [^lost_id] = item_ids(mailbox)

      ExchangeMailbox.recover(mailbox)
      assert :ok = run_create(meeting)
      assert [^lost_id] = item_ids(mailbox)
      assert reload(meeting).provider_event_id == lost_id
    end
  end

  describe "a server that cannot search by the property still gets the booking when it" do
    setup %{mailbox: mailbox} do
      %{other: ExchangeMailbox.put(mailbox, %{creation_key: "another-create"})}
    end

    test "answers with a fault", %{meeting: meeting, mailbox: mailbox, other: other} do
      ExchangeMailbox.fault(mailbox, "FindItem")
      assert_written_beside(other, meeting, mailbox)
    end

    test "refuses the restriction", %{meeting: meeting, mailbox: mailbox, other: other} do
      ExchangeMailbox.refuse(mailbox, "FindItem", "ErrorInvalidRestriction")
      assert_written_beside(other, meeting, mailbox)
    end

    test "ignores the restriction", %{meeting: meeting, mailbox: mailbox, other: other} do
      ExchangeMailbox.ignore_restrictions(mailbox)
      assert_written_beside(other, meeting, mailbox)
    end
  end

  test "a booking costs one search beside its create", %{meeting: meeting, mailbox: mailbox} do
    assert :ok = run_create(meeting)

    assert [_search] = ExchangeMailbox.requests(mailbox, "FindItem")
    assert [_create] = ExchangeMailbox.requests(mailbox, "CreateItem")
  end

  test "an event drawn on the dashboard calendar is written without a search", %{
    user: user,
    meeting: meeting,
    mailbox: mailbox
  } do
    event = %{
      summary: "Focus time",
      start_time: meeting.start_time,
      end_time: meeting.end_time
    }

    assert {:ok, _created} = Events.create_event(event, user.id)

    assert [_id] = item_ids(mailbox)
    assert ExchangeMailbox.requests(mailbox, "FindItem") == []
  end

  # Runs the booking's create with its answer lost, and answers the id of the
  # item it left behind.
  defp lose_create(mailbox, meeting) do
    ExchangeMailbox.lose_answer(mailbox, "CreateItem")
    refute run_create(meeting) == :ok

    assert [id] = item_ids(mailbox)
    id
  end

  defp run_create(meeting), do: run_job(meeting, "create")

  defp run_job(meeting, action),
    do: perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => action})

  defp cancel(meeting) do
    assert {:ok, _cancelled} = Meetings.cancel_meeting(reload(meeting))
    assert_enqueued(worker: CalendarEventWorker, args: %{"action" => "delete"})
  end

  defp assert_written_beside(other, meeting, mailbox) do
    assert :ok = run_create(meeting)

    assert [id] = item_ids(mailbox) -- [other]
    assert other in item_ids(mailbox)
    assert reload(meeting).provider_event_id == id
  end

  defp item_ids(mailbox), do: mailbox |> ExchangeMailbox.items() |> Map.keys()
  defp reload(meeting), do: Repo.get!(MeetingSchema, meeting.id)
end
