defmodule TymeslotWeb.Themes.Shared.Journey.Facts.Attendee do
  @moduledoc """
  The attendee: the booking form, its location answer and its guests, and
  the submit that ends the booking.

  Needs the slot, the series when the booking needs one, and the answers
  when the meeting type has questions asked in a moment of their own;
  answers asked in its own moment go with its submit, which validates them.
  Showing a moment that collects it sets the form up
  (`StepEntry.handle_booking_entry/2`): the submission token, the reschedule
  prefill, and for a `/book` link without a day and a time the redirect to
  the schedule step. Known once a booking was made for the attendee. Its
  guests are part of it, not a fact of their own: they are fields of one
  form.
  """

  use TymeslotWeb.Themes.Shared.Journey.Fact

  import Phoenix.Component, only: [assign: 2]

  alias TymeslotWeb.Live.Scheduling.OrganizerHelpers
  alias TymeslotWeb.Themes.Shared.BookingFlow
  alias TymeslotWeb.Themes.Shared.BookingLocation
  alias TymeslotWeb.Themes.Shared.GuestBooking
  alias TymeslotWeb.Themes.Shared.Journey.Fact
  alias TymeslotWeb.Themes.Shared.Journey.Facts.Answers
  alias TymeslotWeb.Themes.Shared.Journey.Facts.Series
  alias TymeslotWeb.Themes.Shared.Journey.Runtime
  alias TymeslotWeb.Themes.Shared.LiveHelpers.StepEntry

  @events [
    :validate,
    :recover,
    :field_blur,
    :select_location,
    :select_video_provider,
    :select_venue,
    :location_phone,
    :toggle_guests,
    :close_guests,
    :guest_input,
    :add_guest,
    :remove_guest,
    :guest_count,
    :submit
  ]

  @impl Fact
  def key, do: :attendee

  # Answers asked in a moment of their own must be known before the details
  # open. Answers asked in the attendee's own moment are not waited for: the
  # submit sends them with the details, and the submission validates them
  # and names each question that fails (`:refused_questions`),
  # so a screen that shows the questions above the form opens the form with
  # the time, and its submit is never dropped for an answer left blank.
  #
  # A series is chosen before the details too, when the booking needs one:
  # its sessions are what the details book.
  @impl Fact
  def requires(assigns) do
    answers =
      if Answers.required?(assigns) and not Answers.beside_attendee?(assigns),
        do: [:answers],
        else: []

    series = if Series.required?(assigns), do: [:series], else: []

    [:slot | series ++ answers]
  end

  @impl Fact
  def may_require, do: [:series, :answers]

  @impl Fact
  def required?(_assigns), do: true

  # A booking was made: its meeting's uid, or, for a seat on a group
  # meeting, whose uid names the shared slot and is never the booker's, the
  # seat's management token (`BookingSubmissionHandlerComponent`).
  @impl Fact
  def known?(assigns), do: booked?(assigns[:meeting_uid]) or booked?(assigns[:seat_token])

  @impl Fact
  def events, do: @events

  @impl Fact
  def handle(socket, :validate, data), do: BookingFlow.handle_form_validation(socket, data)

  # The browser sending back the form it held before the page reconnected.
  # The details go first: a guest is checked against the booker's own email.
  def handle(socket, :recover, %{"booking" => data} = sent) do
    {:noreply, socket} = BookingFlow.handle_form_validation(socket, data)

    {:noreply,
     socket
     |> BookingLocation.restore(sent)
     |> GuestBooking.restore_count(sent["guest_count"])
     |> GuestBooking.restore_emails(sent["guest_emails"])}
  end

  def handle(socket, :field_blur, field),
    do: {:noreply, OrganizerHelpers.mark_field_touched(socket, field)}

  def handle(socket, event, data)
      when event in [:select_location, :select_video_provider, :select_venue, :location_phone],
      do: {:noreply, BookingLocation.apply_event(socket, event, data)}

  def handle(socket, :toggle_guests, _data), do: {:noreply, GuestBooking.open(socket)}
  def handle(socket, :close_guests, _data), do: {:noreply, GuestBooking.close(socket)}
  def handle(socket, :guest_input, data), do: {:noreply, GuestBooking.set_input(socket, data)}
  def handle(socket, :add_guest, data), do: {:noreply, GuestBooking.add(socket, data)}
  def handle(socket, :remove_guest, data), do: {:noreply, GuestBooking.remove(socket, data)}

  def handle(socket, :guest_count, change),
    do: {:noreply, GuestBooking.change_count(socket, change)}

  def handle(socket, :submit, data),
    do: BookingFlow.submit_booking(socket, data, &Runtime.transition_to/3)

  @impl Fact
  def enter(socket, params), do: StepEntry.handle_booking_entry(socket, params)

  # The submit ends this fact; a "next" sent from the form moves nothing.
  @impl Fact
  def continue(socket), do: {:stay, socket}

  # The attendee moment makes a fresh token each time it opens again, and
  # forgetting the attendee forgets the booking made (`meeting_uid`, or a
  # seat's `seat_token`) and where it stood, which the confirmation of a paid
  # booking reads from its meeting type instead.
  @impl Fact
  def clear(socket),
    do:
      assign(socket,
        submission_token: nil,
        submission_processed: false,
        meeting_uid: nil,
        meeting_status: nil,
        verification_deadline_at: nil,
        booker_may_change: nil,
        seat_token: nil
      )

  defp booked?(value), do: is_binary(value) and value != ""
end
