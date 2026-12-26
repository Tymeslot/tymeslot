defmodule TymeslotWeb.FreebusyControllerTest do
  use TymeslotWeb.ConnCase, async: true

  @moduletag :controllers
  @moduletag :availability

  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Bookings.Create
  alias Tymeslot.FreeBusy
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.TestMocks

  describe "GET /free-busy/:token" do
    test "returns a text/calendar VFREEBUSY for a valid token", %{conn: conn} do
      {:ok, profile} = FreeBusy.enable_feed(insert(:profile))

      conn = get(conn, ~p"/free-busy/#{profile.freebusy_token}")

      assert conn |> get_resp_header("content-type") |> List.first() =~ "text/calendar"
      body = response(conn, 200)
      assert body =~ "BEGIN:VCALENDAR"
      assert body =~ "BEGIN:VFREEBUSY"
    end

    test "publishes a holiday as busy when its subscription counts every event as busy", %{
      conn: conn
    } do
      # An all-day event spans the owner's local day; a UTC owner's is
      # midnight to midnight UTC.
      {:ok, profile} = FreeBusy.enable_feed(insert(:profile, timezone: "Etc/UTC"))

      subscription =
        insert(:calendar_integration,
          user: profile.user,
          provider: "ics_url",
          all_events_busy: true
        )

      day = Date.add(Date.utc_today(), 3)

      # Holiday feeds mark every entry free.
      insert(:provider_calendar_event,
        calendar_integration: subscription,
        provider: "ics_url",
        uid: "public-holiday@example.com",
        all_day: true,
        start_date: day,
        end_date: Date.add(day, 1),
        start_at: DateTime.new!(day, ~T[00:00:00], "Etc/UTC"),
        end_at: DateTime.new!(Date.add(day, 1), ~T[00:00:00], "Etc/UTC"),
        transparency: "transparent",
        status: "confirmed"
      )

      body = conn |> get(~p"/free-busy/#{profile.freebusy_token}") |> response(200)

      day_str = Calendar.strftime(day, "%Y%m%d")
      next_str = day |> Date.add(1) |> Calendar.strftime("%Y%m%d")
      assert body =~ "FREEBUSY;FBTYPE=BUSY:#{day_str}T000000Z/#{next_str}T000000Z"
    end

    test "publishes a new booking at once, without a calendar and as a time only", %{conn: conn} do
      TestMocks.setup_all_mocks()
      TestMocks.stub_no_calendar_events()

      %{user: user, profile: profile} = create_bookable_profile(timezone: "Etc/UTC")
      type = insert(:meeting_type, user: user, duration_minutes: 30, name: "Tax advice")
      {:ok, profile} = FreeBusy.enable_feed(profile)
      date = next_bookable_weekday()

      feed = fn -> conn |> get(~p"/free-busy/#{profile.freebusy_token}") |> response(200) end
      refute feed.() =~ "FREEBUSY;"

      assert {:ok, meeting} =
               Create.execute(
                 %{
                   date: date,
                   time: "12:00",
                   duration: "30min",
                   user_timezone: "Etc/UTC",
                   organizer_user_id: user.id,
                   meeting_type_id: type.id
                 },
                 %{
                   "name" => "Curious Guest",
                   "email" => "curious-guest@example.com",
                   "message" => "About last year"
                 }
               )

      body = feed.()
      day = Calendar.strftime(date, "%Y%m%d")

      assert body =~ "FREEBUSY;FBTYPE=BUSY:#{day}T120000Z/#{day}T123000Z\r\n"

      for detail <- [
            "Curious",
            "curious-guest",
            "Tax advice",
            "About last year",
            meeting.uid,
            meeting.calendar_uid
          ] do
        refute body =~ detail
      end
    end

    test "answers 503, never cached, while a calendar cannot be read", %{conn: conn} do
      {:ok, profile} = FreeBusy.enable_feed(insert(:profile))

      insert(:calendar_integration,
        user: profile.user,
        provider: "outlook",
        calendar_list: [
          %{id: "AAMk-default", primary: true, selected: true},
          %{id: "AAMk-pat", selected: true}
        ]
      )

      Mox.stub(OutlookCalendarAPIMock, :list_events, fn _integration, "AAMk-pat", _from, _to ->
        {:error, :timeout, "Request timed out"}
      end)

      for request <- [&get/2, &head/2] do
        conn = request.(conn, ~p"/free-busy/#{profile.freebusy_token}")

        assert response(conn, 503) == ""
        assert get_resp_header(conn, "retry-after") == ["120"]
        assert get_resp_header(conn, "cache-control") == ["no-store"]
        refute conn |> get_resp_header("content-type") |> List.first() =~ "text/calendar"
      end
    end

    test "returns 404 for an unknown token", %{conn: conn} do
      conn = get(conn, ~p"/free-busy/does-not-exist")

      assert response(conn, 404)
    end

    test "returns 429 when the per-IP rate limit is exceeded", %{conn: conn} do
      # Pin a dedicated remote IP so the bucket is isolated from the other
      # tests in this file (which use the default 127.0.0.1). `Plug.RemoteIp`
      # leaves an explicitly-set `remote_ip` untouched when no trusted
      # forwarded headers are present, so `ClientIP.get/1` resolves to exactly
      # this address — matching the bucket we pre-fill here.
      rate_limit_ip = {203, 0, 113, 7}
      for _i <- 1..60, do: RateLimiter.check(:freebusy, "203.0.113.7")

      conn = get(%{conn | remote_ip: rate_limit_ip}, ~p"/free-busy/any-token")

      assert response(conn, 429)
    end
  end
end
