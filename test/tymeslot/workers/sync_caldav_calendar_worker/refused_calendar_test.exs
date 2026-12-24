defmodule Tymeslot.Workers.SyncCalDavCalendarWorker.RefusedCalendarTest do
  @moduledoc """
  A server that answers 403 for one calendar while it lets others be read has
  withdrawn that calendar's share, not rejected the account's password. The
  others go on syncing and the account stays connected. Only when no calendar
  can be read is a 403 taken for rejected credentials, and only a refused
  booking calendar asks the host to choose another.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integrations

  use Oban.Testing, repo: Tymeslot.Repo

  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.SyncSchedule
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

      for _cycle <- 1..4 do
        assert {:discard, reason} = sync(integration)
        assert SyncCalDavCalendarWorker.expected_outcome?(reason)
      end

      assert cached_calendars(integration) == [@club, @own]

      reloaded = Repo.reload!(integration)
      refute reloaded.needs_reauth
      assert rejections(integration) == 0

      assert StoredReason.translate(reloaded.sync_error) ==
               "The calendar server refused access to the calendar “Team”. Ask its owner to share it with you again, or deselect it in Tymeslot."
    end
  end

  test "a calendar the account has no name for is named by its path" do
    integration = integration(calendar_paths: [@own, @team], calendar_list: [])
    serve(%{@team => 403})

    assert {:discard, _reason} = sync(integration)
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
    assert {:discard, _reason} = sync(integration)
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

  # The refusal lasts for as long as the share is withheld. A full fetch left
  # due over it would be repeated by every sweep.
  test "a full fetch that met a refused calendar counts as done" do
    integration =
      integration(caldav_sync_tier: 1, caldav_sync_tokens: %{@own => "old", @team => "old"})

    serve(%{@team => 403})
    assert SyncSchedule.full_fetch_due?(integration, DateTime.utc_now())

    assert {:discard, _reason} = sync(integration, %{"force_full_fetch" => true})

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

    assert {:discard, _reason} = sync(integration)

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

    assert {:discard, _reason} = sync(integration)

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
      calendar_list: [
        %{id: @own, path: @own, name: "Own", selected: true},
        %{id: @team, path: @team, name: "Team", selected: true, read_only: true},
        %{id: @club, path: @club, name: "Club", selected: true}
      ]
    ]

    insert(:calendar_integration, Keyword.merge(defaults, attrs))
  end

  defp sync(integration, args \\ %{}) do
    args = Map.put(args, "calendar_integration_id", integration.id)
    perform_job(SyncCalDavCalendarWorker, args)
  end

  # A server holding one event per calendar, with CTags and, on a calendar
  # asked for its token, sync-collection. `answers` overrides a path with a
  # status or an empty listing, and the sync-collection report with a status.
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

  defp rejections(integration) do
    case IntegrationHealthStateQueries.get(:calendar, integration.id) do
      {:ok, row} -> row.consecutive_credential_rejections
      {:error, :not_found} -> 0
    end
  end
end
