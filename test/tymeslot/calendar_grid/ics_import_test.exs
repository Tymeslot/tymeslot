defmodule Tymeslot.CalendarGrid.IcsImportTest do
  @moduledoc """
  Covers importing an uploaded `.ics` file into a calendar: what `plan/1`
  reads out of a file, which calendars `target/3` accepts, what `run/3`
  writes to the provider, and the side effects `CalendarGrid.import_ics/5`
  adds on top (availability dropped, the calendar synced).
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :calendar
  @moduletag :integration

  import Mox
  import Tymeslot.Factory

  alias Tymeslot.Availability.Cache
  alias Tymeslot.CalendarGrid
  alias Tymeslot.CalendarGrid.IcsImport
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Integrations.Calendar.Utils.EventValidator
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  setup :verify_on_exit!

  defp ics(vevents) do
    Enum.join(
      ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Test//EN"] ++ vevents ++ ["END:VCALENDAR"],
      "\r\n"
    )
  end

  defp vevent(lines), do: Enum.join(["BEGIN:VEVENT"] ++ lines ++ ["END:VEVENT"], "\r\n")

  defp timed(uid, summary, start, finish, extra \\ []) do
    vevent(["UID:#{uid}", "SUMMARY:#{summary}", "DTSTART:#{start}", "DTEND:#{finish}"] ++ extra)
  end

  defp plan!(content) do
    {:ok, plan} = IcsImport.plan(content)
    plan
  end

  describe "plan/1" do
    test "reads a timed event's title, place, description and UTC timing" do
      plan =
        plan!(
          ics([
            timed("a@x", "Dentist", "20261105T090000Z", "20261105T093000Z", [
              "LOCATION:High Street 4",
              "DESCRIPTION:Bring the forms"
            ])
          ])
        )

      assert [event] = plan.events
      assert event.summary == "Dentist"
      assert event.location == "High Street 4"
      assert event.description == "Bring the forms"
      assert event.start_time == ~U[2026-11-05 09:00:00Z]
      assert event.end_time == ~U[2026-11-05 09:30:00Z]
      assert event.all_day == false
      assert plan.series == 0
    end

    test "reads a DATE-valued event as all-day with its exclusive end date" do
      plan =
        plan!(
          ics([
            vevent([
              "UID:holiday@x",
              "SUMMARY:Holiday",
              "DTSTART;VALUE=DATE:20261224",
              "DTEND;VALUE=DATE:20261227"
            ])
          ])
        )

      assert [%{all_day: true, start_time: ~D[2026-12-24], end_time: ~D[2026-12-27]}] =
               plan.events
    end

    test "drops organiser and attendees so the import invites nobody" do
      plan =
        plan!(
          ics([
            timed("m@x", "Planning", "20261105T090000Z", "20261105T100000Z", [
              "ORGANIZER;CN=Boss:mailto:boss@example.com",
              "ATTENDEE;CN=Ada:mailto:ada@example.com"
            ])
          ])
        )

      assert [event] = plan.events
      refute Map.has_key?(event, :attendees)
      refute Map.has_key?(event, :organizer)
    end

    test "keeps a free event free" do
      plan =
        plan!(
          ics([
            timed("f@x", "Focus", "20261105T090000Z", "20261105T100000Z", ["TRANSP:TRANSPARENT"])
          ])
        )

      assert [%{transparency: :transparent}] = plan.events
    end

    test "leaves cancelled events out and counts them" do
      plan =
        plan!(
          ics([
            timed("keep@x", "Kept", "20261105T090000Z", "20261105T100000Z"),
            timed("gone@x", "Gone", "20261106T090000Z", "20261106T100000Z", ["STATUS:CANCELLED"])
          ])
        )

      assert Enum.map(plan.events, & &1.summary) == ["Kept"]
      assert plan.cancelled == 1
    end

    test "accepts a file starting with a byte-order mark" do
      content =
        <<0xEF, 0xBB, 0xBF>> <> ics([timed("b@x", "BOM", "20261105T090000Z", "20261105T100000Z")])

      assert {:ok, %{events: [%{summary: "BOM"}]}} = IcsImport.plan(content)
    end

    test "rejects content that is not a calendar" do
      assert IcsImport.plan("just some text") == {:error, :invalid_file}
      assert IcsImport.plan(<<0xFF, 0xFE, 0x00>>) == {:error, :invalid_file}
    end

    test "rejects a calendar with nothing to import" do
      assert IcsImport.plan(ics([])) == {:error, :no_events}

      only_cancelled =
        ics([timed("c@x", "Off", "20261105T090000Z", "20261105T100000Z", ["STATUS:CANCELLED"])])

      assert IcsImport.plan(only_cancelled) == {:error, :no_events}
    end

    test "rejects a file over the event cap unread, in any case" do
      vevent = "BEGIN:VEVENT\r\nEND:VEVENT\r\n"
      many = ics([String.duplicate(vevent, IcsImport.max_file_events() + 1)])

      assert IcsImport.plan(many) == {:error, :too_many_events}
      assert IcsImport.plan(String.downcase(many)) == {:error, :too_many_events}

      assert IcsImport.plan(String.replace(many, "VEVENT", "Vevent")) ==
               {:error, :too_many_events}
    end

    test "rejects a file over the size cap" do
      assert IcsImport.plan(:binary.copy("x", IcsImport.max_bytes() + 1)) == {:error, :too_large}
    end

    test "refuses a file of more lines than a calendar holds, however few its bytes" do
      padded = timed("a", "Padded", "20260810T090000Z", "20260810T100000Z", [])

      content =
        ics([String.replace(padded, "\r\nEND:", String.duplicate("\rX:", 600_000) <> "\r\nEND:")])

      assert byte_size(content) < IcsImport.max_bytes()
      assert IcsImport.plan(content) == {:error, :too_large}
    end

    test "reads a floating time as a wall-clock time in the given zone, series and all" do
      content =
        ics([
          timed("f@x", "Floating", "20261102T100000", "20261102T110000", [
            "RRULE:FREQ=DAILY;COUNT=3",
            "EXDATE:20261103T100000"
          ])
        ])

      assert {:ok, %{events: [event]}} = IcsImport.plan(content, "Europe/Berlin")
      assert event.start_time == ~U[2026-11-02 09:00:00Z]
      assert event.end_time == ~U[2026-11-02 10:00:00Z]
      assert event.timezone == "Europe/Berlin"
      assert event.recurrence_exceptions == [~U[2026-11-03 09:00:00Z]]
    end

    test "reads a floating time in the zone the file states for itself, before the given one" do
      floating = ics([timed("f@x", "Floating", "20261102T100000", "20261102T110000")])
      stated = &String.replace(floating, "PRODID:", "X-WR-TIMEZONE:#{&1}\r\nPRODID:")

      assert {:ok, %{events: [event]}} =
               IcsImport.plan(stated.("America/New_York"), "Europe/Berlin")

      assert event.start_time == ~U[2026-11-02 15:00:00Z]
      assert event.timezone == "America/New_York"

      assert {:ok, %{events: [event]}} = IcsImport.plan(stated.("Mars/Olympus"), "Europe/Berlin")
      assert event.start_time == ~U[2026-11-02 09:00:00Z]
      assert event.timezone == "Europe/Berlin"
    end

    test "leaves a UTC time alone whatever zone is given" do
      content = ics([timed("u@x", "UTC", "20261102T100000Z", "20261102T110000Z")])

      assert {:ok, %{events: [%{start_time: ~U[2026-11-02 10:00:00Z]}]}} =
               IcsImport.plan(content, "Europe/Berlin")
    end

    test "gives a series in UTC that as its zone, and leaves out an event in an unknown one" do
      mars =
        vevent([
          "UID:m@x",
          "SUMMARY:Mars",
          "DTSTART;TZID=Mars/Olympus:20261102T100000",
          "DTEND;TZID=Mars/Olympus:20261102T110000"
        ])

      zoneless =
        timed("z@x", "Zoneless series", "20261102T100000Z", "20261102T110000Z", [
          "RRULE:FREQ=DAILY;COUNT=2"
        ])

      plan = plan!(ics([mars, zoneless]))

      assert [%{summary: "Zoneless series", timezone: "Etc/UTC"}] = plan.events
      assert plan.unreadable == 1
      assert IcsImport.plan(ics([mars])) == {:error, :unreadable_events}
    end

    test "gives an end the value type of its start" do
      plan =
        plan!(
          ics([
            vevent([
              "UID:a@x",
              "SUMMARY:Date to time",
              "DTSTART;VALUE=DATE:20261005",
              "DTEND:20261007T100000Z"
            ]),
            vevent([
              "UID:b@x",
              "SUMMARY:Time to date",
              "DTSTART:20261005T090000Z",
              "DTEND;VALUE=DATE:20261006"
            ]),
            vevent([
              "UID:c@x",
              "SUMMARY:Ends before it starts",
              "DTSTART;VALUE=DATE:20261005",
              "DTEND:20261004T100000Z"
            ])
          ])
        )

      assert Enum.map(plan.events, &{&1.summary, &1.end_time}) == [
               {"Date to time", ~D[2026-10-07]},
               {"Time to date", ~U[2026-10-06 00:00:00Z]},
               {"Ends before it starts", ~D[2026-10-06]}
             ]
    end

    # A zone no known clock matches, so the event keeps it.
    test "ends an event on the day its date names in a zone only the file defines" do
      zone = fn name, offset ->
        [
          "BEGIN:VTIMEZONE",
          "TZID:#{name}",
          "BEGIN:STANDARD",
          "DTSTART:16010101T000000",
          "TZOFFSETFROM:#{offset}",
          "TZOFFSETTO:#{offset}",
          "END:STANDARD",
          "END:VTIMEZONE"
        ]
      end

      ends_on = fn uid, name, date ->
        vevent([
          "UID:#{uid}@x",
          "SUMMARY:#{uid}",
          "DTSTART;TZID=#{name}:20261005T180000",
          "DTEND;VALUE=DATE:#{date}"
        ])
      end

      plan =
        plan!(
          ics(
            zone.("West", "-0737") ++
              zone.("East", "+0737") ++
              [
                ends_on.("west", "West", "20261006"),
                ends_on.("east", "East", "20261006"),
                ends_on.("same day", "West", "20261005")
              ]
          )
        )

      assert Enum.map(plan.events, &{&1.summary, &1.start_time, &1.end_time}) == [
               {"west", ~U[2026-10-06 01:37:00Z], ~U[2026-10-06 07:37:00Z]},
               {"east", ~U[2026-10-05 10:23:00Z], ~U[2026-10-05 16:23:00Z]},
               {"same day", ~U[2026-10-06 01:37:00Z], ~U[2026-10-06 02:37:00Z]}
             ]
    end

    test "strips null bytes from the text it writes" do
      plan =
        plan!(
          ics([
            timed("n@x", "Den\x00tist", "20261105T090000Z", "20261105T093000Z", [
              "LOCATION:High\x00 Street",
              "DESCRIPTION:Bring\x00 forms"
            ])
          ])
        )

      assert [%{summary: "Dentist", location: "High Street", description: "Bring forms"}] =
               plan.events
    end

    test "sums up a file with more events than one import writes instead of planning it" do
      events =
        for n <- 0..IcsImport.max_events(),
            do: timed("e#{n}@x", "E#{n}", "20261105T090000Z", "20261105T100000Z")

      assert {:error, {:too_many_events, %{events: 1_001}}} = IcsImport.plan(ics(events))
    end
  end

  describe "target/3" do
    setup do
      user = insert(:user)
      %{user: user}
    end

    test "accepts the user's own writable calendar", %{user: user} do
      integration = insert(:calendar_integration, user: user, calendar_list: calendars())

      assert {:ok, %{integration: %{id: id}, calendar_id: "/cal/home/"}} =
               IcsImport.target(user.id, integration.id, "/cal/home/")

      assert id == integration.id
    end

    test "accepts no calendar for an integration whose calendars are undiscovered", %{user: user} do
      integration = insert(:calendar_integration, user: user, calendar_list: [])

      assert {:ok, %{calendar_id: nil}} = IcsImport.target(user.id, integration.id, nil)
    end

    test "refuses another user's integration", %{user: user} do
      other = insert(:calendar_integration, user: insert(:user))

      assert IcsImport.target(user.id, other.id, nil) == {:error, :not_found}
    end

    test "refuses an inactive integration", %{user: user} do
      integration = insert(:calendar_integration, user: user, is_active: false)

      assert IcsImport.target(user.id, integration.id, nil) == {:error, :not_found}
    end

    test "refuses a subscribed feed, which is read-only", %{user: user} do
      feed = insert(:calendar_integration, user: user, provider: "ics_url")

      assert IcsImport.target(user.id, feed.id, nil) == {:error, :not_found}
    end

    test "refuses a calendar that is read-only or not the integration's", %{user: user} do
      integration = insert(:calendar_integration, user: user, calendar_list: calendars())

      assert IcsImport.target(user.id, integration.id, "/cal/holidays/") == {:error, :not_found}
      assert IcsImport.target(user.id, integration.id, "/cal/elsewhere/") == {:error, :not_found}
      assert IcsImport.target(user.id, integration.id, nil) == {:error, :not_found}
    end
  end

  # The parser reads a timed DTSTART with no end as a moment, which a calendar
  # write refuses; an import writes a real event, so it takes an hour.
  describe "a timed event with no usable end" do
    setup do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user, calendar_list: calendars())
      {:ok, target} = IcsImport.target(user.id, integration.id, "/cal/home/")

      plan =
        plan!(
          ics([
            vevent(["UID:bare@x", "SUMMARY:Bare start", "DTSTART:20261105T090000Z"]),
            vevent([
              "UID:back@x",
              "SUMMARY:Ends before it starts",
              "DTSTART:20261106T090000Z",
              "DTEND:20261106T080000Z"
            ])
          ])
        )

      %{target: target, plan: plan}
    end

    test "is planned to last an hour", %{plan: plan} do
      assert Enum.map(plan.events, &{&1.summary, &1.end_time}) == [
               {"Bare start", ~U[2026-11-05 10:00:00Z]},
               {"Ends before it starts", ~U[2026-11-06 10:00:00Z]}
             ]
    end

    # The provider write validates its event as `Calendar.Runtime.Operations` does.
    test "imports, rather than failing the write", ctx do
      expect(Tymeslot.CalendarMock, :create_event, 2, fn data, _context ->
        case EventValidator.validate(data) do
          {:ok, _data} -> {:ok, CreatedEvent.new(data.uid)}
          {:error, _changeset} = refused -> refused
        end
      end)

      assert %{total: 2, created: 2, failed: 0, halted: nil} = IcsImport.run(ctx.target, ctx.plan)
    end
  end

  describe "run/3" do
    setup do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user, calendar_list: calendars())
      {:ok, target} = IcsImport.target(user.id, integration.id, "/cal/home/")

      plan =
        plan!(
          ics([
            timed("one@x", "One", "20261105T090000Z", "20261105T100000Z", [
              "ATTENDEE:mailto:ada@example.com"
            ]),
            timed("two@x", "Two", "20261106T090000Z", "20261106T100000Z")
          ])
        )

      %{user: user, integration: integration, target: target, plan: plan}
    end

    test "writes every event to the chosen calendar under a fresh UID", ctx do
      test_pid = self()

      expect(Tymeslot.CalendarMock, :create_event, 2, fn data, context ->
        send(test_pid, {:written, data, context})
        {:ok, CreatedEvent.new(data.uid)}
      end)

      assert %{total: 2, created: 2, failed: 0, halted: nil} = IcsImport.run(ctx.target, ctx.plan)

      assert_received {:written, %{summary: "One"} = one, {integration_id, user_id}}
      assert_received {:written, %{summary: "Two"} = two, _context}

      assert integration_id == ctx.integration.id
      assert user_id == ctx.user.id
      assert one.calendar_id == "/cal/home/"
      assert one.calendar_integration_id == ctx.integration.id
      refute one.uid in ["one@x", two.uid]
      refute Map.has_key?(one, :attendees)
    end

    test "writes an event that lists its dates on each of them, as separate events", ctx do
      test_pid = self()

      expect(Tymeslot.CalendarMock, :create_event, 3, fn data, _context ->
        send(test_pid, {:written, data.uid, data.start_time, data.end_time})
        {:ok, CreatedEvent.new(data.uid)}
      end)

      listed = ["RDATE:20261109T090000Z,20261112T130000Z"]
      shift = timed("shift@x", "Shift", "20261105T090000Z", "20261105T100000Z", listed)

      assert %{total: 3, created: 3} = IcsImport.run(ctx.target, plan!(ics([shift])))

      assert_received {:written, first, ~U[2026-11-05 09:00:00Z], ~U[2026-11-05 10:00:00Z]}
      assert_received {:written, second, ~U[2026-11-09 09:00:00Z], ~U[2026-11-09 10:00:00Z]}
      assert_received {:written, third, ~U[2026-11-12 13:00:00Z], ~U[2026-11-12 14:00:00Z]}
      assert [first, second, third] == Enum.uniq([first, second, third])
    end

    test "counts a failed write and carries on with the rest", ctx do
      expect(Tymeslot.CalendarMock, :create_event, 2, fn
        %{summary: "One"}, _context -> {:error, :network_error}
        data, _context -> {:ok, CreatedEvent.new(data.uid)}
      end)

      assert %{created: 1, failed: 1, failed_titles: ["One"], halted: nil} =
               IcsImport.run(ctx.target, ctx.plan)
    end

    test "counts an event the provider raises on as failed and carries on", ctx do
      expect(Tymeslot.CalendarMock, :create_event, 2, fn
        %{summary: "One"}, _context -> raise FunctionClauseError
        data, _context -> {:ok, CreatedEvent.new(data.uid)}
      end)

      assert %{created: 1, failed: 1, failed_titles: ["One"], halted: nil} =
               IcsImport.run(ctx.target, ctx.plan)
    end

    test "stops when the provider refuses the credentials", ctx do
      expect(Tymeslot.CalendarMock, :create_event, 1, fn _data, _context ->
        {:error, :unauthorized}
      end)

      assert %{created: 0, failed: 1, halted: :unauthorized} = IcsImport.run(ctx.target, ctx.plan)
    end

    test "stops after a run of failures, taking the provider to be down", ctx do
      events =
        for n <- 1..8,
            do: %{summary: "E#{n}", start_time: ~U[2026-11-05 09:00:00Z], all_day: false}

      expect(Tymeslot.CalendarMock, :create_event, 5, fn _data, _context ->
        {:error, :timeout}
      end)

      assert %{created: 0, failed: 5, halted: :unavailable} =
               IcsImport.run(ctx.target, %{events: events})
    end

    test "starts the count again after a write that succeeds", ctx do
      events =
        for n <- 1..9,
            do: %{summary: "E#{n}", start_time: ~U[2026-11-05 09:00:00Z], all_day: false}

      expect(Tymeslot.CalendarMock, :create_event, 9, fn
        %{summary: "E5"} = data, _context -> {:ok, CreatedEvent.new(data.uid)}
        _data, _context -> {:error, :timeout}
      end)

      assert %{created: 1, failed: 8, halted: nil} = IcsImport.run(ctx.target, %{events: events})
    end

    test "counts a series whose rule Outlook refuses apart from failures, and writes the rest",
         ctx do
      test_pid = self()

      expect(Tymeslot.CalendarMock, :create_event, 2, fn
        %{summary: "One"}, _context ->
          {:error, :rule_not_supported_by_outlook}

        data, _context ->
          send(test_pid, {:written, data.summary})
          {:ok, CreatedEvent.new(data.uid)}
      end)

      assert %{created: 1, failed: 0, failed_titles: [], rules_refused: 1, halted: nil} =
               IcsImport.run(ctx.target, ctx.plan)

      assert_received {:written, "Two"}
    end

    # A refused rule is the calendar answering, not the calendar being down,
    # so a file full of such series must not stop the import as unavailable.
    test "carries on past a run of refused rules", ctx do
      refused =
        for n <- 1..6,
            do: %{
              summary: "R#{n}",
              start_time: ~U[2026-11-05 09:00:00Z],
              all_day: false,
              recurrence_rule: "FREQ=MONTHLY;BYDAY=2TU,-1FR"
            }

      last = %{summary: "Last", start_time: ~U[2026-11-06 09:00:00Z], all_day: false}
      test_pid = self()

      expect(Tymeslot.CalendarMock, :create_event, 7, fn
        %{summary: "Last"} = data, _context ->
          send(test_pid, {:written, data.summary})
          {:ok, CreatedEvent.new(data.uid)}

        _data, _context ->
          {:error, :rule_not_supported_by_outlook}
      end)

      assert %{created: 1, failed: 0, rules_refused: 6, halted: nil} =
               IcsImport.run(ctx.target, %{events: refused ++ [last]})

      assert_received {:written, "Last"}
    end

    test "stops at once when the provider's circuit breaker is open", ctx do
      expect(Tymeslot.CalendarMock, :create_event, 1, fn _data, _context ->
        {:error, :circuit_open}
      end)

      assert %{failed: 1, halted: :circuit_open} = IcsImport.run(ctx.target, ctx.plan)
    end

    test "reports progress after each event", ctx do
      test_pid = self()

      stub(Tymeslot.CalendarMock, :create_event, fn data, _context ->
        {:ok, CreatedEvent.new(data.uid)}
      end)

      IcsImport.run(ctx.target, ctx.plan, on_progress: &send(test_pid, {:progress, &1}))

      assert_received {:progress, 1}
      assert_received {:progress, 2}
    end

    test "passes a series' exclusions to the provider, and counts them dropped on Outlook", ctx do
      plan =
        plan!(
          ics([
            timed("s@x", "Series", "20261102T090000Z", "20261102T100000Z", [
              "RRULE:FREQ=DAILY;COUNT=5",
              "EXDATE:20261103T090000Z"
            ])
          ])
        )

      test_pid = self()

      stub(Tymeslot.CalendarMock, :create_event, fn data, _context ->
        send(test_pid, {:exceptions, data.recurrence_exceptions})
        {:ok, CreatedEvent.new(data.uid)}
      end)

      assert %{exclusions_dropped: 0} = IcsImport.run(ctx.target, plan)
      assert_received {:exceptions, [~U[2026-11-03 09:00:00Z]]}

      outlook = insert(:calendar_integration, user: ctx.user, provider: "outlook")
      {:ok, outlook_target} = IcsImport.target(ctx.user.id, outlook.id, nil)

      assert %{exclusions_dropped: 1} = IcsImport.run(outlook_target, plan)
    end

    test "counts refused month-end series among the refused rules, not the failures", ctx do
      series =
        for n <- 1..6 do
          timed("m#{n}@x", "Close #{n}", "20260131T090000Z", "20260131T100000Z", [
            "RRULE:FREQ=MONTHLY"
          ])
        end

      plan =
        plan!(ics(series ++ [timed("last@x", "Last", "20261105T090000Z", "20261105T100000Z")]))

      stub(Tymeslot.CalendarMock, :create_event, fn
        %{recurrence_rule: "FREQ=MONTHLY"}, _context -> {:error, :day_missing_in_some_months}
        data, _context -> {:ok, CreatedEvent.new(data.uid)}
      end)

      # Six in a row would halt the import as `:unavailable` were they failures.
      assert %{
               created: 1,
               failed: 0,
               failed_titles: [],
               rules_refused: 6,
               month_end_refused: 6,
               halted: nil
             } = IcsImport.run(ctx.target, plan)
    end
  end

  describe "CalendarGrid.import_ics/5" do
    setup do
      user = insert(:user)
      integration = insert(:calendar_integration, user: user, calendar_list: [])

      plan = plan!(ics([timed("one@x", "One", "20261105T090000Z", "20261105T100000Z")]))
      %{user: user, integration: integration, plan: plan}
    end

    test "drops the user's cached availability and syncs the calendar", ctx do
      key = Cache.booking_window_events_key(ctx.user.id)
      :ok = Cache.put(key, :cached)

      expect(Tymeslot.CalendarMock, :create_event, fn data, _context ->
        {:ok, CreatedEvent.new(data.uid)}
      end)

      assert {:ok, %{created: 1}} =
               CalendarGrid.import_ics(ctx.user.id, ctx.integration.id, nil, ctx.plan)

      assert Cache.get_or_compute(key, fn -> :recomputed end) == :recomputed

      assert_enqueued(
        worker: SyncCalDavCalendarWorker,
        args: %{"calendar_integration_id" => ctx.integration.id}
      )
    end

    test "writes nothing while another import of the user's runs", ctx do
      test_pid = self()

      holder =
        spawn(fn ->
          IcsImport.exclusively(ctx.user.id, fn ->
            send(test_pid, :claimed)

            receive do
              :release -> :ok
            end
          end)
        end)

      assert_receive :claimed
      expect(Tymeslot.CalendarMock, :create_event, 0, fn _data, _context -> :unreachable end)

      assert CalendarGrid.ics_import_running?(ctx.user.id)

      assert CalendarGrid.import_ics(ctx.user.id, ctx.integration.id, nil, ctx.plan) ==
               {:error, :already_running}

      ref = Process.monitor(holder)
      send(holder, :release)
      assert_receive {:DOWN, ^ref, :process, ^holder, _reason}
      refute CalendarGrid.ics_import_running?(ctx.user.id)
    end

    test "frees the claim when the import crashes", ctx do
      assert_raise RuntimeError, fn ->
        IcsImport.exclusively(ctx.user.id, fn -> raise "boom" end)
      end

      refute CalendarGrid.ics_import_running?(ctx.user.id)
    end

    test "writes nothing to a calendar the user does not own", ctx do
      other = insert(:calendar_integration, user: insert(:user))

      assert CalendarGrid.import_ics(ctx.user.id, other.id, nil, ctx.plan) == {:error, :not_found}
      refute_enqueued(worker: SyncCalDavCalendarWorker)
    end
  end

  defp calendars do
    [
      %{id: "/cal/home/", path: "/cal/home/", name: "Home", selected: true},
      %{
        id: "/cal/holidays/",
        path: "/cal/holidays/",
        name: "Holidays",
        selected: true,
        read_only: true
      }
    ]
  end
end
