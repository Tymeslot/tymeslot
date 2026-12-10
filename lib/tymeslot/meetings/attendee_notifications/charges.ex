defmodule Tymeslot.Meetings.AttendeeNotifications.Charges do
  @moduledoc """
  The sending budget (`Tymeslot.Security.SendingBudget`) on attendee
  notices.

  Every email `Tymeslot.Meetings.AttendeeNotifications` sends goes from the
  platform in the organiser's name, so each recipient the organiser never
  invited through Tymeslot is charged to their budget before it is sent:
  the guests of an event made in another calendar and synced in. Guests the
  organiser did invite were charged then, and cost nothing again.

  `charge/3` is for the caller to run as the user asks for the notice
  (Tell guests, a delete that tells them, a removal), so a refusal is
  theirs to see before anything is written. The immediate send paths charge
  again through `before_send/3` for anyone the caller's charge did not cover
  (a guest a sync added meanwhile) and send nothing when refused, and the
  debounced update reaches only the addresses already charged
  (`SendingBudget.charged/2`).
  """

  alias Tymeslot.Meetings.AttendeeNotifications.Recipients
  alias Tymeslot.Security.SendingBudget

  @doc """
  Charges the organiser `owner_user_id` for telling `attendees` about
  `event`: those a notice would reach (not the organiser's own addresses,
  nor anyone who declined) whom they never invited through Tymeslot
  (`SendingBudget.charge_new_recipients/2`). `:ok` for an event the user
  does not organise, about which nothing is sent.

  Call it as the user asks for the notice, before anything is written or
  scheduled, so that a refusal reaches them and nothing goes out.
  """
  @spec charge(map(), [map()], pos_integer()) :: :ok | SendingBudget.refusal()
  def charge(event, attendees, owner_user_id) when is_list(attendees) do
    if Recipients.organised_by?(event, owner_user_id),
      do: charge_recipients(attendees, event, owner_user_id),
      else: :ok
  end

  @doc """
  The charge on a send path itself, for the `recipients` (attendee maps or
  addresses) about to be emailed about `event`: `:ok`, or the refusal inside
  the `{:error, reason}` those paths answer with.
  """
  @spec before_send([map() | String.t()], map(), pos_integer() | nil) ::
          :ok | {:error, {:sending_limit, String.t()}}
  def before_send(recipients, event, owner_user_id) when is_integer(owner_user_id) do
    attendees = Enum.map(recipients, &as_attendee/1)

    case charge_recipients(attendees, event, owner_user_id) do
      :ok -> :ok
      {:error, :sending_limit, message} -> {:error, {:sending_limit, message}}
    end
  end

  # An email with no organiser goes in nobody's name, and charges nobody.
  def before_send(_recipients, _event, nil), do: :ok

  defp charge_recipients(attendees, event, owner_user_id) do
    excluded = Recipients.excluded(event, owner_user_id)

    emails =
      attendees
      |> Enum.map(&Recipients.email/1)
      |> Enum.reject(&(is_nil(&1) or &1 in excluded))

    SendingBudget.charge_new_recipients(owner_user_id, emails)
  end

  defp as_attendee(email) when is_binary(email), do: %{email: email}
  defp as_attendee(attendee), do: attendee
end
