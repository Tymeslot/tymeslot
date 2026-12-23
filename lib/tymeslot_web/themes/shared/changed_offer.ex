defmodule TymeslotWeb.Themes.Shared.ChangedOffer do
  @moduledoc """
  A meeting type booked in another way than the page shows.

  A host may change how a type's dates are booked (each on its own, a series,
  all together as a package) while nobody has booked them, and an open page
  is not told. It keeps offering what it read, so its submission is refused,
  and would be each time it is tried again. `adopt/1`, run on such a refusal,
  reads the type again and makes the page hold it as it now is; the caller
  shows the moment collecting the slot (`BookingFlow`). What the booker typed
  into the form is not touched.
  """

  alias Phoenix.LiveView.Socket
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.MeetingTypes.SeriesSettings
  alias TymeslotWeb.Live.Scheduling.NextAvailable
  alias TymeslotWeb.Themes.Shared.Journey.Facts.Series
  alias TymeslotWeb.Themes.Shared.LiveHelpers.StepEntry
  alias TymeslotWeb.Themes.Shared.PackageBooking

  @typedoc """
  What a change to or from a package is called (`BookingErrorMessage`); nil
  for any other, which the refusal itself words.
  """
  @type change :: :package_only | :package_ended | nil

  @doc """
  Holds the page's meeting type as stored when it is booked in another way
  than the page has it. `:unchanged` when it is not, and for a reschedule or
  a seat move, which moves a booking already made and offers no other way.
  """
  @spec adopt(Socket.t()) :: {:changed, Socket.t(), change()} | :unchanged
  def adopt(
        %Socket{
          assigns: %{meeting_type: %MeetingTypeSchema{id: id, user_id: user_id} = held} = assigns
        } = socket
      ) do
    with false <- moving?(assigns),
         %MeetingTypeSchema{} = stored <- MeetingTypes.get_meeting_type(id, user_id),
         true <- way(stored) != way(held) do
      {:changed, hold(socket, stored, held), change(stored, held)}
    else
      _moving_gone_or_same -> :unchanged
    end
  end

  def adopt(_socket), do: :unchanged

  defp moving?(assigns),
    do: is_binary(assigns[:reschedule_meeting_uid]) or is_binary(assigns[:reschedule_seat_token])

  defp way(%{series_mode: nil}), do: nil
  defp way(meeting_type), do: {meeting_type.series_mode, meeting_type.series_required}

  # As choosing another type does (`Facts.MeetingType`): a package's date was
  # never the booker's pick, and sessions chosen for the old way go.
  defp hold(socket, stored, held) do
    socket
    |> StepEntry.assign_meeting_type(stored)
    |> Series.clear()
    |> PackageBooking.leave(held)
    |> NextAvailable.follow_meeting_type()
  end

  defp change(stored, held) do
    cond do
      SeriesSettings.package?(stored) -> :package_only
      SeriesSettings.package?(held) -> :package_ended
      true -> nil
    end
  end
end
