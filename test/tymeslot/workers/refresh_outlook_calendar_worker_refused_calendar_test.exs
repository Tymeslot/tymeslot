defmodule Tymeslot.Workers.RefreshOutlookCalendarWorkerRefusedCalendarTest do
  @moduledoc """
  A calendar shared with an Outlook account that Microsoft no longer lets it
  read. The account's other calendars go on syncing, but the booking page lists
  every blocking calendar live and offers no times, so the host is emailed and
  every page of the dashboard says so, until the calendar can be listed again.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integration
  @moduletag sync: :mox_global

  import Mox
  import Tymeslot.Test.OutlookCalendarFeeds
  import Tymeslot.Test.UnreadableCalendarEmails

  alias Ecto.Changeset
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarAPI, as: OutlookCalendarAPI
  alias Tymeslot.Integrations.Calendar.Outlook.CalendarFeed
  alias Tymeslot.Workers.RefreshOutlookCalendarWorker

  @listing "/me/calendars/pat-cal/calendarView"

  # The circuit breaker runs the reads in its own process.
  setup :set_mox_global

  setup do
    stub_with(OutlookCalendarAPIMock, OutlookCalendarAPI)
    :ok
  end

  test "closes the page, is emailed about once and ends once it is shared again" do
    integration = outlook()
    pat_answers(forbidden(), forbidden())

    # The feed waits after its second failure, so the later syncs skip it.
    for _cycle <- 1..4, do: assert(:ok = sync(integration))
    refute CalendarFeed.read_due?(reload(integration), {:calendar, "pat-cal"})

    assert [%{args: %{"calendar_id" => "pat-cal"}} = email] = unreadable_emails(integration)

    assert Calendar.booking_page_health(integration.user_id) ==
             {:calendars_refused, ["Calendar (Pat Principal)"]}

    assert :ok = deliver(email)

    assert_received {:unreadable_calendar,
                     %{name: "Calendar (Pat Principal)", takes_bookings?: false}}

    a_day_passes(email)
    for _cycle <- 1..2, do: assert(:ok = sync(integration))
    assert length(unreadable_emails(integration)) == 1

    # Shared again: the next sync says so, although the feed still waits.
    pat_answers(forbidden(), page([], "unused"))
    assert :ok = sync(integration)

    assert reload(integration).reads_refused_calendar_id == nil
    assert Calendar.booking_page_health(integration.user_id) == :taking_bookings
  end

  test "is not told of when only its feed is refused and the page can list it" do
    integration = outlook()
    pat_answers(forbidden(), page([], "unused"))

    assert :ok = sync(integration)

    assert unreadable_emails(integration) == []
    assert Calendar.booking_page_health(integration.user_id) == :taking_bookings
  end

  test "is not told of while it is shown only" do
    calendars =
      Enum.map(calendar_list(), fn
        %{"id" => "pat-cal"} = pat -> Map.put(pat, "blocks_availability", false)
        calendar -> calendar
      end)

    integration = outlook(calendar_list: calendars)
    pat_answers(forbidden(), forbidden())

    assert :ok = sync(integration)

    assert unreadable_emails(integration) == []
    assert reload(integration).reads_refused_calendar_id == nil
  end

  test "is not told of while Microsoft fails, which ends no refusal either" do
    integration = outlook()
    pat_answers(broken(), broken())
    assert :ok = sync(integration)
    assert unreadable_emails(integration) == []

    pat_answers(forbidden(), forbidden())
    assert :ok = sync(integration)
    assert [_email] = unreadable_emails(integration)

    pat_answers(broken(), broken())
    assert :ok = sync(integration)
    assert reload(integration).reads_refused_calendar_id == "pat-cal"
  end

  test "is not blamed by a sync that could read no calendar" do
    integration = outlook(calendar_list: List.delete_at(calendar_list(), 1))

    graph(
      %{{:link, "default"} => broken(), {:start, "pat-cal"} => forbidden()},
      %{@listing => forbidden()}
    )

    assert {:error, _reason} = sync(integration)

    assert unreadable_emails(integration) == []
  end

  # A booking calendar always blocks, so its host has to move the bookings
  # before they can stop it closing the page.
  test "is told of when bookings go into it, until they go elsewhere" do
    integration = outlook(default_booking_calendar_id: "pat-cal")
    %{id: id, user_id: host_id} = integration
    pat_answers(forbidden(), forbidden())

    for _cycle <- 1..2, do: assert(:ok = sync(integration))

    assert [%{args: %{"calendar_id" => "pat-cal"}} = email] = unreadable_emails(integration)

    assert Calendar.booking_page_health(host_id) ==
             {:calendars_refused, ["Calendar (Pat Principal)"]}

    refute reload(integration).needs_reauth

    assert :ok = deliver(email)

    assert_received {:unreadable_calendar,
                     %{name: "Calendar (Pat Principal)", takes_bookings?: true}}

    assert {:error, :booking_calendar} =
             Calendar.set_calendar_state(host_id, id, "pat-cal", :show)

    integration
    |> reload()
    |> Changeset.change(default_booking_calendar_id: "own-default")
    |> Repo.update!()

    {:ok, _shown} = Calendar.set_calendar_state(host_id, id, "pat-cal", :show)
    assert Calendar.booking_page_health(host_id) == :taking_bookings
  end

  # Pat's calendar as its feed and as the booking page's live listing find it.
  # The account's own calendars are read.
  defp pat_answers(feed, listing) do
    graph(
      %{
        {:start, "own-projects"} => page([], "projects"),
        {:link, "projects"} => page([], "projects"),
        {:start, "pat-cal"} => feed
      },
      %{@listing => listing}
    )
  end

  defp broken, do: {:ok, %Req.Response{status: 503, body: ~s({"error":{"code":"busy"}})}}

  defp sync(integration) do
    perform_job(RefreshOutlookCalendarWorker, %{"calendar_integration_id" => integration.id})
  end
end
