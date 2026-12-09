defmodule Tymeslot.InviteeDataTestHelpers do
  @moduledoc """
  What an invitee leaves behind, aged by how many days ago it ended: past
  meetings, guests, invitations and polls. Shared by the invitee erasure and
  retention purge tests.
  """

  import Tymeslot.Factory

  alias Tymeslot.Invitations
  alias Tymeslot.Invitations.InvitationSchema
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.GuestSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Polls.PollSchema
  alias Tymeslot.Polls.PollTimeSlotSchema

  @doc "The times of an hour that ended `days_ago` days ago; negative for one still to come."
  @spec ended(integer()) :: keyword(DateTime.t())
  def ended(days_ago) do
    end_time = DateTime.utc_now() |> DateTime.add(-days_ago, :day) |> DateTime.truncate(:second)
    [start_time: DateTime.add(end_time, -60, :minute), end_time: end_time]
  end

  @doc "A completed meeting that ended ten days ago; `attrs` override its fields."
  @spec past_meeting(keyword()) :: MeetingSchema.t()
  def past_meeting(attrs) do
    insert(:meeting, Keyword.merge(ended(10) ++ [status: :completed], attrs))
  end

  @doc "Adds a guest with the given email to `meeting`."
  @spec add_guest(MeetingSchema.t(), String.t()) :: GuestSchema.t()
  def add_guest(meeting, email) do
    {:ok, guest} =
      GuestQueries.insert_guest(%{meeting_id: meeting.id, email: email, name: "A Guest"})

    guest
  end

  @doc "Invites someone to a new invitation-only meeting type of `host`'s."
  @spec invite(struct(), map()) :: {MeetingTypeSchema.t(), InvitationSchema.t()}
  def invite(host, attrs) do
    type = insert(:meeting_type, user: host, invitation_only: true)
    {:ok, invitation} = Invitations.create(host.id, type, attrs)
    {type, invitation}
  end

  @doc "A poll of `host`'s whose one proposed time ended `days_ago` days ago."
  @spec poll_with_slot_ended(integer(), struct()) :: {PollSchema.t(), PollTimeSlotSchema.t()}
  def poll_with_slot_ended(days_ago, host) do
    poll = insert(:poll, user: host)
    slot = insert(:poll_time_slot, [poll: poll] ++ ended(days_ago))
    {poll, slot}
  end
end
