defmodule TymeslotWeb.Themes.Shared.PaymentWait do
  @moduledoc """
  How an embedded page waiting for its Stripe Checkout finds the wait again
  after its socket reconnects.

  The wait is held in the socket, and a reconnect mounts the page afresh from
  its URL. So the URL carries a reference to the booking while the wait lasts
  (`param/0`, written by `PathHandlers` for `ChoicesInUrl`), beside the
  choices the booking was made from. It names the meeting, or the seat hold of
  a group booking, and the host it was made with, and is signed
  (`SignedToken`, purpose `:payment_wait`): a visitor cannot make one for
  another booking, and one from another host's page is refused, as is one an
  hour old.

  `find/2` runs on the connected mount alone (`LiveHelpers.Mount`), so a
  client patching its URL can neither enter a wait nor leave one. It
  subscribes to the booking's payment topic before it reads the booking, so an
  outcome landing between the two is not missed. `resume/2` then puts the page
  back on the wait, and when the payment has already ended, sends it the
  message the webhook broadcast meanwhile: the page leaves the wait by the
  same way in both cases (`InfoHandlers`), and once, since a message repeated
  after the wait has ended moves nothing.

  `Journey.Runtime.forget_payment_wait/1` forgets the reference with the rest
  of the wait, on its confirmation, its expiry and a restart, and the URL
  drops it in the same reply. A page that reconnects after that has no wait to
  come back to, so the embedding page is told of a booking once.
  """

  import Phoenix.Component, only: [assign: 2, assign: 3]

  alias Phoenix.LiveView.Socket
  alias Phoenix.PubSub
  alias Tymeslot.Availability.SlotKey
  alias Tymeslot.BookingSeries
  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.MeetingPayments.Checkout
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.SeatHolds
  alias Tymeslot.Meetings.SeatHoldSchema
  alias Tymeslot.MeetingTypes
  alias Tymeslot.SignedToken

  # Named so that the request log's parameter filter ("token") covers it.
  @param "payment_token"

  @booking_routes [:overview, :schedule, :booking]
  @utm_keys [:utm_source, :utm_medium, :utm_campaign, :utm_content, :utm_term]

  @typedoc "A wait found again, with the message that ended it meanwhile, if any."
  @type t :: %{
          token: String.t(),
          params: map(),
          meeting: MeetingSchema.t(),
          hold: SeatHoldSchema.t() | nil,
          meeting_type: map(),
          message: :paid | :expired | {:paid, binary()} | nil
        }

  @doc "The URL parameter that carries the reference."
  @spec param() :: String.t()
  def param, do: @param

  @doc """
  Assigns the reference (`:payment_token`) to the booking the page has just
  begun to wait for. Signed once, so the page's URL stays the same while it
  waits.
  """
  @spec start(Socket.t()) :: Socket.t()
  def start(%Socket{assigns: %{awaiting_payment_meeting: meeting} = assigns} = socket) do
    reference =
      case assigns[:awaiting_payment_hold] do
        %{id: hold_id} -> {:seat_hold, hold_id}
        nil -> {:meeting, meeting.id}
      end

    token = SignedToken.sign(:payment_wait, {meeting.organizer_user_id, reference})
    assign(socket, :payment_token, token)
  end

  @doc """
  The wait the URL's `params` refer to, for an embedded booking page of the
  host the reference was signed for; `:none` without a valid one, or once the
  booking was paid and has been cancelled or declined since, which leaves
  nothing to confirm or to pay. Leaves the page subscribed to the payment it
  found, and to nothing otherwise.
  """
  @spec find(Socket.t(), map()) :: {:ok, t()} | :none
  def find(
        %Socket{assigns: %{embedded: true, organizer_user_id: host_id, live_action: action}},
        %{@param => token} = params
      )
      when is_binary(token) and is_integer(host_id) and action in @booking_routes do
    with {:ok, reference} <-
           SignedToken.verify(:payment_wait, token, validate: &signed_for(&1, host_id)),
         :ok <- PubSub.subscribe(Tymeslot.PubSub, topic(reference)) do
      case read(reference, host_id) do
        {:ok, found} ->
          {:ok, Map.merge(found, %{token: token, params: params})}

        {:error, _not_waiting} ->
          PubSub.unsubscribe(Tymeslot.PubSub, topic(reference))
          :none
      end
    else
      {:error, _refused} -> :none
    end
  end

  def find(_socket, _params), do: :none

  defp signed_for({host_id, reference}, host_id), do: {:ok, reference}
  defp signed_for(_another_host, _host_id), do: {:error, :another_host}

  defp topic({:meeting, id}), do: Checkout.payment_topic(id)
  defp topic({:seat_hold, id}), do: SeatHolds.topic(id)

  defp read({:meeting, id}, host_id) do
    with {:ok, meeting} <- hosts_meeting(id, host_id),
         {:ok, message} <- message(meeting),
         {:ok, meeting_type} <- meeting_type(meeting.meeting_type_id, host_id) do
      {:ok, %{meeting: meeting, hold: nil, meeting_type: meeting_type, message: message}}
    end
  end

  defp read({:seat_hold, id}, host_id) do
    with %SeatHoldSchema{} = hold <- SeatHolds.get(id) || {:error, :not_found},
         {:ok, meeting} <- hosts_meeting(hold.meeting_id, host_id),
         {:ok, meeting_type} <- meeting_type(hold.meeting_type_id, host_id) do
      {:ok,
       %{meeting: meeting, hold: hold, meeting_type: meeting_type, message: seat_message(hold)}}
    end
  end

  # Not `Meetings.get_meeting_for_organizer/2`, which leaves out a booking not
  # yet paid.
  defp hosts_meeting(id, host_id) do
    case Meetings.get_meeting(id) do
      {:ok, %{organizer_user_id: ^host_id} = meeting} -> {:ok, meeting}
      _missing_or_another_hosts -> {:error, :not_found}
    end
  end

  # What the webhook broadcast if the payment has ended, else nil.
  defp message(meeting) do
    case Checkout.checkout_outcome(BookingPayments.payment_for_meeting(meeting.id), meeting) do
      :processing -> {:ok, nil}
      booked when booked in [:confirmed, :awaiting_approval] -> {:ok, :paid}
      unbooked when unbooked in [:failed, :too_late] -> {:ok, :expired}
      _paid_and_ended_since -> {:error, :ended}
    end
  end

  defp seat_message(hold) do
    case Checkout.seat_checkout_outcome(hold, BookingPayments.payment_for_seat_hold(hold.id)) do
      :processing -> nil
      :confirmed -> {:paid, hold.participant_id}
      _released -> :expired
    end
  end

  defp meeting_type(id, host_id) when is_integer(id) do
    case MeetingTypes.get_meeting_type(id, host_id) do
      nil -> {:error, :no_meeting_type}
      meeting_type -> {:ok, meeting_type}
    end
  end

  defp meeting_type(_none, _host_id), do: {:error, :no_meeting_type}

  @doc """
  Puts the page back on the `wait` `find/2` found, once its meeting type is
  assigned and its URL applied. What the confirmation and the embedding page
  are told of the booking comes from the stored records: the slot, the
  answers, and the campaign tags where the booking stored any (it does only
  while booking analytics is on; the page's own URL still carries them
  otherwise). The URL's parameters are kept in `:resumed_payment_params`, for
  the arrival a wait that expires turns into (`LiveHelpers.Mount.arrive/2`).

  Stripe's address for the checkout is not stored, so a resumed wait offers no
  link to it.
  """
  @spec resume(Socket.t(), t()) :: Socket.t()
  def resume(socket, %{meeting: meeting, hold: hold, meeting_type: meeting_type} = wait) do
    if wait.message, do: send(self(), wait.message)

    slug = MeetingTypes.effective_slug(meeting_type)
    start = if hold, do: hold.start_time, else: meeting.start_time

    socket
    |> assign(
      current_state: :awaiting_payment,
      payment_token: wait.token,
      resumed_payment_params: wait.params,
      awaiting_payment_meeting: meeting,
      awaiting_payment_hold: hold,
      awaiting_payment_checkout_url: nil,
      duration: slug,
      selected_duration: slug
    )
    |> assign_slot(start || meeting.start_time)
    |> assign_answers(meeting, hold)
    |> assign_utm(meeting, hold)
    |> assign_series(meeting, hold)
  end

  defp assign_slot(socket, start) do
    local = DateTime.shift_zone!(start, socket.assigns[:user_timezone] || "Etc/UTC")

    assign(socket,
      selected_date: local |> DateTime.to_date() |> Date.to_iso8601(),
      selected_time: SlotKey.format(local)
    )
  end

  # A hold stores the booker's answers but not the questions, which are the
  # meeting type's, as the form asked them.
  defp assign_answers(socket, _shared_meeting, %SeatHoldSchema{} = hold) do
    assign(socket,
      custom_fields_snapshot: socket.assigns.engine.definitions,
      custom_field_answers: hold.custom_field_answers
    )
  end

  defp assign_answers(socket, meeting, nil) do
    assign(socket,
      custom_fields_snapshot: meeting.custom_fields_snapshot,
      custom_field_answers: meeting.custom_field_answers
    )
  end

  # A seat's booking stores no tags, and the group meeting's are another
  # booker's.
  defp assign_utm(socket, _shared_meeting, %SeatHoldSchema{}), do: socket

  defp assign_utm(socket, meeting, nil) do
    case meeting |> Map.take(@utm_keys) |> Map.reject(fn {_key, tag} -> tag in [nil, ""] end) do
      none when none == %{} -> socket
      utm -> assign(socket, :redirect_utm, utm)
    end
  end

  # A package's dates are read once its lead hold is paid (`InfoHandlers`).
  defp assign_series(socket, %{series_id: series_id}, nil) when is_binary(series_id) do
    case BookingSeries.get_booked(series_id) do
      {:ok, %{series: series, meetings: meetings}} ->
        assign(socket, series: series, series_meetings: meetings)

      {:error, :not_found} ->
        socket
    end
  end

  defp assign_series(socket, _meeting, _hold), do: socket
end
