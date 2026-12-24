defmodule Tymeslot.Workers.SyncCalDavCalendarWorker.RefusedCalendarTest do
  @moduledoc """
  A server that answers 403 for one calendar while it lets others be read has
  withdrawn that calendar's share, not rejected the account's password. The
  others go on syncing, the account stays connected and healthy, and its owner
  is told which calendar it is, by email too when it blocks times and so
  closes the booking page. Only when no calendar can be read is a 403
  taken for rejected credentials, and only a refused calendar that bookings
  are written to asks the host to choose another.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integrations

  use Oban.Testing, repo: Tymeslot.Repo

  import Mox, only: [stub: 3]
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.ClockHelpers
  import Tymeslot.WorkerTestHelpers, only: [insert_unhealthy_health_row: 4]

  alias Ecto.Changeset
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.SyncSchedule
  alias Tymeslot.Integrations.HealthCheck
  alias Tymeslot.Integrations.HealthCheck.IntegrationHealthStateQueries
  alias Tymeslot.Integrations.Shared.StoredReason
  alias Tymeslot.Workers.EmailWorker
  alias Tymeslot.Workers.SyncCalDavCalendarWorker

  @own "/calendars/user/own/"
  @team "/calendars/user/team/"
  @club "/calendars/user/club/"

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
    with_scoped_config(:tymeslot, :caldav_reauth_after_failed_cycles, 3)
    :ok
  end

  for {position, paths} <- [
        first: [@team, @own, @club],
        middle: [@own, @team, @club],
        last: [@own, @club, @team]
      ],
      tier <- [1, 2, 3] do
    test "a refused calendar listed #{position} leaves the others syncing on tier #{tier}" do
      integration = integration(calendar_paths: unquote(paths), caldav_sync_tier: unquote(tier))
      serve(%{@team => 403})

      for _cycle <- 1..4, do: assert(:ok = sync(integration))

      assert cached_calendars(integration) == [@club, @own]

      reloaded = Repo.reload!(integration)
      refute reloaded.needs_reauth
      assert rejections(integration) == 0
      assert sync_failures(integration) == 0

      assert StoredReason.translate(reloaded.sync_error) ==
               "The calendar server refused access to the calendar “Team”, so your booking page offers no times. Ask its owner to share it with you again or, to offer times without it, set it to “Show only” or deselect it."
    end
  end

  test "a calendar the account has no name for is named by its path" do
    integration = integration(calendar_paths: [@own, @team], calendar_list: [])
    serve(%{@team => 403})

    assert :ok = sync(integration)
    assert StoredReason.translate(Repo.reload!(integration).sync_error) =~ "“#{@team}”"
  end

  test "the refusal of one calendar ends a run of rejected passwords" do
    integration = integration()
    password_rejected = Map.new([@own, @team, @club], &{&1, 401})

    serve(password_rejected)
    assert {:discard, _reason} = sync(integration)
    assert {:discard, _reason} = sync(integration)
    assert rejections(integration) == 2

    serve(%{@team => 403})
    assert :ok = sync(integration)
    assert rejections(integration) == 0

    serve(password_rejected)
    assert {:discard, _reason} = sync(integration)
    assert {:discard, _reason} = sync(integration)
    refute Repo.reload!(integration).needs_reauth
  end

  test "a server refusing every calendar has rejected the credentials" do
    integration = integration()
    serve(Map.new([@own, @team, @club], &{&1, 403}))

    assert {:discard, _reason} = sync(integration)
    assert {:discard, _reason} = sync(integration)
    refute Repo.reload!(integration).needs_reauth

    assert {:discard, _reason} = sync(integration)

    assert %{needs_reauth: true, reauth_cause: :rejected_credentials} =
             Repo.reload!(integration)
  end

  # Bookings cannot be written to it, and none is chosen in its place.
  test "a refused booking calendar asks the host to choose another once the refusal lasts" do
    integration = integration(default_booking_calendar_id: @team)
    serve(%{@team => 403})

    for _cycle <- 1..2 do
      assert {:discard, reason} = sync(integration)
      assert SyncCalDavCalendarWorker.expected_outcome?(reason)
      refute Repo.reload!(integration).needs_reauth
    end

    refute_enqueued(worker: EmailWorker)

    assert {:discard, reason} = sync(integration)
    assert SyncCalDavCalendarWorker.expected_outcome?(reason)

    flagged = Repo.reload!(integration)
    assert flagged.needs_reauth
    assert flagged.reauth_cause == :calendar_refused

    assert flagged.sync_error ==
             "The CalDAV server refuses access to the booking calendar. Please reconnect the integration and select a different calendar."

    assert flagged.default_booking_calendar_id == @team
    assert Enum.all?(flagged.calendar_list, & &1.selected)
    assert cached_calendars(integration) == [@club, @own]

    assert_enqueued(
      worker: EmailWorker,
      args: %{
        "action" => "send_integration_reauth_notification",
        "integration_id" => integration.id
      }
    )
  end

  test "a booking calendar readable again before the third refusal is not flagged" do
    integration = integration(default_booking_calendar_id: @team)
    serve(%{@team => 403})
    assert {:discard, _reason} = sync(integration)
    assert {:discard, _reason} = sync(integration)

    serve(%{})
    assert :ok = sync(integration)

    serve(%{@team => 403})
    assert {:discard, _reason} = sync(integration)
    refute Repo.reload!(integration).needs_reauth
  end

  # The booking page reads its calendars live, and offers no times while one
  # that blocks them cannot be read.
  describe "a refused calendar that blocks times" do
    test "is emailed about once, however long the refusal lasts" do
      integration = integration()
      serve(%{@team => 403})

      for _cycle <- 1..2, do: assert(:ok = sync(integration))
      assert [email] = unreadable_emails(integration)

      # It leaves two more syncs time to find the refusal over.
      assert DateTime.diff(email.scheduled_at, DateTime.utc_now(), :minute) in 30..60

      # A day after it went out, the record alone keeps it from being repeated.
      assert :ok = deliver(email)
      a_day_passes(email)
      for _cycle <- 1..2, do: assert(:ok = sync(integration))

      assert [email] = unreadable_emails(integration)
      assert email.args["calendar_id"] == @team
      assert email.args["user_id"] == integration.user_id
      assert Repo.reload!(integration).reads_refused_calendar_id == @team

      assert Calendar.booking_page_health(integration.user_id) == {:calendars_refused, ["Team"]}
    end

    test "is emailed about again when it is refused anew" do
      integration = integration()
      serve(%{@team => 403})
      assert :ok = sync(integration)
      [first] = unreadable_emails(integration)

      serve(%{})
      assert :ok = sync(integration)
      assert Repo.reload!(integration).reads_refused_calendar_id == nil
      assert Calendar.booking_page_health(integration.user_id) == :taking_bookings

      assert {:discard, _reason} = deliver(first)

      serve(%{@team => 403})
      assert :ok = sync(integration)
      assert [_second] = unreadable_emails(integration)
    end

    test "is emailed about once the day is over when it is refused anew within it and lasts" do
      integration = integration()
      serve(%{@team => 403})
      assert :ok = sync(integration)
      [first] = unreadable_emails(integration)
      assert :ok = deliver(first)

      serve(%{})
      assert :ok = sync(integration)
      serve(%{@team => 403})
      for _cycle <- 1..2, do: assert(:ok = sync(integration))
      assert [_first] = unreadable_emails(integration)

      a_day_passes(first)
      for _cycle <- 1..2, do: assert(:ok = sync(integration))

      assert [second] = unreadable_emails(integration) -- [Repo.reload!(first)]
      assert :ok = deliver(second)
      a_day_passes(second)
      assert :ok = sync(integration)
      assert length(unreadable_emails(integration)) == 2
    end

    test "is emailed about after all when the integration was off as the email ran" do
      integration = integration()
      serve(%{@team => 403})
      assert :ok = sync(integration)
      [dropped] = unreadable_emails(integration)

      integration |> Changeset.change(is_active: false) |> Repo.update!()
      assert {:discard, _reason} = deliver(dropped)
      assert unreadable_emails(integration) == []

      integration |> Repo.reload!() |> Changeset.change(is_active: true) |> Repo.update!()
      assert :ok = sync(integration)
      assert [email] = unreadable_emails(integration)
      assert :ok = deliver(email)
    end

    test "a server that keeps changing its answer sends one email a day" do
      integration = integration()

      for _turn <- 1..3 do
        serve(%{@team => 403})
        assert :ok = sync(integration)
        serve(%{})
        assert :ok = sync(integration)
      end

      assert length(unreadable_emails(integration)) == 1
    end

    test "is not emailed about once it is set to show only" do
      integration = integration(calendar_list: calendar_list(%{blocks_availability: false}))
      serve(%{@team => 403})

      assert :ok = sync(integration)

      assert unreadable_emails(integration) == []
      assert Calendar.booking_page_health(integration.user_id) == :taking_bookings

      assert StoredReason.translate(Repo.reload!(integration).sync_error) ==
               "The calendar server refused access to the calendar “Team”. Ask its owner to share it with you again, or deselect it in Tymeslot."
    end

    test "opens the page as soon as its host sets it to show only" do
      integration = integration()
      serve(%{@team => 403})
      assert :ok = sync(integration)

      assert {:ok, _shown} =
               Calendar.set_calendar_state(integration.user_id, integration.id, @team, :show)

      assert Calendar.booking_page_health(integration.user_id) == :taking_bookings

      assert :ok = sync(integration)
      assert Repo.reload!(integration).reads_refused_calendar_id == nil
    end

    test "is the one reported beside a refused calendar shown only" do
      integration =
        integration(
          calendar_paths: [@team, @own, @club],
          calendar_list: calendar_list(%{blocks_availability: false})
        )

      serve(%{@team => 403, @club => 403})
      assert :ok = sync(integration)

      assert [%{args: %{"calendar_id" => @club}}] = unreadable_emails(integration)
      assert StoredReason.translate(Repo.reload!(integration).sync_error) =~ "“Club”"
    end

    for {failure, club} <- [
          {"whose events were lost", :empty},
          {"listed without its events' data", :withheld},
          {"whose server broke", 503}
        ] do
      test "is told of beside a calendar #{failure}, and ends beside it too" do
        integration = integration()
        insert_confirmed_events(integration, @club, Enum.map(1..10, &"cached-#{&1}"))

        serve(%{@team => 403, @club => unquote(club)})
        assert {:discard, _reason} = sync(integration)

        assert [%{args: %{"calendar_id" => @team}}] = unreadable_emails(integration)
        assert Calendar.booking_page_health(integration.user_id) == {:calendars_refused, ["Team"]}

        serve(%{@club => unquote(club)})
        assert {:discard, _reason} = sync(integration)
        assert Repo.reload!(integration).reads_refused_calendar_id == nil
      end
    end

    test "is told of when it is shared as busy times only" do
      integration = integration(calendar_list: calendar_list(%{free_busy_only: true}))
      serve(%{@team => 403})

      assert {:discard, _reason} = sync(integration)

      assert [%{args: %{"calendar_id" => @team}}] = unreadable_emails(integration)
      assert Calendar.booking_page_health(integration.user_id) == {:calendars_refused, ["Team"]}
    end

    test "is not blamed when the server refuses the login" do
      integration = integration(calendar_list: calendar_list(%{free_busy_only: true}))
      serve(Map.new([@own, @team, @club], &{&1, 403}))

      assert {:discard, _reason} = sync(integration)

      assert unreadable_emails(integration) == []
      assert Repo.reload!(integration).reads_refused_calendar_id == nil
    end

    test "stays the one recorded while another is refused with it" do
      integration = integration(calendar_paths: [@own, @club, @team])
      serve(%{@team => 403})
      assert :ok = sync(integration)

      serve(%{@team => 403, @club => 403})
      assert :ok = sync(integration)

      assert Repo.reload!(integration).reads_refused_calendar_id == @team
      assert [_one] = unreadable_emails(integration)
    end

    test "stays recorded over a sync that failed" do
      integration = integration()
      serve(%{@team => 403})
      assert :ok = sync(integration)

      serve(Map.new([@own, @team, @club], &{&1, 503}))
      assert {:discard, _reason} = sync(integration)

      assert Repo.reload!(integration).reads_refused_calendar_id == @team
    end
  end

  describe "a refused calendar only a meeting type books into" do
    setup do
      integration = integration()

      meeting_type =
        insert(:meeting_type,
          user: integration.user,
          calendar_integration: integration,
          target_calendar_id: @team,
          name: "Team call"
        )

      serve(%{@team => 403})
      %{integration: integration, meeting_type: meeting_type}
    end

    # It cannot be deselected while the meeting type names it.
    test "asks the host to choose another for that meeting type", %{integration: integration} do
      for _cycle <- 1..2 do
        assert {:discard, reason} = sync(integration)
        assert SyncCalDavCalendarWorker.expected_outcome?(reason)
        refute Repo.reload!(integration).needs_reauth
      end

      assert {:discard, _reason} = sync(integration)

      flagged = Repo.reload!(integration)
      assert %{needs_reauth: true, reauth_cause: :calendar_refused} = flagged

      assert StoredReason.translate(flagged.sync_error) ==
               "The calendar server refused access to the calendar “Team”, used for bookings by “Team call”. Ask its owner to share it with you again, or choose another calendar for those bookings, then refresh your calendars."

      assert cached_calendars(integration) == [@club, @own]
    end

    test "names the first three of its meeting types", %{integration: integration} do
      for name <- ["Workshop", "Coaching", "Demo"] do
        insert(:meeting_type,
          user: integration.user,
          calendar_integration: integration,
          target_calendar_id: @team,
          name: name
        )
      end

      for _cycle <- 1..3, do: sync(integration)

      assert StoredReason.translate(Repo.reload!(integration).sync_error) =~
               "bookings by “Coaching, Demo, Team call, …”. Ask"
    end

    # A finished one-off event, which takes no bookings.
    test "is one like any other once that meeting type is archived", %{
      integration: integration,
      meeting_type: meeting_type
    } do
      meeting_type |> Changeset.change(is_archived: true) |> Repo.update!()

      for _cycle <- 1..4, do: assert(:ok = sync(integration))

      reloaded = Repo.reload!(integration)
      refute reloaded.needs_reauth
      assert StoredReason.translate(reloaded.sync_error) =~ "“Team”, so your booking page"
    end

    test "stays flagged while refused, and recovers once the meeting type books elsewhere", %{
      integration: integration,
      meeting_type: meeting_type
    } do
      # A calendar nothing books into is refused beside it, listed first.
      integration =
        integration
        |> Changeset.change(calendar_paths: [@club, @own, @team])
        |> Repo.update!()

      serve(%{@team => 403, @club => 403})
      for _cycle <- 1..3, do: assert({:discard, _reason} = sync(integration))

      for _refresh <- 1..2 do
        assert {:discard, _reason} = sync(integration, %{"force_full_fetch" => true})
        assert Repo.reload!(integration).needs_reauth
      end

      meeting_type |> Changeset.change(target_calendar_id: @own) |> Repo.update!()
      assert :ok = sync(integration, %{"force_full_fetch" => true})

      refute Repo.reload!(integration).needs_reauth
    end
  end

  test "an account flagged for a refused login recovers on a sync that reads the others" do
    integration =
      integration(
        needs_reauth: true,
        reauth_cause: :rejected_credentials,
        sync_error:
          "CalDAV server rejected the stored credentials. Please reconnect the integration."
      )

    serve(%{@team => 403})
    assert :ok = sync(integration, %{"force_full_fetch" => true})

    recovered = Repo.reload!(integration)
    refute recovered.needs_reauth
    assert StoredReason.translate(recovered.sync_error) =~ "calendar “Team”"
  end

  # The unhealthy email and the automatic pause both start from this status.
  test "an unhealthy account whose first calendar is refused is healthy again" do
    integration = integration(calendar_paths: [@team, @own, @club])

    insert_unhealthy_health_row(integration.user, :calendar, integration.id,
      became_unhealthy_at: DateTime.add(DateTime.utc_now(), -15, :day),
      consecutive_hard_failures: 200
    )

    serve(%{@team => 403})

    for _cycle <- 1..2 do
      assert :ok = sync(integration)
      HealthCheck.perform_single_check(:calendar, integration.id)
    end

    assert {:ok, %{status: :healthy, became_unhealthy_at: nil}} =
             IntegrationHealthStateQueries.get(:calendar, integration.id)
  end

  test "busy times that could not be read still fail the sync beside a refused calendar" do
    integration =
      integration(
        calendar_list: [
          %{id: @own, path: @own, name: "Own", selected: true},
          %{id: @team, path: @team, name: "Team", selected: true, read_only: true},
          %{
            id: @club,
            path: @club,
            name: "Club",
            selected: true,
            read_only: true,
            free_busy_only: true
          }
        ]
      )

    serve(%{@team => 403, @club => 403})

    assert {:discard, _reason} = sync(integration)
    assert sync_failures(integration) == 1
    assert Repo.reload!(integration).reads_refused_calendar_id == @team

    assert StoredReason.translate(Repo.reload!(integration).sync_error) =~
             "Your booking page offers no times until it can be read again"
  end

  # A refused calendar is no evidence that the login is refused, nor the other
  # way round.
  test "the count starts again when the refusal goes from the calendar to the login and back" do
    integration = integration(default_booking_calendar_id: @team)
    calendar_refused = %{@team => 403}
    login_refused = Map.new([@own, @team, @club], &{&1, 401})

    for answers <- [calendar_refused, login_refused, calendar_refused] do
      serve(answers)
      assert {:discard, _reason} = sync(integration)
      assert rejections(integration) == 1
      assert {:discard, _reason} = sync(integration)
      assert rejections(integration) == 2
    end

    refute Repo.reload!(integration).needs_reauth

    assert {:discard, _reason} = sync(integration)

    assert %{needs_reauth: true, reauth_cause: :calendar_refused} = Repo.reload!(integration)
  end

  # The refusal lasts for as long as the share is withheld. A full fetch left
  # due over it would be repeated by every sweep.
  test "a full fetch that met a refused calendar counts as done" do
    integration =
      integration(caldav_sync_tier: 1, caldav_sync_tokens: %{@own => "old", @team => "old"})

    serve(%{@team => 403})
    assert SyncSchedule.full_fetch_due?(integration, DateTime.utc_now())

    assert :ok = sync(integration, %{"force_full_fetch" => true})

    reloaded = Repo.reload!(integration)
    refute SyncSchedule.full_fetch_due?(reloaded, DateTime.utc_now())
    assert reloaded.caldav_sync_tokens == %{}
    assert reloaded.caldav_sync_tier == nil
    refute reloaded.needs_reauth
  end

  test "a full fetch in which another calendar failed stays due" do
    integration = integration()
    insert_confirmed_events(integration, @club, Enum.map(1..10, &"cached-#{&1}"))
    serve(%{@team => 403, @club => :empty})

    assert {:discard, _reason} = sync(integration, %{"force_full_fetch" => true})
    assert SyncSchedule.full_fetch_due?(Repo.reload!(integration), DateTime.utc_now())
  end

  test "the tier is read from a calendar that answers when the first refuses" do
    integration = integration(calendar_paths: [@team, @own, @club], caldav_sync_tier: nil)
    serve(%{@team => 403})

    assert :ok = sync(integration)

    assert Repo.reload!(integration).caldav_sync_tier == 2
    assert cached_calendars(integration) == [@club, @own]
  end

  test "a server refusing sync-collection keeps its CTag tier when the first calendar refuses" do
    integration =
      integration(
        calendar_paths: [@team, @own, @club],
        caldav_sync_tier: 1,
        caldav_sync_tokens: %{@own => "token"}
      )

    serve(%{@team => 403, :sync_collection => 500})

    assert :ok = sync(integration)

    assert Repo.reload!(integration).caldav_sync_tier == 2
    assert cached_calendars(integration) == [@club, @own]
  end

  defp integration(attrs \\ []) do
    defaults = [
      provider: "caldav",
      is_active: true,
      caldav_sync_tier: 3,
      calendar_paths: [@own, @team, @club],
      default_booking_calendar_id: @own,
      calendar_list: calendar_list()
    ]

    insert(:calendar_integration, Keyword.merge(defaults, attrs))
  end

  defp calendar_list(team_attrs \\ %{}) do
    team = %{id: @team, path: @team, name: "Team", selected: true, read_only: true}

    [
      %{id: @own, path: @own, name: "Own", selected: true},
      Map.merge(team, team_attrs),
      %{id: @club, path: @club, name: "Club", selected: true}
    ]
  end

  defp unreadable_emails(integration) do
    args = %{
      "action" => "send_calendar_unreadable_notification",
      "integration_id" => integration.id
    }

    [worker: EmailWorker, args: args]
    |> all_enqueued()
    |> Enum.concat(completed_emails(args))
  end

  # Runs the email's job and leaves it in the state the queue would.
  defp deliver(email) do
    stub(EmailServiceMock, :send_calendar_unreadable_notification, fn _to, _about, _name ->
      {:ok, "sent"}
    end)

    result = perform_job(EmailWorker, email.args)
    state = if result == :ok, do: "completed", else: "discarded"
    email |> Changeset.change(state: state) |> Repo.update!()
    result
  end

  defp a_day_passes(email) do
    email
    |> Repo.reload!()
    |> Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(), -25, :hour))
    |> Repo.update!()
  end

  defp completed_emails(args) do
    Repo.all(
      from(j in Oban.Job, where: j.state == "completed" and fragment("? @> ?", j.args, ^args))
    )
  end

  # Each sync is a cycle of the 15-minute sweep.
  defp sync(integration, args \\ %{}) do
    advance_clock(15 * 60)
    args = Map.put(args, "calendar_integration_id", integration.id)
    perform_job(SyncCalDavCalendarWorker, args)
  end

  # A server holding one event per calendar, with CTags and, on a calendar
  # asked for its token, sync-collection. `answers` overrides a path with a
  # status, an empty listing or one without its events' data, and the
  # sync-collection report with a status.
  defp serve(answers) do
    ReqTest.stub(:tymeslot_http, fn conn ->
      {:ok, body, conn} = Conn.read_body(conn)
      path = conn.request_path

      cond do
        is_integer(answers[path]) ->
          Conn.send_resp(conn, answers[path], "")

        body =~ "sync-collection" and is_integer(answers[:sync_collection]) ->
          Conn.send_resp(conn, answers[:sync_collection], "")

        true ->
          conn
          |> Conn.put_resp_header("content-type", "application/xml")
          |> Conn.send_resp(207, answer(conn.method, path, body, answers[path]))
      end
    end)
  end

  defp answer("PROPFIND", _path, body, _override) do
    cond do
      body =~ "getctag" -> ctag_xml("ctag-1")
      body =~ "supported-report-set" -> caldav_report_xml([])
      true -> sync_token_propfind_xml("token-1")
    end
  end

  defp answer("REPORT", _path, _body, :empty), do: caldav_report_xml([])

  defp answer("REPORT", path, _body, :withheld),
    do: caldav_report_xml([{"#{path}a.ics", ""}, {"#{path}b.ics", ""}])

  defp answer("REPORT", path, _body, _override) do
    uid = "event-#{Path.basename(path)}"
    caldav_report_xml("#{path}#{uid}.ics", future_ical(uid))
  end

  defp cached_calendars(integration) do
    Repo.all(
      from(e in ProviderCalendarEventSchema,
        where: e.calendar_integration_id == ^integration.id,
        select: e.provider_calendar_id,
        distinct: true,
        order_by: e.provider_calendar_id
      )
    )
  end

  defp rejections(integration), do: counted(integration, :consecutive_credential_rejections)
  defp sync_failures(integration), do: counted(integration, :consecutive_sync_failures)

  defp counted(integration, streak) do
    case IntegrationHealthStateQueries.get(:calendar, integration.id) do
      {:ok, row} -> Map.fetch!(row, streak)
      {:error, :not_found} -> 0
    end
  end
end
