defmodule TymeslotWeb.Live.Scheduling.Handlers.BookingRefusal do
  @moduledoc """
  A submission the booking orchestrator refused, for the reasons that have no
  handling of their own in `BookingSubmissionHandlerComponent`.

  A refusal of the way the booking was made (one session of a package, say)
  can mean the host has changed the meeting type since the page read it. The
  page then holds the type as it now is (`{:offer_changed, socket}`), and the
  caller shows the booker what there is to choose. Every other refusal leaves
  them on the form, with the reason.
  """

  alias Phoenix.LiveView.Socket
  alias Tymeslot.Bookings.Errors
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias TymeslotWeb.Live.Scheduling.Handlers.BookingErrorMessage
  alias TymeslotWeb.Live.Scheduling.Handlers.BookingGuards
  alias TymeslotWeb.Live.Scheduling.Handlers.PackageRefusal
  alias TymeslotWeb.Live.Shared.Flash
  alias TymeslotWeb.Themes.Shared.ChangedOffer

  require Logger

  # Refusals of the way the booking was made, which another way of booking
  # the type explains.
  @offer_refusals [:package_changed, :package_only, :series_not_offered, :series_required]

  # Refusals the booking flow makes as designed; not failures worth an error log.
  @expected_refusals [
    :invitation_required,
    :invitation_unavailable,
    :package_only,
    :slot_taken,
    :seat_held,
    :guests_over_sending_limit
  ]

  @doc "Handles the refusal `reason`: what the page then says, and where the booker goes."
  @spec handle(Socket.t(), Errors.classified_error()) ::
          {:offer_changed | :package_refused | :error, Socket.t()}
  def handle(socket, reason) when reason in @offer_refusals do
    case ChangedOffer.adopt(socket) do
      {:changed, socket, change} ->
        Logger.info("Booking refused: the meeting type is booked in another way now",
          reason: reason
        )

        {:offer_changed, refuse(socket, change || reason)}

      :unchanged ->
        refuse_as_offered(socket, reason)
    end
  end

  def handle(socket, reason), do: stay(socket, reason)

  defp refuse_as_offered(socket, :package_changed),
    do: PackageRefusal.handle(socket, :package_changed)

  defp refuse_as_offered(socket, reason), do: stay(socket, reason)

  defp stay(socket, reason) do
    log(reason)
    {:error, refuse(socket, reason)}
  end

  defp refuse(socket, reason) do
    socket
    |> BookingGuards.release_submission()
    |> Flash.put_flash(:error, BookingErrorMessage.message(reason))
  end

  # A refusal because the organiser's calendars could not all be read is the
  # check working as meant; `CalendarCheck` has already logged its cause.
  defp log(:availability_unverifiable),
    do: Logger.info("Booking refused: the organiser's availability could not be verified")

  defp log(reason) when reason in @expected_refusals,
    do: Logger.info("Booking refused", reason: LogFormat.reason(reason))

  defp log(reason),
    do: Logger.error("Failed to create meeting appointment", reason: LogFormat.reason(reason))
end
