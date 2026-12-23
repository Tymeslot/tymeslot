defmodule TymeslotWeb.Live.Scheduling.PaidBookingLogTest do
  @moduledoc """
  What a paid booking writes to the log on its way to Stripe Checkout.

  Whoever holds a Checkout URL can open that customer's payment page while
  the session lasts, so the log names the booking by its ids and carries the
  URL nowhere: not for a meeting or a held group seat, at the top level or
  inside an embed.
  """

  # async: false - lowers the primary Logger level to see the info lines.
  use TymeslotWeb.LiveCase, async: false

  @moduletag :payments
  @moduletag :scheduling
  @moduletag :integration
  @moduletag sync: :logger

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Factory
  import Tymeslot.JourneyFixtureHelpers, only: [seed_organiser: 3]

  alias Tymeslot.CalendarMock
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.SeatHoldSchema
  alias Tymeslot.Repo
  alias Tymeslot.StripeStub
  alias Tymeslot.StripeStubResponses
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver

  @checkout_url "https://checkout.stripe.com/c/pay/cs_LOGGED"
  @top_level_line "Booking redirecting to Stripe Checkout for payment"
  @embedded_line "Embedded booking awaiting payment in new tab"

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)

    with_scoped_config(:tymeslot,
      feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
      meeting_payments_enabled: true
    )

    TestMocks.setup_all_mocks()

    CalendarMock
    |> stub(:get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)
    |> stub(:get_booking_integration_info, fn _user_id -> {:error, :no_integration} end)

    StripeStub.expect(
      :create_checkout_session,
      1,
      StripeStubResponses.checkout_session("cs_LOGGED", @checkout_url)
    )

    %{user: user, profile: profile} =
      seed_organiser("1", "paid-log",
        profile: [allowed_embed_domains: ["embedder.test"]],
        types: [
          [name: "Paid Consult", duration_minutes: 30, payment_required: true, price_cents: 5000],
          [
            name: "Group Class",
            duration_minutes: 30,
            max_participants: 5,
            payment_required: true,
            price_cents: 2000
          ]
        ]
      )

    insert(:connect_account,
      user: user,
      provider_account_id: "acct_LOGGED",
      default_currency: "eur",
      charges_enabled: true
    )

    %{path: "/#{profile.username}?timezone=UTC"}
  end

  describe "at the top level" do
    @tag :capture_log
    test "a meeting is logged by its id", %{conn: conn, path: path} do
      events = log_of(fn -> book_top_level(conn, path, "paid-consult") end)

      assert [%MeetingSchema{id: meeting_id}] = Repo.all(MeetingSchema)
      assert %{meeting_id: ^meeting_id} = metadata_of(events, @top_level_line)
      assert mentioning_checkout(events) == []
    end

    @tag :capture_log
    test "a held seat is logged by its meeting's id and its own", %{conn: conn, path: path} do
      events = log_of(fn -> book_top_level(conn, path, "group-class") end)

      assert [%SeatHoldSchema{id: hold_id, meeting_id: meeting_id}] = Repo.all(SeatHoldSchema)

      assert %{meeting_id: ^meeting_id, seat_hold_id: ^hold_id} =
               metadata_of(events, @top_level_line)

      assert mentioning_checkout(events) == []
    end
  end

  describe "inside an embed" do
    @tag :capture_log
    test "a meeting is logged by its id", %{conn: conn, path: path} do
      events = log_of(fn -> book_embedded(conn, path, "paid-consult") end)

      assert [%MeetingSchema{id: meeting_id}] = Repo.all(MeetingSchema)
      assert %{meeting_id: ^meeting_id} = metadata_of(events, @embedded_line)
      assert mentioning_checkout(events) == []
    end

    @tag :capture_log
    test "a held seat is logged by its meeting's id and its own", %{conn: conn, path: path} do
      events = log_of(fn -> book_embedded(conn, path, "group-class") end)

      assert [%SeatHoldSchema{id: hold_id, meeting_id: meeting_id}] = Repo.all(SeatHoldSchema)

      assert %{meeting_id: ^meeting_id, seat_hold_id: ^hold_id} =
               metadata_of(events, @embedded_line)

      assert mentioning_checkout(events) == []
    end
  end

  defp book_top_level(conn, path, meeting_type) do
    view = submit_booking(conn, path, meeting_type)
    assert_redirect(view, @checkout_url, 5_000)
  end

  # The Referer is what makes the page an embed on the organiser's domain.
  defp book_embedded(conn, path, meeting_type) do
    conn = put_req_header(conn, "referer", "https://embedder.test/page")
    view = submit_booking(conn, path <> "&embed=1", meeting_type)
    _drain = :sys.get_state(view.pid)
    assert has_element?(view, "[data-testid='awaiting-payment']")
  end

  # Submitted here rather than by `BookingDriver.submit/2`, which waits on
  # the page afterwards: a paid booking leaves it for Stripe.
  defp submit_booking(conn, path, meeting_type) do
    {:ok, view, _html} = live(conn, path)
    BookingDriver.book(view, meeting_type: meeting_type, until: :attendee)

    view
    |> form("form[data-fact='attendee']", %{
      "booking" => %{"name" => "Pay Pat", "email" => "pat@example.com", "message" => ""}
    })
    |> render_submit()

    view
  end

  # Every event the booking logs, at the level production logs at.
  defp log_of(fun) do
    LogCapture.with_capture([logger_level: :info, scope: :test], fun)
    LogCapture.drain()
  end

  defp metadata_of(events, line) do
    assert [event] = Enum.filter(events, &(LogCapture.message_text(&1.msg) == line))
    LogCapture.user_metadata(event)
  end

  defp mentioning_checkout(events),
    do: events |> Enum.map(&LogCapture.dump/1) |> Enum.filter(&(&1 =~ "checkout.stripe.com"))
end
