defmodule Tymeslot.Integrations.Calendar.EventCopiesTest do
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :unit

  import Tymeslot.Test.OutlookCalendarFeeds, only: [calendar_list: 0]

  alias Tymeslot.Integrations.Calendar.EventCopies

  defp outlook, do: %{provider: "outlook", calendar_list: calendar_list()}

  for {what, before, now, same?} <- [
        {"moved between the account's own calendars", "own-default", "own-projects", true},
        {"given another id in its calendar", "pat-cal", "pat-cal", true},
        {"in a colleague's calendar, and then in the account's", "pat-cal", "own-default", false},
        {"in the account's calendar, and then in a colleague's", "own-default", "pat-cal", false},
        {"in one colleague's calendar, and then in another's", "pat-cal", "jo-cal", false},
        {"in a calendar no longer listed, and then in the account's", "gone", "own-default",
         false},
        {"in the account's calendar, and then in one not listed", "own-default", "gone", false},
        {"in the default calendar by its former name", "primary", "own-default", true}
      ] do
    test "an Outlook event #{what} is #{unless same?, do: "not "}the same one" do
      assert EventCopies.same_event?(
               outlook(),
               {unquote(before), "old-id"},
               {unquote(now), "new-id"}
             ) == unquote(same?)
    end
  end

  test "an event that keeps its id is the same one, whichever calendar it is filed under" do
    assert EventCopies.same_event?(outlook(), {"pat-cal", "id"}, {"own-default", "id"})
  end

  test "an event with no id yet is the one that gets an id" do
    assert EventCopies.same_event?(outlook(), {nil, nil}, {"own-default", "id"})
  end

  test "another resource in another CalDAV collection is not the same event" do
    integration = %{provider: "caldav", calendar_list: []}

    assert EventCopies.same_event?(
             integration,
             {"/work/", "/work/a.ics"},
             {"/work/", "/work/b.ics"}
           )

    refute EventCopies.same_event?(
             integration,
             {"/work/", "/work/a.ics"},
             {"/team/", "/team/a.ics"}
           )

    refute EventCopies.same_event?(integration, {nil, "/work/a.ics"}, {nil, "/team/a.ics"})
  end
end
