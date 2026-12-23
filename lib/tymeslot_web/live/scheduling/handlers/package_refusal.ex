defmodule TymeslotWeb.Live.Scheduling.Handlers.PackageRefusal do
  @moduledoc """
  A submission of a package (`TymeslotWeb.Themes.Shared.PackageBooking`) that
  was refused because of its dates.

  The booker cannot pick another time or fewer dates, so none of the wording
  a series uses applies. Dates that changed, filled up or closed since the
  page read them send the booker back to the list (`{:package_refused,
  socket}`), which shows them as they stand; a package this booker already
  holds, or is still paying for, leaves them on the form.
  """

  alias Phoenix.LiveView.Socket
  alias Tymeslot.BookingSeries.Occurrence
  alias TymeslotWeb.Live.Scheduling.Handlers.BookingErrorMessage
  alias TymeslotWeb.Live.Scheduling.Handlers.BookingGuards
  alias TymeslotWeb.Live.Shared.Flash

  require Logger

  @doc "Handles `refused`: the refusal itself, or the occurrences that were lost."
  @spec handle(Socket.t(), :package_changed | [Occurrence.t()]) ::
          {:package_refused, Socket.t()} | {:error, Socket.t()}
  def handle(socket, refused) do
    reason = reason(refused)
    Logger.info("Package refused", reason: reason)

    socket =
      socket
      |> BookingGuards.release_submission()
      |> Flash.put_flash(:error, BookingErrorMessage.message(reason))

    if reason in [:package_changed, :package_unavailable],
      do: {:package_refused, socket},
      else: {:error, socket}
  end

  defp reason(:package_changed), do: :package_changed

  defp reason(occurrences) do
    lost = Enum.map(occurrences, & &1.status)

    cond do
      {:unavailable, :already_booked} in lost -> :package_already_booked
      {:unavailable, :seat_held} in lost -> :package_payment_open
      true -> :package_unavailable
    end
  end
end
