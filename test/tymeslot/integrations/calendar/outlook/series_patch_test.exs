defmodule Tymeslot.Integrations.Calendar.Outlook.SeriesPatchTest do
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :unit

  alias Tymeslot.Integrations.Calendar.Outlook.SeriesPatch
  alias Tymeslot.Integrations.Calendar.RecurrenceExpander

  @zone "W. Europe Standard Time"

  @range %{
    "type" => "endDate",
    "startDate" => "2026-06-01",
    "endDate" => "2026-12-31",
    "recurrenceTimeZone" => @zone
  }

  # A weekly Monday series at 09:00 in Berlin, as Graph returns its master
  # to a client that asks for UTC.
  @master %{
    "id" => "master-1",
    "type" => "seriesMaster",
    "subject" => "Weekly sync",
    "isAllDay" => false,
    "start" => %{"dateTime" => "2026-06-01T07:00:00.0000000", "timeZone" => "UTC"},
    "end" => %{"dateTime" => "2026-06-01T08:00:00.0000000", "timeZone" => "UTC"},
    "originalStartTimeZone" => @zone,
    "recurrence" => %{
      "pattern" => %{
        "type" => "weekly",
        "interval" => 1,
        "daysOfWeek" => ["monday"],
        "firstDayOfWeek" => "sunday"
      },
      "range" => @range
    }
  }

  # The occurrence of Monday 2 November, after the change to winter time.
  @occurrence_start ~U[2026-11-02 08:00:00Z]
  @occurrence_end ~U[2026-11-02 09:00:00Z]

  defp edit(changes) do
    %{
      scope: :all,
      master_id: "master-1",
      start: @occurrence_start,
      end: @occurrence_end,
      changes: Map.merge(%{start_time: @occurrence_start, end_time: @occurrence_end}, changes)
    }
  end

  defp tuesday, do: %{start_time: ~U[2026-11-03 08:00:00Z], end_time: ~U[2026-11-03 09:00:00Z]}

  # The same series as whole days, which Graph states as midnights.
  @all_day_master %{
    @master
    | "isAllDay" => true,
      "start" => %{"dateTime" => "2026-06-01T00:00:00.0000000", "timeZone" => "UTC"},
      "end" => %{"dateTime" => "2026-06-02T00:00:00.0000000", "timeZone" => "UTC"}
  }

  defp all_day_edit(changes) do
    %{
      scope: :all,
      master_id: "master-1",
      start: ~D[2026-11-02],
      end: ~D[2026-11-03],
      changes: Map.merge(%{start_time: ~D[2026-11-02], end_time: ~D[2026-11-03]}, changes)
    }
  end

  describe "a move of the occurrence" do
    test "moves the master an hour on the wall clock of the zone it was created in" do
      edit = edit(%{start_time: ~U[2026-11-02 09:00:00Z], end_time: ~U[2026-11-02 10:00:00Z]})

      assert SeriesPatch.build(@master, edit) ==
               {:ok,
                %{
                  "start" => %{"dateTime" => "2026-06-01T10:00:00", "timeZone" => @zone},
                  "end" => %{"dateTime" => "2026-06-01T11:00:00", "timeZone" => @zone}
                }}
    end

    test "Monday to Tuesday turns the pattern and starts the range on the new date" do
      assert {:ok, body} = SeriesPatch.build(@master, edit(tuesday()))

      assert body["start"] == %{"dateTime" => "2026-06-02T09:00:00", "timeZone" => @zone}

      assert body["recurrence"] == %{
               "pattern" => %{
                 "type" => "weekly",
                 "interval" => 1,
                 "daysOfWeek" => ["tuesday"],
                 "firstDayOfWeek" => "sunday"
               },
               "range" => %{@range | "startDate" => "2026-06-02", "endDate" => "2027-01-01"}
             }
    end

    test "an absolute monthly series moves to the new day of the month" do
      master =
        put_in(@master, ["recurrence", "pattern"], %{
          "type" => "absoluteMonthly",
          "interval" => 1,
          "dayOfMonth" => 1
        })

      assert {:ok, body} = SeriesPatch.build(master, edit(tuesday()))
      assert body["recurrence"]["pattern"]["dayOfMonth"] == 2
      assert body["recurrence"]["range"]["startDate"] == "2026-06-02"
    end

    test "a relative monthly series refuses a move to another date" do
      master =
        put_in(@master, ["recurrence", "pattern"], %{
          "type" => "relativeMonthly",
          "interval" => 1,
          "daysOfWeek" => ["monday"],
          "index" => "second"
        })

      assert SeriesPatch.build(master, edit(tuesday())) == {:error, :rule_pins_occurrences}
    end

    test "every other week refuses a turn across the week start Graph counts from" do
      master =
        update_in(@master, ["recurrence", "pattern"], fn pattern ->
          %{pattern | "interval" => 2, "daysOfWeek" => ["saturday"]}
        end)

      # Saturday to Sunday crosses Graph's default week start, Sunday.
      edit = %{
        edit(%{start_time: ~U[2026-11-08 08:00:00Z], end_time: ~U[2026-11-08 09:00:00Z]})
        | start: ~U[2026-11-07 08:00:00Z],
          end: ~U[2026-11-07 09:00:00Z]
      }

      assert SeriesPatch.build(master, edit) == {:error, :rule_pins_occurrences}
    end

    test "an all-day series moves by whole days, from midnight to midnight" do
      edit = all_day_edit(%{start_time: ~D[2026-11-03], end_time: ~D[2026-11-04]})

      assert {:ok, body} = SeriesPatch.build(@all_day_master, edit)
      assert body["start"] == %{"dateTime" => "2026-06-02T00:00:00", "timeZone" => "UTC"}
      assert body["end"] == %{"dateTime" => "2026-06-03T00:00:00", "timeZone" => "UTC"}
      assert body["recurrence"]["pattern"]["daysOfWeek"] == ["tuesday"]

      assert body["recurrence"]["range"] ==
               %{@range | "startDate" => "2026-06-02", "endDate" => "2027-01-01"}
    end

    test "turning a timed series all-day is refused" do
      edit = edit(%{start_time: ~D[2026-11-02], end_time: ~D[2026-11-03]})
      assert SeriesPatch.build(@master, edit) == {:error, :value_type_change}
    end

    test "a series in a zone that cannot be read refuses a move" do
      master = %{@master | "originalStartTimeZone" => "tzone://Microsoft/Custom"}
      edit = edit(%{start_time: ~U[2026-11-02 09:00:00Z], end_time: ~U[2026-11-02 10:00:00Z]})

      assert SeriesPatch.build(master, edit) == {:error, :unreadable_timing}

      assert SeriesPatch.build(master, edit(%{summary: "Standup"})) ==
               {:ok, %{"subject" => "Standup"}}
    end
  end

  describe "a move of a series with an end date" do
    # How many occurrences the master makes once `body` is merged into it,
    # expanded as the sync expands a series, on its own wall clock.
    defp occurrences(master, body) do
      patched = Map.merge(master, body)
      assert {:ok, {start, _end}, {zone, _label}} = SeriesPatch.master_timing(patched)

      %{"pattern" => pattern, "range" => range} = patched["recurrence"]
      assert {:ok, rule} = SeriesPatch.pattern_rule(pattern, range)

      RecurrenceExpander.count_before(
        rule,
        DateTime.from_naive!(start, zone),
        ~U[2030-01-01 00:00:00Z]
      )
    end

    # Monday 28 December 2026 is the last occurrence.
    defp ending_on(master, end_date),
      do: put_in(master, ["recurrence", "range"], %{@range | "endDate" => end_date})

    for {move, start, end_date} <- [
          {"an hour later", ~U[2026-11-02 09:00:00Z], "2026-12-28"},
          {"a day later", ~U[2026-11-03 08:00:00Z], "2026-12-29"},
          {"an hour earlier", ~U[2026-11-02 07:00:00Z], "2026-12-28"},
          {"a day earlier", ~U[2026-11-01 08:00:00Z], "2026-12-27"}
        ] do
      test "ending on the last occurrence's date, moved #{move}, keeps every occurrence" do
        master = ending_on(@master, "2026-12-28")
        start = unquote(Macro.escape(start))
        edit = edit(%{start_time: start, end_time: DateTime.add(start, 1, :hour)})

        assert {:ok, body} = SeriesPatch.build(master, edit)

        assert (body["recurrence"] || master["recurrence"])["range"]["endDate"] ==
                 unquote(end_date)

        assert occurrences(master, %{}) == 31
        assert occurrences(master, body) == 31
      end
    end

    test "a move across midnight moves the end date by the day it crosses" do
      # 23:30 in Berlin, Monday 2 November: 22:30 UTC, moved to 00:30.
      master =
        ending_on(
          %{
            @master
            | "start" => %{"dateTime" => "2026-06-01T21:30:00.0000000", "timeZone" => "UTC"},
              "end" => %{"dateTime" => "2026-06-01T22:00:00.0000000", "timeZone" => "UTC"}
          },
          "2026-12-28"
        )

      edit = %{
        scope: :all,
        master_id: "master-1",
        start: ~U[2026-11-02 22:30:00Z],
        end: ~U[2026-11-02 23:00:00Z],
        changes: %{start_time: ~U[2026-11-02 23:30:00Z], end_time: ~U[2026-11-03 00:00:00Z]}
      }

      assert {:ok, body} = SeriesPatch.build(master, edit)
      assert body["recurrence"]["pattern"]["daysOfWeek"] == ["tuesday"]
      assert body["recurrence"]["range"]["startDate"] == "2026-06-02"
      assert body["recurrence"]["range"]["endDate"] == "2026-12-29"
    end

    test "a rule stated with the move keeps the end it states" do
      edit =
        edit(Map.merge(tuesday(), %{recurrence_rule: "FREQ=WEEKLY;BYDAY=TU;UNTIL=20270105"}))

      assert {:ok, body} = SeriesPatch.build(ending_on(@master, "2026-12-28"), edit)
      assert body["recurrence"]["range"]["endDate"] == "2027-01-05"
    end

    test "a rule stated with the move but without an end moves the master's end" do
      edit = edit(Map.merge(tuesday(), %{recurrence_rule: "FREQ=WEEKLY;BYDAY=TU"}))

      assert {:ok, body} = SeriesPatch.build(ending_on(@master, "2026-12-28"), edit)
      assert body["recurrence"]["range"]["endDate"] == "2026-12-29"
    end
  end

  describe "a change of fields alone" do
    test "patches only the changed keys" do
      assert SeriesPatch.build(@master, edit(%{summary: "Standup", location: "Room 2"})) ==
               {:ok, %{"subject" => "Standup", "location" => %{"displayName" => "Room 2"}}}
    end

    test "a new title on an all-day series leaves its timing out" do
      assert SeriesPatch.build(@all_day_master, all_day_edit(%{summary: "Release day"})) ==
               {:ok, %{"subject" => "Release day"}}
    end

    test "free and busy are sent as Graph's showAs" do
      assert SeriesPatch.build(@master, edit(%{transparency: "transparent"})) ==
               {:ok, %{"showAs" => "free"}}

      assert SeriesPatch.build(@master, edit(%{transparency: "opaque"})) ==
               {:ok, %{"showAs" => "busy"}}
    end

    test "cleared reminders turn the reminder off" do
      assert SeriesPatch.build(@master, edit(%{reminders: []})) ==
               {:ok, %{"isReminderOn" => false}}
    end
  end

  describe "a relative monthly series edited for all events" do
    # The first Monday of every month; 2 November is the first Monday.
    @relative %{
      "type" => "relativeMonthly",
      "interval" => 1,
      "daysOfWeek" => ["monday"],
      "index" => "first",
      "firstDayOfWeek" => "sunday"
    }

    setup do
      {:ok, master: put_in(@master, ["recurrence", "pattern"], @relative)}
    end

    # Graph merges the patch, so a body without `recurrence` keeps the
    # pattern as it is.
    test "a new title leaves the pattern as Outlook holds it", %{master: master} do
      assert SeriesPatch.build(master, edit(%{summary: "Monthly sync"})) ==
               {:ok, %{"subject" => "Monthly sync"}}
    end

    test "a new time on the same day leaves the pattern as Outlook holds it", %{master: master} do
      edit = edit(%{start_time: ~U[2026-11-02 09:00:00Z], end_time: ~U[2026-11-02 10:00:00Z]})

      assert {:ok, body} = SeriesPatch.build(master, edit)
      refute Map.has_key?(body, "recurrence")
      assert body["start"] == %{"dateTime" => "2026-06-01T10:00:00", "timeZone" => @zone}
    end

    test "a counted weekday chosen as its new rule is written as one", %{master: master} do
      assert {:ok, %{"recurrence" => %{"pattern" => pattern}}} =
               SeriesPatch.build(master, edit(%{recurrence_rule: "FREQ=MONTHLY;BYDAY=-1MO"}))

      assert %{"type" => "relativeMonthly", "daysOfWeek" => ["monday"], "index" => "last"} =
               pattern
    end

    test "a new rule Outlook has no pattern for is refused", %{master: master} do
      assert SeriesPatch.build(master, edit(%{recurrence_rule: "FREQ=MONTHLY;BYDAY=1MO,3MO"})) ==
               {:error, :rule_not_supported_by_outlook}
    end
  end

  describe "a new rule" do
    test "without an end keeps the master's range" do
      assert SeriesPatch.build(@master, edit(%{recurrence_rule: "FREQ=DAILY"})) ==
               {:ok,
                %{
                  "recurrence" => %{
                    "pattern" => %{"type" => "daily", "interval" => 1},
                    "range" => @range
                  }
                }}
    end

    test "with an end sends the range it states" do
      assert {:ok, %{"recurrence" => recurrence}} =
               SeriesPatch.build(@master, edit(%{recurrence_rule: "FREQ=DAILY;COUNT=5"}))

      assert recurrence["range"] == %{
               "type" => "numbered",
               "numberOfOccurrences" => 5,
               "startDate" => "2026-06-01"
             }
    end

    # The editor ended 7 December in Los Angeles, 08:00 on the 8th in Berlin.
    # Read in the master's zone the series would run a day longer.
    test "reads a stated end date in the zone the edit names" do
      edit =
        %{recurrence_rule: "FREQ=DAILY;UNTIL=20261208T075959Z"}
        |> edit()
        |> Map.put(:until_timezone, "America/Los_Angeles")

      assert {:ok, %{"recurrence" => %{"range" => range}}} = SeriesPatch.build(@master, edit)
      assert range["endDate"] == "2026-12-07"
    end

    # Rules cached before the week start was read from Graph state none; the
    # master's Sunday start decides which Sundays a fortnightly series keeps.
    test "that states no week start keeps the series' own" do
      rule = "FREQ=WEEKLY;INTERVAL=2;BYDAY=SU,MO"

      assert {:ok, %{"recurrence" => %{"pattern" => pattern}}} =
               SeriesPatch.build(@master, edit(%{recurrence_rule: rule}))

      assert pattern["firstDayOfWeek"] == "sunday"
    end

    # Graph answers firstDayOfWeek on a daily pattern too, as its default.
    test "that states no week start, for a series that was not weekly, starts on Monday" do
      master =
        put_in(@master, ["recurrence", "pattern"], %{
          "type" => "daily",
          "interval" => 1,
          "firstDayOfWeek" => "sunday"
        })

      rule = "FREQ=WEEKLY;INTERVAL=2;BYDAY=SU,MO"

      assert {:ok, %{"recurrence" => %{"pattern" => pattern}}} =
               SeriesPatch.build(master, edit(%{recurrence_rule: rule}))

      assert pattern["firstDayOfWeek"] == "monday"
    end

    test "that states a week start writes it over the series' own" do
      rule = "FREQ=WEEKLY;INTERVAL=2;BYDAY=SU,MO;WKST=MO"

      assert {:ok, %{"recurrence" => %{"pattern" => pattern}}} =
               SeriesPatch.build(@master, edit(%{recurrence_rule: rule}))

      assert pattern["firstDayOfWeek"] == "monday"
    end
  end

  # Graph would move a series on the 31st onto the last day of the shorter
  # months, so it is refused rather than written with dates nobody chose.
  describe "a series that would land on a day some months lack" do
    # A monthly series on the 30th from 30 July, at 09:00 in Berlin.
    @monthly_master %{
      @master
      | "start" => %{"dateTime" => "2026-07-30T07:00:00.0000000", "timeZone" => "UTC"},
        "end" => %{"dateTime" => "2026-07-30T08:00:00.0000000", "timeZone" => "UTC"},
        "recurrence" => %{
          "pattern" => %{"type" => "absoluteMonthly", "interval" => 1, "dayOfMonth" => 30},
          "range" => %{@range | "startDate" => "2026-07-30"}
        }
    }

    test "a new monthly rule on a series that starts on the 30th is refused" do
      edit = %{
        scope: :all,
        master_id: "master-1",
        start: ~U[2026-09-30 07:00:00Z],
        end: ~U[2026-09-30 08:00:00Z],
        changes: %{recurrence_rule: "FREQ=MONTHLY"}
      }

      assert SeriesPatch.build(@monthly_master, edit) == {:error, :day_missing_in_some_months}
    end

    test "a move from the 30th to the 31st is refused" do
      edit = %{
        scope: :all,
        master_id: "master-1",
        start: ~U[2026-09-30 07:00:00Z],
        end: ~U[2026-09-30 08:00:00Z],
        changes: %{start_time: ~U[2026-10-01 07:00:00Z], end_time: ~U[2026-10-01 08:00:00Z]}
      }

      assert SeriesPatch.build(@monthly_master, edit) == {:error, :day_missing_in_some_months}
    end
  end
end
