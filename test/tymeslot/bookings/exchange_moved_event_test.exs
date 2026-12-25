defmodule Tymeslot.Bookings.ExchangeMovedEventTest do
  @moduledoc """
  A booking whose Exchange item the host has moved to another calendar, where
  the server gives it another id. What changes about the booking later reaches
  the item where it is now, and no second one is written.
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
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Meetings.CalendarEventMapping
  alias Tymeslot.Workers.CalendarEventWorker
  alias Tymeslot.Workers.EmailWorker

  @unlisted "archive-folder"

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

    assert :ok = run(meeting, "create")

    %{mailbox: mailbox, integration: integration, meeting: Repo.reload!(meeting)}
  end

  # The second calendar is one the integration lists, the other one it does not.
  for folder <- ["second-folder", @unlisted] do
    describe "an item moved to #{folder}" do
      setup ctx do
        ExchangeMailbox.add_folder(ctx.mailbox, @unlisted)

        %{
          moved: ExchangeMailbox.move(ctx.mailbox, ctx.meeting.provider_event_id, unquote(folder))
        }
      end

      test "is given the booking's new time", %{mailbox: mailbox, moved: moved} = ctx do
        meeting = reschedule(ctx.meeting)

        assert :ok = run(meeting, "update")

        assert [{^moved, item}] = Map.to_list(ExchangeMailbox.items(mailbox))
        assert item["Start"] == DateTime.to_iso8601(meeting.start_time)

        meeting = Repo.reload!(meeting)
        assert meeting.provider_event_id == moved
        assert meeting.calendar_path == unquote(folder)

        # It is found at once from then on.
        meeting = reschedule(meeting)
        assert :ok = run(meeting, "update")

        assert ExchangeMailbox.items(mailbox)[moved]["Start"] ==
                 DateTime.to_iso8601(meeting.start_time)
      end

      test "is deleted with the booking", ctx do
        cancel(ctx.meeting)

        assert :ok = run(ctx.meeting, "delete")
        assert ExchangeMailbox.items(ctx.mailbox) == %{}
      end
    end
  end

  test "a moved item is not written again while the search for it fails", ctx do
    moved = ExchangeMailbox.move(ctx.mailbox, ctx.meeting.provider_event_id, "second-folder")
    meeting = reschedule(ctx.meeting)

    ExchangeMailbox.fail(ctx.mailbox, "FindItem", 503)
    refute run(meeting, "update") == :ok
    assert [^moved] = item_ids(ctx.mailbox)

    ExchangeMailbox.recover(ctx.mailbox)
    assert :ok = run(meeting, "update")
    assert [^moved] = item_ids(ctx.mailbox)
  end

  test "an item deleted by its host is written anew for a new time", ctx do
    ExchangeMailbox.remove(ctx.mailbox, ctx.meeting.provider_event_id)
    meeting = reschedule(ctx.meeting)

    assert :ok = run(meeting, "update")
    assert [id] = item_ids(ctx.mailbox)
    assert Repo.reload!(meeting).provider_event_id == id
  end

  # Nobody is to be told that an item already gone could not be deleted.
  test "a cancellation is done with though a calendar cannot be read for the item", ctx do
    ExchangeMailbox.remove(ctx.mailbox, ctx.meeting.provider_event_id)
    ExchangeMailbox.refuse(ctx.mailbox, "FindItem", "ErrorAccessDenied", "second-folder")
    cancel(ctx.meeting)

    assert :ok = run(ctx.meeting, "delete")
    refute CalendarEventMapping.deleted?(Repo.reload!(ctx.meeting))
  end

  test "an item the server will not find to delete, but still has, is not taken for deleted",
       ctx do
    ExchangeMailbox.refuse(ctx.mailbox, "DeleteItem", "ErrorItemNotFound")
    cancel(ctx.meeting)

    assert :ok = run(ctx.meeting, "delete")
    refute CalendarEventMapping.deleted?(Repo.reload!(ctx.meeting))
  end

  test "an item found only in a colleague's calendar is left alone, and the host asked", ctx do
    ExchangeMailbox.share(ctx.mailbox, ctx.integration, "grace@example.com", "grace-folder")
    copy = ExchangeMailbox.move(ctx.mailbox, ctx.meeting.provider_event_id, "grace-folder")
    before = ExchangeMailbox.items(ctx.mailbox)[copy]

    ctx.meeting |> reschedule() |> run("update")

    assert ExchangeMailbox.items(ctx.mailbox) == %{copy => before}
    assert Repo.reload!(ctx.meeting).calendar_path == "main-folder"
    assert_enqueued(worker: EmailWorker, args: %{"meeting_id" => ctx.meeting.id})
  end

  test "an item its host moved and made into a series is left as it is", ctx do
    moved = ExchangeMailbox.move(ctx.mailbox, ctx.meeting.provider_event_id, "second-folder")
    ExchangeMailbox.change(ctx.mailbox, moved, %{"CalendarItemType" => "Occurrence"})
    before = ExchangeMailbox.items(ctx.mailbox)

    ctx.meeting |> reschedule() |> run("update")

    assert ExchangeMailbox.items(ctx.mailbox) == before
    assert_enqueued(worker: EmailWorker, args: %{"meeting_id" => ctx.meeting.id})
  end

  test "a booking is created though the server will not say its item's UID", ctx do
    ExchangeMailbox.refuse(ctx.mailbox, "GetItem", "ErrorInternalServerError")

    other =
      insert(:meeting,
        organizer_user_id: ctx.meeting.organizer_user_id,
        calendar_integration_id: ctx.integration.id,
        calendar_path: "main-folder",
        start_time: DateTime.add(ctx.meeting.start_time, 1, :day),
        end_time: DateTime.add(ctx.meeting.end_time, 1, :day)
      )

    assert :ok = run(other, "create")
    assert Repo.reload!(other).provider_event_id in item_ids(ctx.mailbox)
  end

  defp reschedule(meeting) do
    meeting
    |> Changeset.change(
      start_time: DateTime.add(meeting.start_time, 40, :day),
      end_time: DateTime.add(meeting.end_time, 40, :day)
    )
    |> Repo.update!()
  end

  defp cancel(meeting), do: meeting |> Changeset.change(status: :cancelled) |> Repo.update!()

  defp item_ids(mailbox), do: mailbox |> ExchangeMailbox.items() |> Map.keys()

  defp run(meeting, action),
    do: perform_job(CalendarEventWorker, %{"meeting_id" => meeting.id, "action" => action})
end
