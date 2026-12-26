defmodule Tymeslot.Integrations.Calendar.ReadRefusalTest do
  @moduledoc """
  The record of the calendar that closes a host's booking page, across syncs
  that learn something of one calendar and nothing of another. Each provider's
  sync is driven through its worker elsewhere.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations

  import Tymeslot.Test.UnreadableCalendarEmails

  alias Tymeslot.Integrations.Calendar.ReadRefusal
  alias Tymeslot.Integrations.Calendar.ReadRefusal.Reads

  # Calendars that keep failing are asked for by turns, so two refused ones are
  # seldom both answered for in one sync.
  test "two refused calendars answered for by turns are one refusal, emailed about once" do
    integration =
      insert(:calendar_integration,
        provider: "google",
        calendar_list: [
          %{"id" => "own", "name" => "Own", "primary" => true, "selected" => true},
          %{"id" => "team", "name" => "Team", "selected" => true},
          %{"id" => "club", "name" => "Club", "selected" => true}
        ]
      )

    settle(integration, refused: ["team"], unanswered: [])
    assert [email] = unreadable_emails(integration)
    assert :ok = deliver(email)
    a_day_passes(email)

    settle(integration, refused: ["club"], unanswered: ["team"])
    settle(integration, refused: ["team"], unanswered: ["club"])

    assert Repo.reload!(integration).reads_refused_calendar_id == "team"
    assert length(unreadable_emails(integration)) == 1

    # Team was read, so Club is what closes the page now.
    settle(integration, refused: ["club"], unanswered: [])
    assert Repo.reload!(integration).reads_refused_calendar_id == "club"
    assert length(unreadable_emails(integration)) == 2
  end

  defp settle(integration, reads),
    do: integration |> Repo.reload!() |> ReadRefusal.settle(struct!(Reads, reads))
end
