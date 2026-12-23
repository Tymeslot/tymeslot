defmodule TymeslotWeb.Themes.Shared.GuestBooking do
  @moduledoc """
  Socket-state orchestration for the booking form's guest field.

  Owns the in-flight guests while the invitee fills in the booking form, as
  the meeting type asks for them (`Tymeslot.Bookings.BookerGuests`): a list of
  addresses (adding with inline validation, removing, tracking the draft
  input), in the `:guest_emails` assign, or just how many are coming with the
  booker, in `:guest_count`. The booking submission reads them from there.

  Client-side validation here is for fast UX feedback only: the authoritative
  rule, with the meeting type's own limit, is re-applied by `BookerGuests`
  before persistence.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  import Phoenix.Component, only: [assign: 3]

  alias Tymeslot.Bookings.BookerGuests
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Scheduling.RescheduleContext
  alias Tymeslot.Scheduling.SeatMoveContext
  alias Tymeslot.Security.FieldValidators.EmailValidator
  alias TymeslotWeb.Components.MeetingUtils
  alias TymeslotWeb.Themes.Shared.Components.SeatBadge
  alias TymeslotWeb.Themes.Shared.Journey.Facts.Series

  @doc "Initial assigns for the guest field, set once at scheduling mount."
  @spec assign_defaults(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assign_defaults(socket) do
    socket
    |> assign(:guest_emails, [])
    |> assign(:guest_count, 0)
    |> assign(:guest_input, "")
    |> assign(:guest_error, nil)
    |> assign(:guests_open, false)
    |> assign(:max_guests, Guests.default_booking_limit())
    |> assign(:guest_cap_visible, true)
  end

  @doc "Tracks the draft guest email as the invitee types."
  @spec set_input(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def set_input(socket, value), do: assign(socket, :guest_input, to_string(value))

  @doc "Reveals the guest field from its collapsed state."
  @spec open(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def open(socket), do: assign(socket, :guests_open, true)

  @doc """
  Collapses the guest field back to its "+ Add guests" call to action.

  Clears any in-flight guests and the draft input — the close (×) control
  abandons the guest section entirely, so the field is reset to its initial
  state.
  """
  @spec close(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def close(socket) do
    socket
    |> assign(:guests_open, false)
    |> assign(:guest_emails, [])
    |> assign(:guest_input, "")
    |> assign(:guest_error, nil)
  end

  @doc """
  Validates and adds a guest email to the in-flight list.

  Returns the socket with `:guest_emails` extended and the input cleared on
  success, or `:guest_error` set (and the draft preserved) on a validation
  failure.
  """
  @spec add(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def add(socket, raw_email) do
    email = normalize(raw_email)
    emails = socket.assigns[:guest_emails] || []

    case validate(email, emails, socket) do
      :ok ->
        socket
        |> assign(:guest_emails, emails ++ [email])
        |> assign(:guest_input, "")
        |> assign(:guest_error, nil)

      {:error, message} ->
        assign(socket, :guest_error, message)
    end
  end

  @doc """
  Changes the number of guests coming with the booker by `change`, never
  below none. One more than the booking may bring is refused with
  `:guest_error`, which is where a cap the field does not show
  (`cap_visible?/1`) surfaces.
  """
  @spec change_count(Phoenix.LiveView.Socket.t(), integer()) :: Phoenix.LiveView.Socket.t()
  def change_count(socket, change) do
    count = max((socket.assigns[:guest_count] || 0) + change, 0)
    max_guests = socket.assigns[:max_guests] || Guests.default_booking_limit()

    if count > max_guests do
      assign(socket, :guest_error, over_count_message(max_guests + 1))
    else
      socket
      |> assign(:guest_count, count)
      |> assign(:guests_open, true)
      |> assign(:guest_error, nil)
    end
  end

  @doc """
  Takes back the number of guests the browser sent with the booking form
  after a reconnect, which mounts the page afresh with none
  (`Components.GuestField` keeps it in the form).

  Cut to what the meeting type and the slot allow, and ignored unless the
  page asks for a number and what was sent is a positive whole one.
  `restore_emails/2` does the same for addresses.
  """
  @spec restore_count(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def restore_count(socket, submitted) do
    count = BookerGuests.unnamed(whole_number(submitted), socket.assigns[:meeting_type])

    if count > 0 and guests_allowed?(socket.assigns) do
      socket
      |> assign(:guest_count, count)
      |> assign(:guests_open, true)
      |> assign_seat_cap()
    else
      socket
    end
  end

  @doc """
  Takes back the guest addresses the browser sent with the booking form
  after a reconnect, as `restore_count/2` does the number.

  Each address passes the checks of `add/2` or is dropped, up to the meeting
  type's limit. Those the slot no longer has room for are trimmed with the
  notice of `assign_seat_cap/1`, since the seats may have gone while the page
  was away. Ignored unless the page asks for addresses.
  """
  @spec restore_emails(Phoenix.LiveView.Socket.t(), term()) :: Phoenix.LiveView.Socket.t()
  def restore_emails(socket, [_first | _rest] = submitted) do
    # Asked as an open field, which a slot down to its last seat keeps on the
    # page to say why the guests went.
    if BookerGuests.asks_for(socket.assigns[:meeting_type]) == :email and
         guests_allowed?(Map.put(socket.assigns, :guests_open, true)),
       do: readd(socket, Enum.filter(submitted, &is_binary/1)),
       else: socket
  end

  def restore_emails(socket, _none), do: socket

  defp readd(socket, submitted) do
    limit = Guests.limit_for(socket.assigns[:meeting_type])
    restored = Enum.reduce(submitted, assign(socket, :max_guests, limit), &add(&2, &1))

    if restored.assigns[:guest_emails] in [nil, []] do
      socket
    else
      restored
      |> assign(:guests_open, true)
      |> assign(:guest_error, nil)
      |> assign_seat_cap()
    end
  end

  defp whole_number(submitted) when is_binary(submitted) do
    case Integer.parse(submitted) do
      {number, ""} -> number
      _not_whole -> nil
    end
  end

  defp whole_number(_submitted), do: nil

  defp over_count_message(people) do
    dngettext(
      "booking",
      "This booking can only be for %{count} person.",
      "This booking can be for up to %{count} people.",
      people
    )
  end

  @doc """
  The guests as the confirmation states them, or `nil` for a booking without
  any: their addresses, or how many people the booking is for. A series takes
  no guests, so its confirmation names none.
  """
  @spec summary(map()) :: %{label: String.t(), text: String.t()} | nil
  def summary(%{series: %{}}), do: nil

  def summary(%{guest_emails: [_guest | _rest] = emails}),
    do: %{label: dgettext("booking_confirmation", "Guests"), text: Enum.join(emails, ", ")}

  def summary(assigns) do
    if unnamed_guests(assigns) > 0 do
      %{
        label: dgettext("booking_confirmation", "Booked for"),
        text:
          dngettext(
            "booking_confirmation",
            "%{count} person",
            "%{count} people",
            spots(assigns)
          )
      }
    end
  end

  @doc """
  The spots of a group session the booker holds: their own and one for each
  guest they gave only as a number. A guest invited by address is told of a
  spot of their own.
  """
  @spec spots(map()) :: pos_integer()
  def spots(assigns), do: BookerGuests.people(%{emails: [], unnamed: unnamed_guests(assigns)})

  defp unnamed_guests(%{series: %{}}), do: 0

  # Moving a seat or a meeting keeps the guests its booking came with; the form
  # does not ask for them again.
  defp unnamed_guests(%{seat_move_context: %SeatMoveContext{seat: %{participant: participant}}}),
    do: participant.unnamed_guests

  defp unnamed_guests(%{reschedule_context: %RescheduleContext{meeting: meeting}}),
    do: meeting.unnamed_guests

  defp unnamed_guests(assigns), do: assigns[:guest_count] || 0

  @doc """
  Returns whether the booking form should show the guest field.

  Guests are allowed when the meeting type has `allow_guests: true` and the
  current flow is not a reschedule (adding guests to an existing meeting is
  not supported) or a series (whose sessions take no guests yet: the booker
  who switches to a single session gets the field back). Hidden outright once the seat cap has been driven to zero
  (the last seat on a group slot) — there is no room for a guest at all —
  unless the field was already open: a booker who had typed guests in before
  a seat broadcast dropped the cap to zero must still see the field (now
  capped at 0/0, with `assign_seat_cap/1`'s trim notice) rather than have it,
  and the explanation for why their guests vanished, disappear together.
  """
  @spec guests_allowed?(map()) :: boolean()
  def guests_allowed?(assigns) do
    if Series.request(assigns), do: false, else: single_guests_allowed?(assigns)
  end

  defp single_guests_allowed?(%{max_guests: 0} = assigns), do: assigns[:guests_open] == true

  defp single_guests_allowed?(assigns) do
    case assigns[:meeting_type] do
      %{allow_guests: true} -> assigns[:is_rescheduling] != true
      _other -> false
    end
  end

  @doc """
  Recomputes the `:max_guests` assign from the seats left on the selected slot,
  trimming any guests the new slot has no room for, and forgetting those given
  in the way the meeting type does not ask for (another type was chosen since).

  Call whenever the booker commits to a slot (booking-step entry) and after a
  live seat refresh — the cap must always reflect the seats the booker can
  actually still claim beyond their own.

  The trim matters as much as the cap. A booker who added three guests while
  five seats were free, and then lost seats to other bookers, would otherwise
  carry all three into every later slot: the seat transaction refuses
  `1 + guests` over capacity, so every slot small enough would bounce back as
  "no longer available" without ever mentioning guests. Dropping the guests
  that no longer fit — newest first, since the earliest invited are the ones
  the booker chose first — keeps the list honest and the error truthful.
  """
  @spec assign_seat_cap(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assign_seat_cap(socket) do
    prev_cap = socket.assigns[:max_guests]
    cap = seat_cap(socket.assigns)
    {emails, count} = guests_asked_for(socket.assigns)
    kept = Enum.take(emails, cap)
    kept_count = min(count, cap)
    notice = trim_notice(emails, kept) || count_notice(count, kept_count)

    # A broadcast that leaves this booker's cap unchanged must not clobber an
    # in-flight validation error from the add form. One that does change the
    # cap clears any stale notice unless it produces a fresh one of its own.
    error =
      cond do
        notice -> notice
        cap == prev_cap -> socket.assigns[:guest_error]
        true -> nil
      end

    socket
    |> assign(:max_guests, cap)
    |> assign(:guest_cap_visible, cap_visible?(socket.assigns))
    |> assign(:guest_emails, kept)
    |> assign(:guest_count, kept_count)
    |> assign(:guest_error, error)
  end

  defp guests_asked_for(assigns) do
    case BookerGuests.asks_for(assigns[:meeting_type]) do
      :number -> {[], assigns[:guest_count] || 0}
      _emails_or_none -> {assigns[:guest_emails] || [], 0}
    end
  end

  defp trim_notice(before, kept) when length(before) > length(kept) do
    dngettext(
      "booking",
      "This time only has room for %{count} of your guests, so the rest were removed.",
      "This time only has room for %{count} of your guests, so the rest were removed.",
      length(kept)
    )
  end

  defp trim_notice(_before, _kept), do: nil

  defp count_notice(before, kept) when before > kept do
    dngettext(
      "booking",
      "This time only has room for %{count} person, so the number was lowered.",
      "This time only has room for %{count} people, so the number was lowered.",
      kept + 1
    )
  end

  defp count_notice(_before, _kept), do: nil

  @doc """
  Effective guest cap: the meeting type's guest limit (`Guests.limit_for/1`),
  bounded by `seats_left - 1` for a group meeting type with a known selected
  slot.
  """
  @spec seat_cap(map()) :: non_neg_integer()
  def seat_cap(assigns) do
    limit = Guests.limit_for(assigns[:meeting_type])

    with true <- MeetingTypes.group_type?(assigns[:meeting_type]),
         %{seats_left: seats_left} when is_integer(seats_left) <- selected_slot(assigns) do
      max(min(limit, seats_left - 1), 0)
    else
      _other -> limit
    end
  end

  @doc """
  Whether the guest field may show its cap (`added/cap`).

  On a group slot the cap is derived from the seats left, so showing it gives
  away the exact count. It is shown only where the slot itself shows that
  count (`SeatBadge.display/2` returns `spots_left`); otherwise the field
  shows just the number added, and the cap surfaces only as the refusal when
  the booker tries to add one guest too many.
  """
  @spec cap_visible?(map()) :: boolean()
  def cap_visible?(assigns) do
    with true <- MeetingTypes.group_type?(assigns[:meeting_type]),
         %{seats_left: seats_left} = slot when is_integer(seats_left) <- selected_slot(assigns) do
      match?(
        %{spots_left: spots} when is_integer(spots),
        SeatBadge.display(slot, assigns[:meeting_type])
      )
    else
      _other -> true
    end
  end

  defp selected_slot(%{selected_time: time} = assigns) when is_binary(time) do
    assigns[:available_slots]
    |> MeetingUtils.normalize_slot_list()
    |> Enum.find(&(&1.time == time))
  end

  defp selected_slot(_assigns), do: nil

  @doc "Removes a guest email from the in-flight list."
  @spec remove(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def remove(socket, email) do
    target = normalize(email)
    emails = Enum.reject(socket.assigns[:guest_emails] || [], &(&1 == target))

    socket
    |> assign(:guest_emails, emails)
    |> assign(:guest_error, nil)
  end

  defp validate("", _emails, _socket), do: {:error, blank_message()}

  defp validate(email, emails, socket) do
    max_guests = socket.assigns[:max_guests] || Guests.default_booking_limit()

    cond do
      length(emails) >= max_guests ->
        {:error,
         dngettext(
           "booking",
           "You can add up to %{count} guest.",
           "You can add up to %{count} guests.",
           max_guests,
           count: max_guests
         )}

      email in emails ->
        {:error, dgettext("booking", "%{email} has already been added.", email: email)}

      primary_email?(socket, email) ->
        {:error, dgettext("booking", "You don't need to add your own email as a guest.")}

      EmailValidator.validate(email) != :ok ->
        {:error, dgettext("booking", "Enter a valid email address.")}

      true ->
        :ok
    end
  end

  defp blank_message, do: dgettext("booking", "Enter a valid email address.")

  defp primary_email?(socket, email) do
    case socket.assigns[:form] do
      %{params: %{"email" => primary}} when is_binary(primary) -> normalize(primary) == email
      _other -> false
    end
  end

  defp normalize(value), do: value |> to_string() |> String.trim() |> String.downcase()
end
