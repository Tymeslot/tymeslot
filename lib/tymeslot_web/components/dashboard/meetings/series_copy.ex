defmodule TymeslotWeb.Components.Dashboard.Meetings.SeriesCopy do
  @moduledoc """
  What the Meetings page calls a booked series and its sessions. To the host
  a package (`Tymeslot.MeetingTypes.SeriesSettings.package?/1`) is a package
  with dates, never a series with sessions, so everything the series modal,
  its cancel confirmation and their flashes say that names either is worded
  here, once for each. The rest of their copy fits both.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.BookingSeries.SeriesSchema
  alias Tymeslot.MeetingTypes.SeriesSettings

  import TymeslotWeb.Components.PaymentHelpers, only: [format_amount: 2]

  @doc "The words for `key` about `series`, a booked series or a map with its `:mode`."
  @spec text(atom(), SeriesSchema.t() | map(), keyword()) :: String.t()
  def text(key, series, bindings \\ []) do
    if package?(series),
      do: package(key, Map.new(bindings)),
      else: series(key, Map.new(bindings))
  end

  @doc "Whether `series` is a booked package."
  @spec package?(map()) :: boolean()
  def package?(%{mode: mode}), do: SeriesSettings.package?(%{series_mode: mode})
  def package?(_not_loaded), do: false

  defp package(:title, %{name: name}),
    do: dgettext("dashboard_booking_series", "Package booked by %{name}", name: name)

  defp package(:view, _bindings), do: dgettext("dashboard_booking_series", "View package")

  defp package(:view_label, %{name: name}),
    do: dgettext("dashboard_booking_series", "View the package %{name} booked", name: name)

  defp package(:position, %{position: position, count: count}),
    do:
      dgettext("dashboard_booking_series", "Date %{position} of %{count}",
        position: position,
        count: count
      )

  defp package(:cancel_remaining, _bindings),
    do: dgettext("dashboard_booking_series", "Cancel remaining dates")

  defp package(:confirm, _bindings), do: dgettext("dashboard_booking_series", "Cancel dates")
  defp package(:keep, _bindings), do: dgettext("dashboard_booking_series", "Keep dates")

  defp package(:question, %{count: count, attendee: attendee}),
    do:
      dngettext(
        "dashboard_booking_series",
        "Cancel %{attendee}'s place on the %{count} date still to come?",
        "Cancel %{attendee}'s place on the %{count} dates still to come?",
        count,
        attendee: attendee
      )

  defp package(:refund, %{amount: amount}),
    do:
      dgettext("dashboard_booking_series", "Refund the remaining dates (%{amount}).",
        amount: amount
      )

  defp package(:share, _bindings),
    do:
      dgettext(
        "dashboard_booking_series",
        "The part of the package's price for the dates still to come."
      )

  defp package(:consequences, _bindings),
    do:
      dgettext(
        "dashboard_booking_series",
        "This action cannot be undone. The attendee is sent one email listing every cancelled date. The dates stay on your calendar, and those that already took place stay as they are."
      )

  defp package(:changed, _bindings),
    do:
      dgettext(
        "dashboard_booking_series",
        "The dates to cancel or the refund have changed since you opened this. Check them, then confirm again."
      )

  defp package(:not_found, _bindings),
    do: dgettext("dashboard_booking_series", "That package could not be found.")

  defp package(:nothing_to_cancel, _bindings),
    do: dgettext("dashboard_booking_series", "No date of this package is left to cancel.")

  defp package(:cancel_failed, _bindings),
    do:
      dgettext(
        "dashboard_booking_series",
        "The dates could not be cancelled. Please try again."
      )

  defp package(:not_paid, _bindings),
    do: dgettext("dashboard_booking_series", "No refund can be made: the package was not paid.")

  defp series(:title, %{name: name}),
    do: dgettext("dashboard_booking_series", "Series with %{name}", name: name)

  defp series(:view, _bindings), do: dgettext("dashboard_booking_series", "View series")

  defp series(:view_label, %{name: name}),
    do: dgettext("dashboard_booking_series", "View the series %{name} booked", name: name)

  defp series(:position, %{position: position, count: count}),
    do:
      dgettext("dashboard_booking_series", "Session %{position} of %{count}",
        position: position,
        count: count
      )

  defp series(:cancel_remaining, _bindings),
    do: dgettext("dashboard_booking_series", "Cancel remaining sessions")

  defp series(:confirm, _bindings), do: dgettext("dashboard_booking_series", "Cancel sessions")
  defp series(:keep, _bindings), do: dgettext("dashboard_booking_series", "Keep sessions")

  defp series(:question, %{count: count, attendee: attendee}),
    do:
      dngettext(
        "dashboard_booking_series",
        "Cancel %{count} upcoming session with %{attendee}?",
        "Cancel %{count} upcoming sessions with %{attendee}?",
        count,
        attendee: attendee
      )

  defp series(:refund, %{amount: amount}),
    do:
      dgettext("dashboard_booking_series", "Refund the remaining sessions (%{amount}).",
        amount: amount
      )

  defp series(:share, _bindings),
    do:
      dgettext(
        "dashboard_booking_series",
        "One session's share of the series payment for each session cancelled."
      )

  defp series(:consequences, _bindings),
    do:
      dgettext(
        "dashboard_booking_series",
        "This action cannot be undone. The attendee is sent one email listing every cancelled session. Sessions that already took place stay as they are."
      )

  defp series(:changed, _bindings),
    do:
      dgettext(
        "dashboard_booking_series",
        "The sessions to cancel or the refund have changed since you opened this. Check them, then confirm again."
      )

  defp series(:not_found, _bindings),
    do: dgettext("dashboard_booking_series", "That series could not be found.")

  defp series(:nothing_to_cancel, _bindings),
    do: dgettext("dashboard_booking_series", "No session of this series is left to cancel.")

  defp series(:cancel_failed, _bindings),
    do:
      dgettext(
        "dashboard_booking_series",
        "The sessions could not be cancelled. Please try again."
      )

  defp series(:not_paid, _bindings),
    do: dgettext("dashboard_booking_series", "No refund can be made: the series was not paid.")

  @doc """
  What cancelling `count` sessions of `series` did, and what became of the
  refund of its `payment` (nil for a free one): `refund` as
  `Tymeslot.BookingSeries.cancel_remaining/2` reports it.
  """
  @spec cancelled(SeriesSchema.t() | map(), non_neg_integer(), term(), map() | nil) :: String.t()
  def cancelled(series, count, refund, payment) do
    if package?(series),
      do: dates_cancelled(count, refund, payment),
      else: sessions_cancelled(count, refund, payment)
  end

  defp dates_cancelled(count, :none, _payment) do
    dngettext(
      "dashboard_booking_series",
      "%{count} date cancelled. The attendee has been told.",
      "%{count} dates cancelled. The attendee has been told.",
      count
    )
  end

  # The refund is made in the background; a failure is emailed to the host
  # (`Refunds.FailureNotice`).
  defp dates_cancelled(count, {kind, cents}, payment) when kind in [:refunded, :scheduled] do
    dngettext(
      "dashboard_booking_series",
      "%{count} date cancelled. Refund of %{amount} is being processed. We'll email you if it fails.",
      "%{count} dates cancelled. Refund of %{amount} is being processed. We'll email you if it fails.",
      count,
      amount: format_amount(cents, payment_currency(payment))
    )
  end

  defp dates_cancelled(count, {:not_refunded, :outside_refund_window}, _payment) do
    dngettext(
      "dashboard_booking_series",
      "%{count} date cancelled without a refund: the payment is older than the 60-day refund window. You can refund it from Stripe.",
      "%{count} dates cancelled without a refund: the payment is older than the 60-day refund window. You can refund it from Stripe.",
      count
    )
  end

  defp dates_cancelled(count, {:not_refunded, :under_dispute}, _payment) do
    dngettext(
      "dashboard_booking_series",
      "%{count} date cancelled without a refund: the payment is under dispute. Settle the dispute in Stripe first.",
      "%{count} dates cancelled without a refund: the payment is under dispute. Settle the dispute in Stripe first.",
      count
    )
  end

  defp dates_cancelled(count, {:not_refunded, :not_paid}, _payment) do
    dngettext(
      "dashboard_booking_series",
      "%{count} date cancelled without a refund: the package was not paid.",
      "%{count} dates cancelled without a refund: the package was not paid.",
      count
    )
  end

  defp sessions_cancelled(count, :none, _payment) do
    dngettext(
      "dashboard_booking_series",
      "%{count} session cancelled. The attendee has been told.",
      "%{count} sessions cancelled. The attendee has been told.",
      count
    )
  end

  # A series request is withdrawn whole and refunded in full, in the
  # background.
  defp sessions_cancelled(count, {:refunded, cents}, payment) do
    dngettext(
      "dashboard_booking_series",
      "%{count} session cancelled. Refund of %{amount} is being processed.",
      "%{count} sessions cancelled. Refund of %{amount} is being processed.",
      count,
      amount: format_amount(cents, payment_currency(payment))
    )
  end

  # The refund is made in the background; a failure is emailed to the host
  # (`Refunds.FailureNotice`).
  defp sessions_cancelled(count, {:scheduled, cents}, payment) do
    dngettext(
      "dashboard_booking_series",
      "%{count} session cancelled. Refund of %{amount} is being processed. We'll email you if it fails.",
      "%{count} sessions cancelled. Refund of %{amount} is being processed. We'll email you if it fails.",
      count,
      amount: format_amount(cents, payment_currency(payment))
    )
  end

  defp sessions_cancelled(count, {:not_refunded, :outside_refund_window}, _payment) do
    dngettext(
      "dashboard_booking_series",
      "%{count} session cancelled without a refund: the payment is older than the 60-day refund window. You can refund it from Stripe.",
      "%{count} sessions cancelled without a refund: the payment is older than the 60-day refund window. You can refund it from Stripe.",
      count
    )
  end

  defp sessions_cancelled(count, {:not_refunded, :under_dispute}, _payment) do
    dngettext(
      "dashboard_booking_series",
      "%{count} session cancelled without a refund: the payment is under dispute. Settle the dispute in Stripe first.",
      "%{count} sessions cancelled without a refund: the payment is under dispute. Settle the dispute in Stripe first.",
      count
    )
  end

  defp sessions_cancelled(count, {:not_refunded, :not_paid}, _payment) do
    dngettext(
      "dashboard_booking_series",
      "%{count} session cancelled without a refund: the series was not paid.",
      "%{count} sessions cancelled without a refund: the series was not paid.",
      count
    )
  end

  defp payment_currency(%{currency: currency}), do: currency
  defp payment_currency(_none), do: nil
end
