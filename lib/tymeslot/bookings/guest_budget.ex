defmodule Tymeslot.Bookings.GuestBudget do
  @moduledoc """
  The host's sending budget (`Tymeslot.AccountLimits.SendingBudget`) on the
  guests a visitor brings to a booking.

  The booking is the visitor's, but its guests are invited in the host's
  name, so their addresses, and only those (never the booker's own), are
  charged to the host's budget. Over the budget, the booking is refused
  whole rather than made without its guests: the visitor is told, and can
  book without them, where a booking quietly missing its guests would
  leave them uninvited. The host is told too, on their dashboard and by
  email (`Tymeslot.AccountLimits.SendingBudget.RefusedBookings`).

  A booking that counts as it is made is charged then (`reserve/1`). One
  that waits for payment or for its booker to verify their address invites
  nobody until it is confirmed, and may never be: an abandoned checkout or
  an unverified booking must not spend the host's budget, nor use up its
  guests' own limits, with nothing sent. So it is only checked for room as
  it is made, and spends the budget once it is confirmed (`spend/1`,
  `spend/2`), as its invitations go out. By then the visitor has paid, or
  proved their address, so a budget spent meanwhile does not hold the
  invitations back.

  Verifying costs nothing, so bookings waiting for it take up room while
  they are held (`Guests.held_invitations/2`): otherwise a visitor could
  make any number while the budget has room, then verify them all and send
  far past it. A booking never verified gives its room back at its deadline.
  Until then it can keep other visitors from bringing guests, though not
  from booking, nor the host from inviting anyone. Bookings waiting for
  payment take up none: each costs its visitor a payment, and the budget
  can be passed by the guests of those paid for after it ran out.

  The room is read before the booking is written, so submissions made at
  the same moment may each find it and pass the budget by their guests.

  A booking charged as it is made and then not made after all (its slot
  taken meanwhile, a failed write) gives the charge back (`settle/2`), so
  a visitor retrying it does not spend the budget, or the guests' own
  limits, on invitations that never went.

  Only a spent budget that cannot take the guests is the host's to hear
  about. A guest whose own address has had too many invitations recently is
  refused whichever account invites them, and bookings held for verification
  are not shown to the host.
  """

  alias Tymeslot.AccountLimits.SendingBudget
  alias Tymeslot.AccountLimits.SendingBudget.RefusedBookings
  alias Tymeslot.Bookings.BookerGuests
  alias Tymeslot.Bookings.Create.Prepare
  alias Tymeslot.Meetings.EmailVerification
  alias Tymeslot.Meetings.Guests

  @doc """
  Charges the guests of the booking `booking_data` describes to its host's
  sending budget, once it has passed every other check: at once for a
  booking that counts as it is made, or, for one confirmed later, only
  checks there is room for them. `{:error, :guests_over_sending_limit}`
  when there is not, beside the guests of bookings held for verification.
  """
  @spec reserve(map()) :: :ok | {:error, :guests_over_sending_limit}
  def reserve(%{organizer_user_id: host_id} = booking_data) do
    %{emails: emails} = BookerGuests.from_booking(booking_data)

    case take_room(host_id, emails, confirmed_later?(booking_data)) do
      :ok ->
        :ok

      {:error, :sending_limit, _owner_message} ->
        :ok = record_refusal(host_id, emails)
        {:error, :guests_over_sending_limit}
    end
  end

  defp take_room(_host_id, [], _confirmed_later?), do: :ok

  defp take_room(host_id, emails, confirmed_later?) do
    held = Guests.held_invitations(host_id, emails)

    with :ok <- SendingBudget.check(host_id, emails, held) do
      if confirmed_later?, do: :ok, else: SendingBudget.charge(host_id, emails)
    end
  end

  @doc """
  Settles what `reserve/1` charged once the booking `booking_data`
  describes has been attempted, answering `result`, the outcome of making
  it: a booking made keeps the charge, and one that failed gives it back.
  """
  @spec settle(result, map()) :: result when result: term()
  def settle({:error, _reason} = failure, booking_data) do
    :ok = give_back(booking_data, confirmed_later?(booking_data))
    failure
  end

  def settle(made, _booking_data), do: made

  @doc """
  Spends the host's budget on the guests of `meeting`, a booking held for
  payment or verification that has just been confirmed.
  """
  @spec spend(map()) :: :ok
  def spend(%{id: meeting_id, organizer_user_id: host_id}) do
    meeting_id |> Guests.list_for_meeting() |> spend_on(host_id)
  end

  @doc """
  Spends the host's budget on the guests `participant` brought to the group
  meeting `meeting`, as their held seat has just been confirmed.
  """
  @spec spend(map(), map()) :: :ok
  def spend(%{organizer_user_id: host_id}, %{id: participant_id}) do
    participant_id |> Guests.list_for_participant() |> spend_on(host_id)
  end

  defp spend_on(guests, host_id) when is_integer(host_id) and host_id > 0,
    do: SendingBudget.spend(host_id, Enum.map(guests, & &1.email))

  # A booking with no host left (the account deleted meanwhile) has nobody's
  # budget to spend.
  defp spend_on(_guests, _no_host), do: :ok

  defp record_refusal(host_id, emails) do
    if SendingBudget.room_for?(host_id, emails),
      do: :ok,
      else: RefusedBookings.record(host_id)
  end

  # A booking confirmed later was only checked, so it holds nothing to give
  # back.
  defp give_back(_booking_data, true), do: :ok

  defp give_back(%{organizer_user_id: host_id} = booking_data, false),
    do: SendingBudget.release(host_id, BookerGuests.from_booking(booking_data).emails)

  # A paid booking waits for its checkout (a group's as a held seat), and
  # one on a type requiring verification for its booker's address.
  defp confirmed_later?(booking_data),
    do:
      Prepare.paid?(booking_data) or
        EmailVerification.required?(Map.get(booking_data, :meeting_type))
end
