defmodule TymeslotWeb.Themes.Shared.PaymentReturn.HostRedirect do
  @moduledoc """
  Sends an attendee back from the checkout on to the meeting type's redirect
  address (`redirect_url`), as the booking page does for an unpaid booking
  (`Shared.BookingSuccess`).

  Used by the processing pages alone, a meeting's (`PaymentReturn`) and a
  group seat's (`PaymentReturn.Seat`), and only once the visitor proved, by
  the checkout session id, that they are the one who paid: the details a type
  passes along are then their own. The page's `:meeting` is the booking as
  its booker sees it, which for a seat is its view
  (`Tymeslot.Meetings.SeatView`), so its `attendee_*` fields are the
  booker's in both cases.

  Not for a checkout started inside an embed (`from_embed=1` on the success
  URL, `MeetingPayments.CheckoutSessions`): the iframe waiting on the same
  payment tells the embedding page, which navigates, so this tab, opened
  from the iframe, stays put rather than redirect a second time. The marker
  only ever suppresses the redirect, so forging it gains nothing.

  The UTM tags are the ones the booking stored, which it does only while
  booking analytics is on: the page is reached from the payment provider, and
  the visitor's own landing URL is not in reach any more. A seat's booking
  stores none of its own, so it passes none.
  """

  alias Phoenix.LiveView
  alias Tymeslot.Bookings.RedirectParams
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.SeatView
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.RedirectAccess

  @utm_keys [:utm_source, :utm_medium, :utm_campaign, :utm_content, :utm_term]

  @doc """
  Redirects to the host's address when `outcome` says the booking stands
  (confirmed, or awaiting the organiser's approval). Any other outcome, or a
  type that sends its bookers nowhere, leaves the page as it is.
  """
  @spec redirect_when_booked(LiveView.Socket.t(), atom()) :: LiveView.Socket.t()
  def redirect_when_booked(%{assigns: %{from_embed: true}} = socket, _outcome), do: socket

  def redirect_when_booked(%{assigns: %{meeting: %MeetingSchema{} = meeting}} = socket, outcome)
      when outcome in [:confirmed, :awaiting_approval] do
    case redirect_url(meeting) do
      url when is_binary(url) -> LiveView.redirect(socket, external: url)
      nil -> socket
    end
  end

  def redirect_when_booked(socket, _outcome), do: socket

  defp redirect_url(%MeetingSchema{meeting_type_id: id, organizer_user_id: user_id} = meeting)
       when is_integer(id) and is_integer(user_id) do
    case MeetingTypes.get_meeting_type(id, user_id) do
      nil ->
        nil

      meeting_type ->
        meeting_type
        |> RedirectAccess.effective()
        |> RedirectParams.build(meeting, booker(meeting))
        |> Map.fetch!(:redirect_url)
    end
  end

  defp redirect_url(_meeting), do: nil

  defp booker(meeting) do
    %{
      name: meeting.attendee_name,
      email: meeting.attendee_email,
      timezone: meeting.attendee_timezone,
      utm: utm(meeting),
      custom_fields_snapshot: meeting.custom_fields_snapshot,
      custom_field_answers: meeting.custom_field_answers
    }
  end

  # A group meeting's row is shared, so its tags would be another booker's.
  defp utm(meeting) do
    if SeatView.participant_id(meeting), do: %{}, else: Map.take(meeting, @utm_keys)
  end
end
