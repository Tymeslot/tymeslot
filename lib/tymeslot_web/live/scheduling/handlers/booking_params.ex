defmodule TymeslotWeb.Live.Scheduling.Handlers.BookingParams do
  @moduledoc """
  What a booking page submits for the booking itself (`meeting_params` of
  `Tymeslot.Bookings.Submitter`), read from the page's assigns, beside the
  form's own fields.
  """

  alias Tymeslot.BookingPages
  alias Tymeslot.Locales
  alias Tymeslot.Meetings.Approval
  alias TymeslotWeb.Live.Scheduling.AvailabilityHelpers
  alias TymeslotWeb.Themes.Shared.BookingLocation
  alias TymeslotWeb.Themes.Shared.ChosenLength
  alias TymeslotWeb.Themes.Shared.Journey.Facts.Series

  @doc """
  The `meeting_params` of a submission: what the page behind `socket` has
  settled, with the custom-field answers of `sanitized_params`.
  """
  @spec build(Phoenix.LiveView.Socket.t(), map()) :: map()
  def build(socket, sanitized_params) do
    params = %{
      date: socket.assigns.selected_date,
      time: socket.assigns.selected_time,
      shown_end: ChosenLength.shown_end(socket.assigns),
      duration: AvailabilityHelpers.duration_minutes(socket),
      user_timezone: socket.assigns.user_timezone,
      organizer_user_id: socket.assigns.organizer_user_id,
      meeting_type_id: meeting_type_id(socket.assigns),
      booking_page_id: BookingPages.page_id(socket.assigns[:organizer_profile]),
      requires_approval: Approval.required?(socket.assigns[:meeting_type]),
      attendee_locale: socket.assigns[:locale] || Locales.booking_default_locale(),
      # Always true for public booking flow
      with_video_room: true,
      custom_fields_snapshot: Map.get(sanitized_params, "custom_fields_snapshot", []),
      custom_field_answers: Map.get(sanitized_params, "custom_field_answers", %{}),
      guest_emails: socket.assigns[:guest_emails] || [],
      guest_count: socket.assigns[:guest_count] || 0,
      # Only the chosen option's id travels, with the provider picked within a
      # video option or the venue picked within an in-person one. What they
      # mean is re-derived from the host's own meeting type in
      # `Bookings.Policy`, so a forged id resolves to a location, a provider or
      # a venue the host already offers.
      location_option_id: BookingLocation.submitted_option_id(socket.assigns),
      location_phone: socket.assigns[:location_phone],
      location_video_integration_id: BookingLocation.submitted_video_id(socket.assigns),
      location_venue_id: BookingLocation.submitted_venue_id(socket.assigns),
      invitation_id: invitation_id(socket.assigns[:invitation]),
      # A paid booking made in an embed waits for its payment in the iframe,
      # which tells the embedding page (`BookingSuccess`); its Stripe tab
      # must not redirect as well (`PaymentReturn.HostRedirect`).
      checkout_from_embed: socket.assigns[:embedded] == true
    }

    put_series(params, Series.request(socket.assigns))
  end

  # Only a series travels as `:series`: a single session's params stay as
  # they always were. A series takes no guests, so any the booker added
  # before choosing one (the field then hides) are left behind.
  defp put_series(params, nil), do: params

  defp put_series(params, series),
    do: Map.merge(params, %{series: series, guest_emails: [], guest_count: 0})

  # The invitation the entry gate let this booking in on, if any.
  defp invitation_id(%{id: id}), do: id
  defp invitation_id(nil), do: nil

  defp meeting_type_id(%{meeting_type: %{id: id}}), do: id
  defp meeting_type_id(_assigns), do: nil
end
