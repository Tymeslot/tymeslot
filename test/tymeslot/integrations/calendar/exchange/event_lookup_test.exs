defmodule Tymeslot.Integrations.Calendar.Exchange.EventLookupTest do
  @moduledoc """
  Looking one Exchange event up on the server (`Calendar.Events.fetch_event/2`)
  against a stateful mailbox. A move to another folder gives the item a new id
  and keeps its iCalendar UID, so the event is `:not_found` only when no folder
  it could have been moved to holds that UID.
  """

  use Tymeslot.DataCase, async: true

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.ClockHelpers

  @moduletag :calendar
  @moduletag :integrations

  alias Ecto.Changeset
  alias Tymeslot.ExchangeCase
  alias Tymeslot.ExchangeMailbox
  alias Tymeslot.Integrations.Calendar.Events
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Repo

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :calendar_module, Operations)
    ExchangeCase.reset_breaker()

    user = insert(:user)
    mailbox = ExchangeMailbox.start()
    exchange = ExchangeMailbox.integration(user)
    id = ExchangeMailbox.put(mailbox, review())

    %{user: user, mailbox: mailbox, exchange: exchange, id: id}
  end

  test "finds an event that has not moved at its item id, reading no folder", ctx do
    assert {:ok, [%{uid: "ical-1", provider_event_id: id, provider_calendar_id: "main-folder"}]} =
             fetch(ctx, "ical-1")

    assert id == ctx.id
    assert ExchangeMailbox.requests(ctx.mailbox, "FindItem") == []
  end

  test "finds an event moved to another calendar the integration reads", ctx do
    moved = ExchangeMailbox.move(ctx.mailbox, ctx.id, "second-folder")

    assert {:ok,
            [%{uid: "ical-1", provider_event_id: ^moved, provider_calendar_id: "second-folder"}]} =
             fetch(ctx, "ical-1")

    assert ExchangeMailbox.requests(ctx.mailbox, "FindFolder") == []
  end

  test "finds an event moved to a calendar the integration does not read", ctx do
    ExchangeMailbox.add_folder(ctx.mailbox, "archive-folder")
    moved = ExchangeMailbox.move(ctx.mailbox, ctx.id, "archive-folder")

    assert {:ok, [%{provider_event_id: ^moved, provider_calendar_id: "archive-folder"}]} =
             fetch(ctx, "ical-1")
  end

  test "finds an event moved to another calendar and to a time over a year ahead", ctx do
    moved = ExchangeMailbox.move(ctx.mailbox, ctx.id, "second-folder")
    start = DateTime.add(review_start(), 400, :day)

    ExchangeMailbox.change(ctx.mailbox, moved, %{
      "Start" => DateTime.to_iso8601(start),
      "End" => start |> DateTime.add(1, :hour) |> DateTime.to_iso8601()
    })

    assert {:ok, [%{provider_event_id: ^moved}]} = fetch(ctx, "ical-1", start: review_start())
  end

  test "is not found only once every calendar of the mailbox has been read", ctx do
    ExchangeMailbox.add_folder(ctx.mailbox, "archive-folder")
    ExchangeMailbox.remove(ctx.mailbox, ctx.id)

    assert fetch(ctx, "ical-1") == {:error, :not_found}
    assert read_folders(ctx) == in_each_view(~w(archive-folder main-folder second-folder))
  end

  # The runtime asks each of the integration's two clients, and both reach
  # the whole mailbox.
  test "reads each calendar once in each view", ctx do
    ExchangeMailbox.remove(ctx.mailbox, ctx.id)

    assert fetch(ctx, "ical-1") == {:error, :not_found}
    assert read_folders(ctx) == in_each_view(~w(main-folder second-folder))
  end

  # Around the start, then over the whole range a sync reads: each view reads
  # every calendar, but the mailbox's calendars are listed once.
  test "lists the calendars once when it reads around a start and then in full", ctx do
    ExchangeMailbox.remove(ctx.mailbox, ctx.id)

    assert fetch(ctx, "ical-1", start: review_start()) == {:error, :not_found}

    folders = ~w(main-folder second-folder)
    assert read_folders(ctx) == Enum.sort(folders ++ in_each_view(folders))
    assert length(ExchangeMailbox.requests(ctx.mailbox, "FindFolder")) == 1
    assert length(ExchangeMailbox.requests(ctx.mailbox, "GetItem")) == 2
  end

  test "with nothing selected, reads the default calendar once, by its own id", ctx do
    change_calendars(ctx, fn entry -> %{entry | selected: false} end)
    ExchangeMailbox.remove(ctx.mailbox, ctx.id)

    assert fetch(ctx, "ical-1") == {:error, :not_found}
    assert read_folders(ctx) == in_each_view(~w(main-folder second-folder))
    refute Enum.any?(ExchangeMailbox.requests(ctx.mailbox, "FindItem"), &(&1 =~ "Distinguished"))
  end

  test "does not read a calendar the login can only read", ctx do
    ExchangeMailbox.add_folder(ctx.mailbox, "shared-folder", writable: false)
    ExchangeMailbox.remove(ctx.mailbox, ctx.id)

    assert fetch(ctx, "ical-1") == {:error, :not_found}
    refute "shared-folder" in read_folders(ctx)
  end

  test "does not ask a selected calendar the login can only read", ctx do
    change_calendars(ctx, fn entry -> %{entry | read_only: entry.id == "second-folder"} end)
    ExchangeMailbox.add_folder(ctx.mailbox, "second-folder", writable: false)
    ExchangeMailbox.refuse(ctx.mailbox, "FindItem", "ErrorAccessDenied", "second-folder")
    ExchangeMailbox.remove(ctx.mailbox, ctx.id)

    assert fetch(ctx, "ical-1") == {:error, :not_found}
    refute "second-folder" in read_folders(ctx)
  end

  # A delegate may have moved the event into it.
  test "is not not-found when another person's calendar it can write to refuses", ctx do
    ExchangeMailbox.share(ctx.mailbox, ctx.exchange, "colleague@example.com", "colleague-folder")
    ExchangeMailbox.refuse(ctx.mailbox, "FindItem", "ErrorAccessDenied", "colleague-folder")
    ExchangeMailbox.remove(ctx.mailbox, ctx.id)

    assert fetch(ctx, "ical-1") == {:error, {:response_code, "ErrorAccessDenied"}}
  end

  test "does not count a cancelled copy as found", ctx do
    ExchangeMailbox.remove(ctx.mailbox, ctx.id)

    ExchangeMailbox.put(
      ctx.mailbox,
      Map.merge(review(), %{"UID" => "ical-1", "IsCancelled" => "true"}),
      "second-folder"
    )

    assert fetch(ctx, "ical-1") == {:error, :not_found}
  end

  test "is not not-found when a calendar could not be read", ctx do
    ExchangeMailbox.remove(ctx.mailbox, ctx.id)
    ExchangeMailbox.refuse(ctx.mailbox, "FindItem", "ErrorAccessDenied")

    assert fetch(ctx, "ical-1") == {:error, {:response_code, "ErrorAccessDenied"}}
  end

  # A server lists only so many items at once, and says in one of two ways that
  # a calendar has more.
  for past_limit <- [:cut, :refused] do
    describe "beside more events than the server lists at once, the rest #{past_limit}" do
      setup ctx do
        ExchangeMailbox.limit_find(ctx.mailbox, 3, unquote(past_limit))
        ExchangeMailbox.crowd(ctx.mailbox, "second-folder", review_start(), 4)
      end

      test "finds a moved event", ctx do
        moved = ExchangeMailbox.move(ctx.mailbox, ctx.id, "second-folder")

        assert {:ok, [%{provider_event_id: ^moved}]} = fetch(ctx, "ical-1")
      end

      test "says that a deleted event is not there", ctx do
        ExchangeMailbox.remove(ctx.mailbox, ctx.id)

        assert fetch(ctx, "ical-1") == {:error, :not_found}
      end

      test "is not not-found when a single day has more", ctx do
        ExchangeMailbox.remove(ctx.mailbox, ctx.id)
        ExchangeMailbox.crowd(ctx.mailbox, "second-folder", review_start(), 4, :at_once)

        assert fetch(ctx, "ical-1") == {:error, :truncated}
      end
    end
  end

  test "reads only around the start the ref carries", ctx do
    moved = ExchangeMailbox.move(ctx.mailbox, ctx.id, "second-folder")

    for start <- [review_start(), DateTime.to_date(review_start())] do
      before = length(read_folders(ctx))
      assert {:ok, [%{provider_event_id: ^moved}]} = fetch(ctx, "ical-1", start: start)
      assert length(read_folders(ctx)) - before == 2
    end
  end

  # The write that waits for the answer has to end in time.
  test "stops asking a slow server, and does not take the event for deleted", ctx do
    ExchangeMailbox.remove(ctx.mailbox, ctx.id)
    freeze_clock(DateTime.utc_now())
    ExchangeMailbox.slow_down(ctx.mailbox, 20)

    assert fetch(ctx, "ical-1") == {:error, :timeout}
    assert length(read_folders(ctx)) == 2
  end

  # The item id cannot say the event is gone without an answer from the server.
  test "is not not-found when the item id read times out", ctx do
    ExchangeMailbox.remove(ctx.mailbox, ctx.id)
    ExchangeMailbox.drop(ctx.mailbox, "GetItem")

    assert fetch(ctx, "ical-1") == {:error, :timeout}
    assert ExchangeMailbox.requests(ctx.mailbox, "FindItem") == []
  end

  # The dashboard caches an event it created under its item id until a sync
  # reads the UID, so once the id is gone nothing names the event.
  test "cannot prove gone an event cached under its item id", ctx do
    ExchangeMailbox.move(ctx.mailbox, ctx.id, "second-folder")

    assert fetch(ctx, ctx.id) == {:error, :unconfirmed}
  end

  defp fetch(ctx, uid, lookup \\ []) do
    ref = %{uid: uid, ical_uid: uid, provider_event_id: ctx.id, calendar_id: "main-folder"}
    Events.fetch_event(Map.merge(ref, Map.new(lookup)), {ctx.exchange.id, ctx.user.id})
  end

  # The range a sync reads is over two years long, the most the server accepts
  # in one `CalendarView`, so it takes two.
  defp in_each_view(folders), do: Enum.sort(folders ++ folders)

  # The folder of every `FindItem` read, a folder read twice listed twice.
  defp read_folders(ctx) do
    Enum.sort(
      for body <- ExchangeMailbox.requests(ctx.mailbox, "FindItem"),
          [_match, folder] <- Regex.scan(~r/<t:FolderId Id="([^"]+)"/, body),
          do: folder
    )
  end

  defp change_calendars(ctx, change) do
    ctx.exchange
    |> Changeset.change(calendar_list: Enum.map(ctx.exchange.calendar_list, change))
    |> Repo.update!()
  end

  defp review do
    start = review_start()

    %{
      "Subject" => "Review",
      "Start" => DateTime.to_iso8601(start),
      "End" => start |> DateTime.add(1, :hour) |> DateTime.to_iso8601()
    }
  end

  defp review_start, do: DateTime.new!(Date.add(Date.utc_today(), 10), ~T[09:00:00])
end
