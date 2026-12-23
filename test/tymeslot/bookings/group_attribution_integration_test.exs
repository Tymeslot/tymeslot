defmodule Tymeslot.Bookings.GroupAttributionIntegrationTest do
  @moduledoc """
  Where the bookers of a group meeting came from, from the booking through to
  the analytics figures: each seat is credited to its own booker's source,
  and goes on being so once it is paid for, moved or cancelled.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :bookings
  @moduletag :analytics
  @moduletag :integration

  import Ecto.Query, only: [where: 3]
  import Mox
  import Tymeslot.AvailabilityTestHelpers, only: [open_schedule_for: 1]
  import Tymeslot.ConfigTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Analytics
  alias Tymeslot.Bookings.{CancelSeat, Create, RescheduleSeat}
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionCompleted
  alias Tymeslot.MeetingPayments.SeatPaymentQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.Meetings.SeatHoldSchema
  alias Tymeslot.Repo
  alias Tymeslot.SeatCheckoutTestHelpers
  alias Tymeslot.StripeFixtures
  alias Tymeslot.StripeStub
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  setup do
    TestMocks.setup_calendar_mocks()
    TestMocks.stub_no_calendar_events()

    user = insert(:user)
    profile = insert(:profile, user: user, timezone: "Etc/UTC")
    # The subject is attribution, so the schedule never refuses a booking.
    open_schedule_for(profile)

    %{user: user}
  end

  defp group_type(ctx, attrs \\ []) do
    insert(
      :meeting_type,
      Keyword.merge([user: ctx.user, duration_minutes: 30, max_participants: 5], attrs)
    )
  end

  defp book(ctx, meeting_type, email, tracking, starts_at \\ at(5)) do
    Create.execute(
      Map.merge(
        %{
          date: DateTime.to_date(starts_at),
          time: Calendar.strftime(starts_at, "%H:%M"),
          duration: "30min",
          user_timezone: "Etc/UTC",
          organizer_user_id: ctx.user.id,
          meeting_type_id: meeting_type.id
        },
        tracking
      ),
      %{"name" => "Booker", "email" => email}
    )
  end

  defp at(days), do: Date.utc_today() |> Date.add(days) |> DateTime.new!(~T[10:00:00], "Etc/UTC")

  defp seat(email) do
    ParticipantSchema
    |> where([p], p.email == ^email and is_nil(p.cancelled_at))
    |> Repo.one!()
  end

  # The figures of the last hour, or of the hour around `days_ago`.
  defp figures(ctx, days_ago \\ 0) do
    now = DateTime.add(DateTime.utc_now(), -days_ago, :day)
    from = DateTime.add(now, -1, :hour)
    to = DateTime.add(now, 1, :hour)

    %{
      total: Analytics.count_bookings(ctx.user.id, from, to),
      converting: Analytics.count_converting_visitors(ctx.user.id, from, to),
      sources:
        for row <- Analytics.attribution_table(ctx.user.id, from, to), into: %{} do
          {row.utm_source, {row.bookings, row.converting_visitors}}
        end
    }
  end

  defp backdate!(row, days) do
    row
    |> Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(:second), -days, :day))
    |> Repo.update!()
  end

  @ada %{
    utm_source: "newsletter",
    utm_medium: "email",
    utm_campaign: "spring",
    referrer_host: "mail.example.com",
    tracking_params: %{"ref" => "footer"},
    visitor_hash: "ada-hash"
  }
  @bob %{utm_source: "linkedin", visitor_hash: "bob-hash"}

  test "each booker of a slot is credited to their own source", ctx do
    type = group_type(ctx)

    assert {:ok, meeting} = book(ctx, type, "ada@example.com", @ada)
    assert {:ok, %{id: id}} = book(ctx, type, "bob@example.com", @bob)
    assert {:ok, %{id: ^id}} = book(ctx, type, "eve@example.com", %{visitor_hash: "eve-hash"})
    assert id == meeting.id

    assert Map.take(seat("ada@example.com"), Map.keys(@ada)) == @ada
    # The slot is its bookers' together, so it holds nobody's own details.
    assert %{utm_source: nil, visitor_hash: nil} = Repo.get!(MeetingSchema, id)

    assert figures(ctx) == %{
             total: 1,
             converting: 3,
             sources: %{"newsletter" => {1, 1}, "linkedin" => {1, 1}}
           }
  end

  test "the bookers of a session the host planned are credited too", ctx do
    type = group_type(ctx, fixed_dates: true)
    {:ok, _session} = PlannedSessions.add(type, ctx.user.id, at(6), [])

    assert figures(ctx) == %{total: 0, converting: 0, sources: %{}}

    assert {:ok, _meeting} = book(ctx, type, "ada@example.com", @ada, at(6))
    assert {:ok, _meeting} = book(ctx, type, "bob@example.com", @bob, at(6))

    assert figures(ctx) == %{
             total: 1,
             converting: 2,
             sources: %{"newsletter" => {1, 1}, "linkedin" => {1, 1}}
           }
  end

  test "a seat its booker cancels still counts", ctx do
    type = group_type(ctx)
    {:ok, _meeting} = book(ctx, type, "ada@example.com", @ada)
    {:ok, _meeting} = book(ctx, type, "bob@example.com", @bob)

    assert {:ok, :seat_cancelled} = CancelSeat.execute(seat("ada@example.com").management_token)

    assert %{converting: 2, sources: %{"newsletter" => {1, 1}, "linkedin" => {1, 1}}} =
             figures(ctx)
  end

  test "a moved seat counts once, from when it was first booked", ctx do
    type = group_type(ctx)
    {:ok, _meeting} = book(ctx, type, "ada@example.com", @ada)
    original = "ada@example.com" |> seat() |> backdate!(40)

    for {day, index} <- [{7, 1}, {8, 2}] do
      params = %{
        date: Date.to_iso8601(Date.add(Date.utc_today(), day)),
        time: "10:00",
        duration: "30min",
        user_timezone: "Etc/UTC"
      }

      token = seat("ada@example.com").management_token
      assert {:ok, _moved} = RescheduleSeat.execute(token, params, ctx.user.id)
      assert Repo.aggregate(ParticipantSchema, :count) == index + 1
    end

    assert Map.take(seat("ada@example.com"), Map.keys(@ada)) == @ada
    assert %{utm_source: nil, visitor_hash: nil} = Repo.reload!(original)

    assert %{converting: 1, sources: %{"newsletter" => {1, 1}}} = figures(ctx, 40)
    assert %{converting: 0, sources: sources} = figures(ctx)
    assert sources == %{}
  end

  describe "a paid seat" do
    setup ctx do
      with_scoped_config(:tymeslot,
        feature_access_checker: Tymeslot.Features.DefaultAccessChecker,
        meeting_payments_enabled: true,
        payment_application_fee_bp: 0
      )

      insert(:connect_account,
        user: ctx.user,
        provider_account_id: "acct_HOST",
        default_currency: "eur",
        charges_enabled: true
      )

      StripeStub.expect(:create_checkout_session, fn %{form: form} ->
        StripeFixtures.object("checkout_session_payment", %{
          "id" => "cs_" <> form["client_reference_id"],
          "url" => "https://checkout.stripe.com/x"
        })
      end)

      %{type: group_type(ctx, payment_required: true, price_cents: 2000)}
    end

    test "counts once paid for, from when its booker went to pay", ctx do
      assert {:ok, :payment_required, %{seat_hold: hold}} =
               book(ctx, ctx.type, "ada@example.com", @ada)

      SeatHoldSchema |> Repo.get!(hold.id) |> backdate!(40)
      assert %{converting: 0} = figures(ctx, 40)

      event =
        "evt_paid"
        |> SeatCheckoutTestHelpers.completed_event(
          SeatPaymentQueries.by_seat_hold_id(hold.id),
          %{}
        )
        |> Map.put("account", "acct_HOST")

      assert :ok = CheckoutSessionCompleted.handle(event)

      assert Map.take(seat("ada@example.com"), Map.keys(@ada)) == @ada
      assert %{converting: 1, sources: %{"newsletter" => {1, 1}}} = figures(ctx, 40)
      assert %{converting: 0} = figures(ctx)
    end
  end
end
