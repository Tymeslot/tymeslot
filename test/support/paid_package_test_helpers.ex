defmodule Tymeslot.PaidPackageTestHelpers do
  @moduledoc """
  A paid package in tests, end to end: a host charging on a connected
  Stripe account, a package type at one price with four planned dates, its
  booking (with Stripe Checkout stubbed) and the Connect events that pay for
  it or let it lapse.

  Built on `Tymeslot.PaidSeriesTestHelpers`, whose account and Checkout
  Session ids are the test's own, and `Tymeslot.PackageTestHelpers`. The
  caller sets `meeting_payments_enabled: true` and stubs the calendar.
  """

  import Ecto.Query, only: [from: 2]
  import Tymeslot.PackageTestHelpers

  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.MeetingPayments.BookingPaymentSchema
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionCompleted
  alias Tymeslot.MeetingPayments.Providers.Stripe.Webhooks.CheckoutSessionExpired
  alias Tymeslot.MeetingPayments.RefundQueries
  alias Tymeslot.Meetings.ParticipantSchema
  alias Tymeslot.Meetings.SeatHoldSchema
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.PaidSeriesTestHelpers, as: Paid
  alias Tymeslot.Repo

  @days [5, 12, 19, 26]

  # Not divisible by the four dates, so a share shows how it is rounded.
  @price_cents 10_001

  @doc "The price of the whole package, in cents (EUR)."
  @spec package_price_cents() :: pos_integer()
  def package_price_cents, do: @price_cents

  @doc "When the four dates start, in order."
  @spec package_starts() :: [DateTime.t()]
  def package_starts, do: Enum.map(@days, &at/1)

  @doc "A host taking charges, their paid package type and its four planned dates."
  @spec paid_package(keyword()) :: map()
  def paid_package(attrs \\ []) do
    host = Paid.paid_host()

    type =
      package_type(
        host,
        Keyword.merge([payment_required: true, price_cents: @price_cents], attrs)
      )

    %{host: host, type: type, dates: Enum.map(package_starts(), &plan!(type, &1))}
  end

  @doc "Ada, or whoever `form` names, opens a checkout for the package; returns the lead hold."
  @spec hold_package!(MeetingTypeSchema.t(), map()) :: SeatHoldSchema.t()
  def hold_package!(type, form \\ %{}) do
    :ok = Paid.expect_checkout()
    {:ok, :payment_required, %{seat_hold: lead}} = book_package(type, package_starts(), form)
    lead
  end

  @doc "Reports the checkout of the hold `lead` paid, as the event `event_id`."
  @spec pay_package(SeatHoldSchema.t(), String.t()) :: :ok | {:error, term()}
  def pay_package(lead, event_id \\ "evt_PACKAGE_PAID"),
    do: lead |> paid_event(event_id) |> CheckoutSessionCompleted.handle()

  @doc """
  The event `pay_package/2` reports, to build in the test process, whose
  Checkout Session it names, and handle in another.
  """
  @spec paid_event(SeatHoldSchema.t(), String.t()) :: map()
  def paid_event(lead, event_id \\ "evt_PACKAGE_PAID"),
    do: Paid.completed_event(event_id, lead.series_id, @price_cents, reference(lead))

  @doc "Reports the checkout of the hold `lead` expired unpaid."
  @spec lapse_package(SeatHoldSchema.t(), String.t()) :: :ok | {:error, term()}
  def lapse_package(lead, event_id \\ "evt_PACKAGE_EXPIRED"),
    do: lead |> lapsed_event(event_id) |> CheckoutSessionExpired.handle()

  @doc "The event `lapse_package/2` reports, as `paid_event/2`."
  @spec lapsed_event(SeatHoldSchema.t(), String.t()) :: map()
  def lapsed_event(lead, event_id \\ "evt_PACKAGE_EXPIRED") do
    event_id
    |> Paid.expired_event(lead.series_id)
    |> update_in(["data", "object"], &Map.merge(&1, reference(lead)))
  end

  defp reference(lead) do
    %{
      "client_reference_id" => "seat_hold:" <> lead.id,
      "metadata" => %{"seat_hold_id" => lead.id}
    }
  end

  @doc "Every hold of the series `series_id`, in date order."
  @spec package_holds(binary()) :: [SeatHoldSchema.t()]
  def package_holds(series_id),
    do:
      Repo.all(
        from(h in SeatHoldSchema, where: h.series_id == ^series_id, order_by: h.series_position)
      )

  @doc "Every seat of the series `series_id`, in date order."
  @spec package_seats(binary()) :: [ParticipantSchema.t()]
  def package_seats(series_id),
    do:
      Repo.all(
        from(p in ParticipantSchema,
          where: p.series_id == ^series_id,
          order_by: p.series_position
        )
      )

  @doc "The payments the host of `ctx` has, whatever became of them."
  @spec host_payments(map()) :: [BookingPaymentSchema.t()]
  def host_payments(%{host: %{user: %{id: host_id}}}),
    do: Repo.all(from(p in BookingPaymentSchema, where: p.host_user_id == ^host_id))

  @doc "Source and amount of every refund recorded for `payment`, oldest first."
  @spec refunds_of(BookingPaymentSchema.t()) :: [{atom(), pos_integer()}]
  def refunds_of(payment),
    do: payment.id |> RefundQueries.list_for_payment() |> Enum.map(&{&1.source, &1.amount_cents})

  @doc "Whether the series `series_id` is closed."
  @spec closed?(binary()) :: boolean()
  def closed?(series_id), do: Repo.get!(SeriesSchema, series_id).cancelled_at != nil
end
