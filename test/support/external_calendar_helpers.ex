defmodule Tymeslot.ExternalCalendarHelpers do
  @moduledoc """
  A host whose time is taken by events in a calendar kept outside Tymeslot, read
  through the real sync and read paths with only HTTP stubbed, and what a
  visitor is then offered and can book.

  A subscribed feed is synced into the cache by its worker, which the booking
  page reads; a CalDAV calendar answers the page's own read.
  """

  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.CalDAVSyncTestFixtures, only: [caldav_report_xml: 1]
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory

  alias Oban.Testing
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.Runtime.Operations
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.TestMocks
  alias Tymeslot.Workers.SyncIcsCalendarWorker

  @feed_url "https://feeds.example.com/secret-address/basic.ics"
  @caldav_path "/calendars/host/personal/"

  @doc "The one calendar of the CalDAV account `connect_calendar/3` connects."
  @spec caldav_path() :: String.t()
  def caldav_path, do: @caldav_path

  @doc """
  A host in `timezone` with a half-hour meeting type, bookable on weekdays from
  11:00 to 17:00 there, and `date`, a weekday they can be booked on. Takes the
  options of `AvailabilityTestHelpers.create_bookable_profile/1`.
  """
  @spec external_calendar_host(keyword()) :: map()
  def external_calendar_host(opts) do
    TestMocks.setup_all_mocks()
    with_scoped_config(:tymeslot, :calendar_module, Operations)
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})

    %{user: user, profile: profile} = create_bookable_profile(opts)

    %{
      user: user,
      profile: profile,
      meeting_type: insert(:meeting_type, user: user, duration_minutes: 30),
      date: next_bookable_weekday()
    }
  end

  @doc """
  Connects a calendar of `kind` holding the iCalendar documents `documents` to
  the host: `:feed` publishes the one document and is synced once, `:caldav`
  lists each document as a resource.
  """
  @spec connect_calendar(map(), :feed | :caldav, String.t() | [String.t()]) ::
          CalendarIntegrationSchema.t()
  def connect_calendar(host, kind, documents)

  def connect_calendar(%{user: user}, :feed, document) do
    serve_calendar(:feed, document)

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "ics_url",
        base_url: "https://feeds.example.com",
        username_encrypted: nil,
        password_encrypted: nil,
        subscription_url_encrypted: Encryption.encrypt(@feed_url)
      )

    :ok = sync_feed(integration)
    integration
  end

  def connect_calendar(%{user: user}, :caldav, documents) do
    serve_calendar(:caldav, documents)

    insert(:calendar_integration,
      user: user,
      provider: "caldav",
      base_url: "https://dav.example.com",
      calendar_paths: [@caldav_path],
      calendar_list: [
        %{id: @caldav_path, path: @caldav_path, name: "Personal", selected: true}
      ]
    )
  end

  @doc "Answers every request from now on with `documents`, as `kind` serves them."
  @spec serve_calendar(:feed | :caldav, String.t() | [String.t()]) :: :ok
  def serve_calendar(:feed, document) do
    ReqTest.stub(:tymeslot_http, fn conn ->
      conn
      |> Conn.put_resp_header("content-type", "text/calendar")
      |> Conn.send_resp(200, document)
    end)
  end

  def serve_calendar(:caldav, documents) do
    listing =
      documents
      |> List.wrap()
      |> Enum.with_index(&{"#{@caldav_path}event-#{&2}.ics", &1})
      |> caldav_report_xml()

    ReqTest.stub(:tymeslot_http, fn conn ->
      conn
      |> Conn.put_resp_header("content-type", "application/xml")
      |> Conn.send_resp(207, listing)
    end)
  end

  @doc "Runs the sync job of a feed, answering its result."
  @spec sync_feed(CalendarIntegrationSchema.t()) :: Oban.Worker.result()
  def sync_feed(integration) do
    Testing.perform_job(
      SyncIcsCalendarWorker,
      %{"calendar_integration_id" => integration.id},
      repo: Repo
    )
  end

  @doc "The half-hour slots the booking page offers on `date`."
  @spec offered_slots(map(), Date.t()) :: [String.t()]
  def offered_slots(%{profile: profile}, date), do: offered(profile, date, "30min")

  @doc "Submits a booking of `time` (`\"1:00 PM\"`) on `date`, in the host's zone."
  @spec book_slot(map(), Date.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def book_slot(%{user: user, profile: profile, meeting_type: meeting_type}, date, time) do
    Create.execute(
      %{
        date: date,
        time: time,
        duration: "30min",
        user_timezone: profile.timezone,
        organizer_user_id: user.id,
        meeting_type_id: meeting_type.id
      },
      %{"name" => "Ada Attendee", "email" => "ada@example.com", "message" => ""}
    )
  end
end
