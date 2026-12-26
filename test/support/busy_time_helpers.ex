defmodule Tymeslot.BusyTimeHelpers do
  @moduledoc """
  A host with one calendar, for tests that follow an event from the calendar's
  own data to the times a visitor is offered and may book. Only the calendar
  server's answers are stubbed: a subscribed feed is refreshed by its sync
  worker, a CalDAV calendar is read as the booking page reads it.
  """

  use Oban.Testing, repo: Tymeslot.Repo

  import ExUnit.Assertions
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.CalDAVSyncTestFixtures, only: [caldav_report_xml: 1]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Availability.Offer
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Security.Encryption
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.SyncIcsCalendarWorker

  @path "/calendars/host/personal/"

  @doc "The path of the calendar `setup_caldav_host/1` connects."
  @spec calendar_path() :: String.t()
  def calendar_path, do: @path

  @doc "A host whose only calendar is a subscribed feed."
  @spec setup_feed_host(map()) :: map()
  def setup_feed_host(_ctx) do
    host(fn user ->
      insert(:calendar_integration,
        user: user,
        provider: "ics_url",
        base_url: "https://feeds.example.com",
        username_encrypted: nil,
        password_encrypted: nil,
        subscription_url_encrypted: Encryption.encrypt("https://feeds.example.com/rota.ics"),
        calendar_list: [%{id: "subscription", path: "subscription", name: "Rota", selected: true}]
      )
    end)
  end

  @doc "A host whose only calendar is on a CalDAV server."
  @spec setup_caldav_host(map()) :: map()
  def setup_caldav_host(_ctx) do
    host(fn user ->
      insert(:calendar_integration,
        user: user,
        provider: "caldav",
        base_url: "https://dav.example.com",
        calendar_paths: [@path],
        calendar_list: [%{id: @path, path: @path, name: "Personal", selected: true}]
      )
    end)
  end

  defp host(connect) do
    TestMocks.setup_all_mocks()
    with_scoped_config(:tymeslot, :calendar_module, nil)
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})

    %{user: user, profile: profile} = create_bookable_profile(timezone: "Etc/UTC")

    %{
      user: user,
      profile: profile,
      integration: connect.(user),
      meeting_type: insert(:meeting_type, user: user, duration_minutes: 30),
      date: next_bookable_weekday()
    }
  end

  @doc "A calendar document holding `vevents`, each given as its lines."
  @spec document([[String.t()]]) :: String.t()
  def document(vevents) do
    Enum.map_join(
      ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Test//EN"] ++
        Enum.flat_map(vevents, &(["BEGIN:VEVENT"] ++ &1 ++ ["END:VEVENT"])) ++
        ["END:VCALENDAR"],
      &(&1 <> "\r\n")
    )
  end

  @doc "A DATE-TIME value in UTC: `stamp(~D[2030-01-15], ~T[14:00:00])` is `20300115T140000Z`."
  @spec stamp(Date.t(), Time.t()) :: String.t()
  def stamp(date, time),
    do: date |> DateTime.new!(time) |> Calendar.strftime("%Y%m%dT%H%M%SZ")

  @doc """
  An event from 14:00 UTC on `date`, written in `zone`, whose end says nothing
  but `end_date`, by default the day it starts there.
  """
  @spec date_ended_event(Date.t(), String.t(), keyword()) :: [String.t()]
  def date_ended_event(date, zone, opts \\ []) do
    starts = date |> DateTime.new!(~T[14:00:00]) |> DateTime.shift_zone!(zone)
    ends_on = Keyword.get(opts, :end_date, starts)

    [
      "UID:shift",
      "DTSTART;TZID=#{zone}:#{Calendar.strftime(starts, "%Y%m%dT%H%M%S")}",
      "DTEND;VALUE=DATE:#{Calendar.strftime(ends_on, "%Y%m%d")}",
      "SUMMARY:Shift"
    ] ++ Keyword.get(opts, :lines, [])
  end

  @doc "Refreshes the host's feed from `document`, answering what the sync worker does."
  @spec sync_feed(map(), String.t()) :: term()
  def sync_feed(%{integration: integration}, document) do
    stub_feed(document)
    perform_job(SyncIcsCalendarWorker, %{"calendar_integration_id" => integration.id})
  end

  @doc "Has every feed answer with `document`."
  @spec stub_feed(String.t()) :: :ok
  def stub_feed(document) do
    ReqTest.stub(:tymeslot_http, fn conn ->
      conn
      |> Conn.put_resp_header("content-type", "text/calendar; charset=utf-8")
      |> Conn.send_resp(200, document)
    end)
  end

  @doc "Has the CalDAV server list `documents`, each as a resource of its own."
  @spec serve_calendar([String.t()]) :: :ok
  def serve_calendar(documents), do: serve_calendars(%{@path => documents})

  @doc "Has the CalDAV server list the documents given for the path of each calendar."
  @spec serve_calendars(%{String.t() => [String.t()]}) :: :ok
  def serve_calendars(calendars) do
    ReqTest.stub(:tymeslot_http, fn conn ->
      path = conn.request_path
      documents = Map.fetch!(calendars, path)

      listing =
        for {document, index} <- Enum.with_index(documents), do: {"#{path}#{index}.ics", document}

      conn
      |> Conn.put_resp_header("content-type", "application/xml")
      |> Conn.send_resp(207, caldav_report_xml(listing))
    end)
  end

  @doc "The times the booking page offers on `date`."
  @spec offered(map(), Date.t()) :: [String.t()]
  def offered(%{profile: profile}, date) do
    assert {:ok, slots} =
             Offer.slots_for_date(
               %{profile: profile, user_timezone: "Etc/UTC"},
               Date.to_iso8601(date),
               30
             )

    slots
  end

  @doc "Submits a booking for `time` (`\"14:00\"`) on `date`, as a visitor who had the page open would."
  @spec book(map(), Date.t(), String.t()) :: {:ok, struct()} | {:error, term()}
  def book(ctx, date, time) do
    Create.execute(
      %{
        date: date,
        time: time,
        duration: "30min",
        user_timezone: "Etc/UTC",
        organizer_user_id: ctx.user.id,
        meeting_type_id: ctx.meeting_type.id
      },
      %{"name" => "Ada Attendee", "email" => "ada@example.com", "message" => ""}
    )
  end
end
