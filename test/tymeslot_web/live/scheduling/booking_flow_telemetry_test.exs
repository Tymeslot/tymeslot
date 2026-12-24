defmodule TymeslotWeb.Live.Scheduling.BookingFlowTelemetryTest do
  @moduledoc """
  What a visitor does on a booking page, reported as telemetry: the steps of
  the booking they complete on every registered theme, and the times the page
  offers them.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :bookings
  @moduletag :scheduling

  import Mox
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]

  alias Tymeslot.Profiles
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Security.RateLimiter.Limits
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver
  alias TymeslotWeb.BookingDriver.Page
  alias TymeslotWeb.ThemeTestMatrix
  alias TymeslotWeb.UserAuth

  @step [:tymeslot, :booking_flow, :step_completed]
  @slots [:tymeslot, :booking_flow, :slots_loaded]
  @timezone "Etc/UTC"
  @attendee %{
    name: "Test Attendee",
    email: "telemetry-booker@example.com",
    message: "Looking forward to our chat!"
  }

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_all_mocks()
    TelemetryCapture.attach([@step, @slots])
    :ok
  end

  describe "steps completed" do
    for entry <- ThemeTestMatrix.registered() do
      @entry entry

      @tag :capture_log
      test "booking on #{entry.name} reports the time and the details once each", %{conn: conn} do
        entry = @entry
        %{profile: profile} = seed_booking_account(entry.id, "steps-#{entry.slug}", @timezone)

        {:ok, view, _html} = live(conn, "/#{profile.username}?timezone=#{@timezone}")
        BookingDriver.book(view, attendee: @attendee)

        steps = completed_steps()
        facts = Enum.map(steps, & &1.fact)

        assert Enum.frequencies(facts)[:slot] == 1
        assert Enum.frequencies(facts)[:attendee] == 1
        assert Enum.find_index(facts, &(&1 == :slot)) < Enum.find_index(facts, &(&1 == :attendee))
        assert Enum.reject(facts, &(&1 in [:meeting_type, :slot, :attendee])) == []

        assert steps |> Enum.map(&Map.take(&1, [:theme, :embedded])) |> Enum.uniq() ==
                 [%{theme: entry.key, embedded: false}]
      end
    end

    @tag :capture_log
    test "a time picked again after going back is not counted again", %{conn: conn} do
      %{profile: profile} = seed_booking_account("1", "steps-repick", @timezone)
      {:ok, view, _html} = live(conn, "/#{profile.username}?timezone=#{@timezone}")

      BookingDriver.book(view, until: :attendee)
      BookingDriver.back(view)
      BookingDriver.pick_first_slot(view, on: Date.to_iso8601(Date.add(Date.utc_today(), 2)))
      BookingDriver.continue(view)

      facts = Enum.map(completed_steps(), & &1.fact)

      assert Enum.frequencies(facts)[:slot] == 1
      assert Page.assigns(view).journey_reported == MapSet.new(Enum.uniq(facts))
    end

    @tag :capture_log
    test "a booking on an embedded page says so", %{conn: conn} do
      %{profile: profile} = seed_booking_account("1", "steps-embedded", @timezone)
      {:ok, _profile} = Profiles.update_allowed_embed_domains(profile, ["example.com"])

      conn = put_req_header(conn, "referer", "https://example.com/page")
      {:ok, view, _html} = live(conn, "/#{profile.username}?embed=1&timezone=#{@timezone}")
      assert Page.assigns(view)[:embedded] == true

      BookingDriver.book(view, attendee: @attendee)

      steps = completed_steps()

      assert :attendee in Enum.map(steps, & &1.fact)

      assert steps |> Enum.map(&Map.take(&1, [:theme, :embedded])) |> Enum.uniq() ==
               [%{theme: :quill, embedded: true}]
    end

    @tag :capture_log
    test "a submission that fails validation completes nothing", %{conn: conn} do
      %{profile: profile} = seed_booking_account("1", "steps-invalid", @timezone)
      {:ok, view, _html} = live(conn, "/#{profile.username}?timezone=#{@timezone}")

      BookingDriver.book(view, attendee: %{@attendee | name: ""}, until: :submitted)

      facts = Enum.map(completed_steps(), & &1.fact)

      assert :slot in facts
      refute :attendee in facts
    end
  end

  describe "a page nobody is booking on" do
    @tag :capture_log
    test "a preview of the page reports no step and no read", %{conn: conn} do
      %{profile: profile} = seed_booking_account("1", "steps-preview", @timezone)

      {:ok, view, _html} =
        live(conn, "/#{profile.username}?preview=true&timezone=#{@timezone}")

      assert Page.assigns(view)[:theme_preview] == true
      BookingDriver.book(view, attendee: @attendee, until: :attendee)

      assert completed_steps() == []
      refute_received {@slots, _ref, _measurements, _metadata}
      refute Map.has_key?(Page.assigns(view), :journey_reported)
    end

    @tag :capture_log
    test "the host walking through their own page reports no step and no read", %{conn: conn} do
      %{user: user, profile: profile} = seed_booking_account("1", "steps-host", @timezone)
      {:ok, conn, _token} = conn |> init_test_session(%{}) |> UserAuth.create_session(user)

      {:ok, view, _html} = live(conn, "/#{profile.username}?timezone=#{@timezone}")

      assert Page.assigns(view)[:viewer_user_id] == user.id
      BookingDriver.book(view, attendee: @attendee, until: :attendee)

      assert completed_steps() == []
      refute_received {@slots, _ref, _measurements, _metadata}
      refute Map.has_key?(Page.assigns(view), :journey_reported)
    end
  end

  describe "slots read for a week" do
    test "the week grid reports a week read, with how many times", %{conn: conn} do
      %{profile: profile} = seed_booking_account("99", "slots-week", @timezone)
      day = Date.to_iso8601(Date.add(Date.utc_today(), 9))
      {:ok, view, _html} = live(conn, "/#{profile.username}?timezone=#{@timezone}&date=#{day}")

      view |> element("[data-testid='duration-option']") |> render_click()
      view |> element("[data-testid='next-step']") |> render_click()
      flush(@slots)

      view
      |> with_target("[data-testid='fixture-schedule']")
      |> render_click("load_week", %{})

      render_async(view)

      assert_received {@slots, _ref, %{count: 1, slots: slots},
                       %{read: :week, result: :available}}

      assert slots > 0
    end
  end

  describe "slots read for a day" do
    setup %{conn: conn} do
      %{profile: profile} = seed_booking_account("1", "slots-day", @timezone)
      {:ok, view, _html} = live(conn, "/#{profile.username}?timezone=#{@timezone}")
      %{view: view}
    end

    test "a day with times is available, with how many", %{view: view} do
      flush(@slots)

      fetch_day(view, Date.to_iso8601(Date.add(Date.utc_today(), 3)))

      assert_received {@slots, _ref, %{count: 1, slots: slots}, %{read: :day, result: :available}}

      assert slots > 0
    end

    test "a day with none is empty", %{view: view} do
      flush(@slots)

      fetch_day(view, Date.to_iso8601(Date.add(Date.utc_today(), -3)))

      assert_received {@slots, _ref, %{count: 1, slots: 0}, %{read: :day, result: :empty}}
    end

    test "a day that cannot be read is an error", %{view: view} do
      flush(@slots)

      fetch_day(view, "not-a-date")

      assert_received {@slots, _ref, %{count: 1, slots: 0}, %{read: :day, result: :error}}
    end

    test "a visitor who has read too often is told so and nothing more", %{view: view} do
      flush(@slots)
      ip = Page.assigns(view).client_ip

      for _hit <- 1..Limits.fetch!(:booking_slot_read)[:limit],
          do: RateLimiter.check(:booking_slot_read, ip)

      # The charge that opened the page still covers a read or two.
      for days <- 3..5, do: fetch_day(view, Date.to_iso8601(Date.add(Date.utc_today(), days)))

      assert_received {@slots, _ref, %{count: 1, slots: 0}, %{read: :day, result: :rate_limited}}
    end
  end

  # What the page sends itself for a day: the message a day pick, a timezone
  # change and a lost-slot retry all send.
  defp fetch_day(view, date) do
    send(view.pid, {:fetch_available_slots, date, 30, @timezone})
    render(view)
  end

  defp flush(event) do
    receive do
      {^event, _ref, _measurements, _metadata} -> flush(event)
    after
      0 -> :ok
    end
  end

  # The metadata of every step completed so far, in order.
  defp completed_steps(acc \\ []) do
    receive do
      {@step, _ref, %{count: 1}, metadata} -> completed_steps([metadata | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
