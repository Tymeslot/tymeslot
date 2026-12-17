defmodule Tymeslot.Meetings.AttendeeNotifications.Charges do
  @moduledoc """
  The sending budget (`Tymeslot.AccountLimits.SendingBudget`) on attendee
  notices.

  Every email `Tymeslot.Meetings.AttendeeNotifications` sends goes from the
  platform in the organiser's name, so each recipient the organiser never
  invited to the event through Tymeslot is charged to their budget before
  it is sent: the guests of an event made in another calendar and synced
  in. Guests the organiser did invite to it were charged then, and cost
  nothing again. What was charged is recorded per event, by the uid of its
  cached row (`event_uid/1`).

  `charge/3` is for the caller to run as the user asks for the notice
  (Tell guests, a delete that tells them, a removal), so a refusal is
  theirs to see before anything is written. The immediate send paths charge
  again through `before_send/3` for anyone the caller's charge did not cover
  (a guest a sync added meanwhile) and send nothing when refused. A notice
  sent later than it was asked for, by a job, reaches only the addresses
  already charged (`charged/3`): it charges nothing, since a refusal there
  would drop the notice with nobody to tell.
  """

  require Logger

  alias Tymeslot.AccountLimits.SendingBudget
  alias Tymeslot.Meetings.AttendeeNotifications.Recipients

  @doc """
  Charges the organiser `owner_user_id` for telling `attendees` about
  `event`: those a notice would reach (not the organiser's own addresses,
  nor anyone who declined) whom they never invited to it through Tymeslot
  (`SendingBudget.charge_new_recipients/3`). `:ok` for an event the user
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
  Charges the organiser `owner_user_id` for inviting `emails` to `event`,
  which exists already, whether or not they were invited to it before
  (`SendingBudget.charge/3`): an invitation is charged every time.
  """
  @spec invite(map(), [String.t()], pos_integer()) :: :ok | SendingBudget.refusal()
  def invite(event, emails, owner_user_id) when is_list(emails),
    do: SendingBudget.charge(owner_user_id, emails, event_uid(event))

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

  @doc """
  Meets the sending budget for the `recipients` (attendee maps or addresses)
  a send path is about to email about `event`, answering those it may email:

    * `:charge`: charges those never charged for the event (`before_send/3`)
      and answers them all, or the refusal, sending none;
    * `:charged_only`: for a job sending what was asked for earlier, charges
      nothing and answers those already charged (`charged/3`);
    * `:charge_or_charged`: for a cancellation, which reaches whoever it
      can: charges as `:charge` does, and when that is refused answers those
      already charged (`charged/3`), or the refusal when there are none;
    * `:invited`: for the invitations of a new event, charged as it was asked
      for, before it had a uid (`SendingBudget.charge/2`), records them all
      for it and answers them.
  """
  @spec for_send(
          :charge | :charged_only | :charge_or_charged | :invited,
          [map() | String.t()],
          map(),
          pos_integer() | nil
        ) ::
          {:ok, [map() | String.t()]} | {:error, {:sending_limit, String.t()}}
  def for_send(:charge, recipients, event, owner_user_id) do
    with :ok <- before_send(recipients, event, owner_user_id), do: {:ok, recipients}
  end

  def for_send(:charged_only, recipients, event, owner_user_id),
    do: {:ok, charged(recipients, event, owner_user_id)}

  def for_send(:charge_or_charged, recipients, event, owner_user_id) do
    with {:error, _refusal} = refused <- for_send(:charge, recipients, event, owner_user_id) do
      case charged(recipients, event, owner_user_id) do
        [] -> refused
        charged -> {:ok, charged}
      end
    end
  end

  def for_send(:invited, recipients, event, owner_user_id) when is_integer(owner_user_id) do
    :ok = SendingBudget.record(owner_user_id, emails(recipients), event_uid(event))
    {:ok, recipients}
  end

  def for_send(:invited, recipients, _event, nil), do: {:ok, recipients}

  @doc """
  Those of `recipients` (attendee maps or addresses, answered as given) a
  notice about `event` sent later than it was asked for may reach: the ones
  charged to the organiser `owner_user_id` for it. The others are logged,
  by count, since they will not hear of it.
  """
  @spec charged([map() | String.t()], map(), pos_integer() | nil) :: [map() | String.t()]
  def charged(recipients, event, owner_user_id) do
    kept = SendingBudget.charged(owner_user_id, emails(recipients), event_uid(event))
    allowed = MapSet.new(kept)
    reachable = Enum.filter(recipients, &MapSet.member?(allowed, email(&1)))

    case length(recipients) - length(reachable) do
      0 ->
        :ok

      dropped ->
        Logger.warning("Attendee notice not sent to guests never charged for the event",
          event_id: Map.get(event, :id),
          user_id: owner_user_id,
          dropped: dropped,
          kept: length(reachable)
        )
    end

    reachable
  end

  @doc """
  The name the sending budget records an event's charges under: the uid of
  its cached row, the one every path writing to or telling about the event
  addresses it by.
  """
  @spec event_uid(map()) :: String.t() | nil
  def event_uid(event), do: Map.get(event, :uid)

  defp charge_recipients(attendees, event, owner_user_id) do
    excluded = Recipients.excluded(event, owner_user_id)

    emails =
      attendees
      |> Enum.map(&Recipients.email/1)
      |> Enum.reject(&(is_nil(&1) or &1 in excluded))

    SendingBudget.charge_new_recipients(owner_user_id, emails, event_uid(event))
  end

  defp emails(recipients), do: recipients |> Enum.map(&email/1) |> Enum.filter(&is_binary/1)

  defp email(email) when is_binary(email), do: email
  defp email(attendee), do: Map.get(attendee, :email) || Map.get(attendee, "email")

  defp as_attendee(email) when is_binary(email), do: %{email: email}
  defp as_attendee(attendee), do: attendee
end
