defmodule Tymeslot.Bookings.BookerGuests do
  @moduledoc """
  The guests a booker brings to a booking, by the rule of its meeting type.

  A type that takes guests asks for them in one of two ways (its
  `guest_mode`): `:email`, an address for each, who is then invited, or
  `:number`, just how many are coming, who are told nothing. Only the way the
  type asks counts: addresses submitted to a type asking for a number, or a
  number submitted to one asking for addresses, are ignored, and both on a
  type that takes no guests.

  What the browser submitted is never trusted. Everything that prices,
  holds, books or limits a booking reads its guests from here, so the
  booking form, the seats and the charge cannot disagree.
  """

  alias Tymeslot.Bookings.Policy
  alias Tymeslot.Meetings.Guests

  @typedoc "The guests a booking brings: those with an address, and how many without."
  @type t :: %{emails: [String.t()], unnamed: non_neg_integer()}

  @typedoc "What a booking form submits: the addresses typed in, and the number picked."
  @type submitted :: %{
          optional(:guest_emails) => [String.t()] | nil,
          optional(:guest_count) => term()
        }

  @doc """
  The guests a booking of `meeting_type` brings, out of what was submitted:
  addresses cleaned (`Guests.sanitize_emails/3`), and either kind cut to the
  type's limit (`Guests.limit_for/1`).
  """
  @spec resolve(submitted(), String.t() | nil, map() | nil) :: t()
  def resolve(submitted, booker_email, meeting_type) do
    %{
      emails: emails(submitted[:guest_emails], booker_email, meeting_type),
      unnamed: unnamed(submitted[:guest_count], meeting_type)
    }
  end

  @doc "The guests of a booking being made, from its booking data."
  @spec from_booking(map()) :: t()
  def from_booking(%{meeting_type: meeting_type, form_data: form_data} = booking_data) do
    %{
      emails: emails(Map.get(booking_data, :guest_emails), form_data["email"], meeting_type),
      unnamed: Map.get(booking_data, :unnamed_guests, 0)
    }
  end

  @doc "How many people the booking is for: the booker and every guest they bring."
  @spec people(t()) :: pos_integer()
  def people(%{emails: emails, unnamed: unnamed}) when is_integer(unnamed),
    do: 1 + length(emails) + unnamed

  @doc """
  The guests a booking of `meeting_type` brings without an address: the
  number submitted, cut to the type's limit, or none on a type that does not
  ask for one or when what was submitted is no positive whole number.
  """
  @spec unnamed(term(), map() | nil) :: non_neg_integer()
  def unnamed(count, meeting_type) when is_integer(count) and count > 0 do
    if asks_for(meeting_type) == :number,
      do: min(count, Guests.limit_for(meeting_type)),
      else: 0
  end

  def unnamed(_count, _meeting_type), do: 0

  @doc "How a type asks for guests: by `:email`, by `:number`, or `nil` when it takes none."
  @spec asks_for(map() | nil) :: :email | :number | nil
  def asks_for(meeting_type) do
    if Policy.guests_allowed?(%{meeting_type: meeting_type}),
      do: Map.get(meeting_type, :guest_mode, :email)
  end

  defp emails(submitted, booker_email, meeting_type) do
    if asks_for(meeting_type) == :email,
      do: Guests.sanitize_emails(submitted, booker_email, Guests.limit_for(meeting_type)),
      else: []
  end
end
