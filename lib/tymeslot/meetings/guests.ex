defmodule Tymeslot.Meetings.Guests do
  @moduledoc """
  Domain logic for meeting guests.

  Owns the business operations around guests:

    * sanitising the raw guest-email list submitted with a booking,
    * the host inviting further guests once the booking exists, and
    * recording a guest's RSVP from a tokenised link.

  Persistence is delegated to `Tymeslot.Meetings.GuestQueries`; this module
  holds the rules.

  A guest may only respond while their invitation is open: the meeting is a
  live, agreed booking (not cancelled or declined, expired, completed, unpaid
  or still awaiting the host's approval), its time still holds (no reschedule
  is pending) and it has not yet started. Recording a
  response notifies the organiser's dashboard over PubSub; subscribe with
  `subscribe_to_rsvp_updates/1`.
  """

  alias Tymeslot.AccountLimits.SendingBudget
  alias Tymeslot.Auth
  alias Tymeslot.Bookings.CalendarJobs
  alias Tymeslot.Bookings.SeatEffects
  alias Tymeslot.Clock
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Meetings.GroupMeetingQueries
  alias Tymeslot.Meetings.GuestQueries
  alias Tymeslot.Meetings.GuestSchema
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.ParticipantQueries
  alias Tymeslot.Meetings.Seats
  alias Tymeslot.Meetings.Telemetry
  alias Tymeslot.Repo
  alias Tymeslot.Security.FieldValidators.EmailValidator
  alias Tymeslot.Validation.AddressList
  alias Tymeslot.Validation.Constraints

  require Logger

  @pubsub Tymeslot.PubSub

  @max_guests Constraints.guests_per_booking_range().last
  @default_booking_guests Constraints.default_guests_per_booking()

  @typedoc """
  A guest to insert: a bare address, or an address with the name its owner
  gave, which their emails and the host's dashboard then use, and optionally
  the guest's own `locale` and `timezone`, which their emails are then
  written in rather than the attendee's.
  """
  @type entry ::
          String.t()
          | %{
              required(:email) => String.t(),
              required(:name) => String.t() | nil,
              optional(:locale) => String.t() | nil,
              optional(:timezone) => String.t() | nil
            }

  @typedoc "Aggregate RSVP counts for a meeting's guest list."
  @type summary :: GuestSchema.summary()

  @doc """
  The most guests a single meeting can have: what the host may invite to
  their own meetings, and the highest limit a meeting type can set for the
  bookings on its public page (`limit_for/1`).
  """
  @spec max_guests() :: pos_integer()
  def max_guests, do: @max_guests

  @doc """
  How many guests one booking on the public page may bring when its meeting
  type sets no limit of its own: fewer than `max_guests/0`, since the booker
  can be anyone and every guest is emailed.
  """
  @spec default_booking_limit() :: pos_integer()
  def default_booking_limit, do: @default_booking_guests

  @doc """
  How many guests one booking of `meeting_type` may bring: the host's own
  limit for the type (`max_guests_per_booking`, at most `max_guests/0`), or
  `default_booking_limit/0` without one. A group booking is further bounded
  by the seats left on its time.
  """
  @spec limit_for(map() | nil) :: pos_integer()
  def limit_for(%{max_guests_per_booking: limit}) when is_integer(limit) and limit > 0,
    do: min(limit, @max_guests)

  def limit_for(_meeting_type), do: @default_booking_guests

  @doc """
  Sanitises a raw list of guest emails submitted with a booking.

  Trims and downcases each entry, drops blanks and anything that fails email
  validation, removes the primary attendee's own address, de-duplicates, and
  caps the result at `limit`: `max_guests/0` for the host's own meetings,
  `limit_for/1` for a booking from the public page. The limit has no default,
  so a new caller has to choose, and a public path cannot inherit the host's
  ceiling by leaving it out. Always returns a list — never raises.
  """
  @spec sanitize_emails([String.t()] | nil, String.t() | nil, pos_integer()) :: [String.t()]
  def sanitize_emails(emails, primary_email, limit) when is_list(emails) do
    primary = normalize(primary_email)

    emails
    |> Enum.map(&normalize/1)
    |> Enum.reject(&(&1 == "" or &1 == primary))
    |> Enum.filter(&valid_email?/1)
    |> Enum.uniq()
    |> Enum.take(limit)
  end

  def sanitize_emails(_emails, _primary_email, _limit), do: []

  @doc """
  Sanitises guests the host typed in, each a bare address or an address
  with a name (`t:entry/0`), as `sanitize_emails/3` does addresses: the
  same addresses are kept, and each keeps its name when it has a valid one.
  A name no guest could be given is dropped rather than the guest. Like
  `sanitize_emails/3`, the limit has no default.
  """
  @spec sanitize_entries([entry()] | nil, String.t() | nil, pos_integer()) :: [
          %{email: String.t(), name: String.t() | nil}
        ]
  def sanitize_entries(entries, primary_email, limit) when is_list(entries) do
    # The first valid name an address is given, wherever it repeats.
    names =
      Enum.reduce(entries, %{}, fn
        %{email: email} = entry, names ->
          case valid_name(Map.get(entry, :name)) do
            nil -> names
            name -> Map.put_new(names, normalize(email), name)
          end

        _email, names ->
          names
      end)

    entries
    |> Enum.map(fn
      %{email: email} -> email
      email -> email
    end)
    |> sanitize_emails(primary_email, limit)
    |> Enum.map(&%{email: &1, name: Map.get(names, &1)})
  end

  def sanitize_entries(_entries, _primary_email, _limit), do: []

  @doc """
  The sanitised `emails` as entries, each with the name `names` (a map by
  address) gives it, when that name is valid.
  """
  @spec with_names([String.t()], %{optional(String.t()) => String.t() | nil}) :: [
          %{email: String.t(), name: String.t() | nil}
        ]
  def with_names(emails, names) when is_map(names),
    do: Enum.map(emails, &%{email: &1, name: valid_name(Map.get(names, &1))})

  defp valid_name(name) when is_binary(name) do
    entry = %{email: "", name: String.trim(name)}
    if entry.name != "" and AddressList.valid_name?(entry), do: entry.name
  end

  defp valid_name(_name), do: nil

  @doc """
  Whether `email` is an address a guest can be invited at: the same rule
  `sanitize_emails/3` applies, so a form that checks an address with this
  never offers one the booking would then drop.
  """
  @spec valid_email?(term()) :: boolean()
  def valid_email?(email), do: EmailValidator.validate(email) == :ok

  @doc """
  Inserts the given sanitised guests for a meeting, each a bare address or an
  address with a name (`t:entry/0`).

  `invited_by` records who is inviting them (`:booker` for the person booking
  on the public page, `:organizer` for the host), so their invitation names
  the right person.

  Intended to be called inside the booking-creation transaction so that a
  failure rolls the whole booking back. Returns `{:ok, guests}` with the
  inserted rows, or `{:error, changeset}` on the first failure.
  """
  @spec create_for_meeting(binary(), [entry()], GuestSchema.inviter()) ::
          {:ok, [GuestSchema.t()]} | {:error, Ecto.Changeset.t()}
  def create_for_meeting(meeting_id, emails, invited_by \\ :booker)

  def create_for_meeting(_meeting_id, [], _invited_by), do: {:ok, []}

  def create_for_meeting(meeting_id, emails, invited_by)
      when is_binary(meeting_id) and is_list(emails) and invited_by in [:booker, :organizer] do
    insert_guests(%{meeting_id: meeting_id, invited_by: invited_by}, emails)
  end

  @doc """
  Inserts sanitised guest emails for a group-booking participant.

  Guests belong to the participant who added them and count towards the
  meeting's seats. Intended to run inside the seat-booking transaction so a
  failure rolls the whole seat back.
  """
  @spec create_for_participant(binary(), binary(), [String.t()]) ::
          {:ok, [GuestSchema.t()]} | {:error, Ecto.Changeset.t()}
  def create_for_participant(_meeting_id, _participant_id, []), do: {:ok, []}

  def create_for_participant(meeting_id, participant_id, emails)
      when is_binary(meeting_id) and is_binary(participant_id) and is_list(emails) do
    attrs = %{meeting_id: meeting_id, participant_id: participant_id, invited_by: :booker}
    insert_guests(attrs, emails)
  end

  @doc """
  Invites guests to a meeting the host already has, after the booking was made.

  Scoped to the organiser: a meeting `organizer_user_id` does not own is
  `{:error, :not_found}`, exactly as one that does not exist. The meeting must
  still be open to guests (`invitations_open?/1`), or `{:error, :closed}`. A
  group meeting is always `{:error, :closed}` here: its guests belong to the
  participant who brought them and each takes one of the slot's seats, so a
  guest the host adds with no participant would bypass the seat count.

  This is the host's own path. The meeting type's `allow_guests` decides what
  the *booker* may do on the public form, and says nothing about whom the host
  may invite to their own meeting afterwards; `Bookings.CreateAdHoc` treats it
  the same way.

  Returns only the guests actually added. Addresses already on the meeting are
  dropped rather than refused, so inviting a list twice is harmless and never
  produces a second invitation. `{:error, :full}` comes back when the meeting
  is already at `max_guests/0`, counted across the guests it already has, and
  `{:error, {:sending_limit, message}}`, adding no one, when the new guests'
  invitations do not fit the organiser's sending budget
  (`Tymeslot.AccountLimits.SendingBudget`); `message` says why, for the organiser.

  The meeting row is locked for the duration, so two additions cannot both
  read the same count and overshoot the cap, and the invitation job is
  enqueued in the same transaction as the rows it sends to: either both exist
  or neither does. An update of the organiser's calendar entry, which counts
  the guests, is queued after the commit.
  """
  @spec invite_for_organizer(binary(), integer(), [entry()] | nil) ::
          {:ok, [GuestSchema.t()]}
          | {:error,
             :not_found
             | :closed
             | :full
             | {:sending_limit, String.t()}
             | Ecto.Changeset.t()
             | String.t()}
  def invite_for_organizer(meeting_id, organizer_user_id, emails)
      when is_integer(organizer_user_id) do
    invited =
      Repo.transaction(fn ->
        with {:ok, meeting} <-
               MeetingQueries.lock_meeting_for_organizer(meeting_id, organizer_user_id),
             :ok <- ensure_open(meeting),
             {:ok, added} <- add_to_meeting(meeting, organizer_user_id, emails),
             :ok <- schedule_invitations(meeting, added) do
          {meeting, added}
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    with {:ok, {meeting, added}} <- invited do
      if added != [], do: refresh_calendar_entry(meeting)
      {:ok, added}
    end
  end

  @doc """
  Whether a meeting takes new guests and their responses: the booking is live
  and agreed, its time still holds (no reschedule is pending), and it has not
  started. `awaiting_approval` is live for the invitee, but the host has not
  agreed to it yet, so a guest would have nothing to answer.
  """
  @spec invitations_open?(MeetingSchema.t()) :: boolean()
  def invitations_open?(meeting) do
    MeetingState.active?(meeting) and not MeetingState.awaiting_approval?(meeting) and
      not MeetingState.slot_void?(meeting) and
      DateTime.after?(meeting.start_time, Clock.utc_now())
  end

  @doc """
  Whether the host may add guests to this meeting (`invite_for_organizer/3`):
  it is open to guests and is not a group meeting, whose guests are brought by
  its participants and counted against its seats.
  """
  @spec host_can_invite?(MeetingSchema.t()) :: boolean()
  def host_can_invite?(meeting),
    do: not MeetingSchema.group?(meeting) and invitations_open?(meeting)

  defp ensure_open(meeting) do
    if host_can_invite?(meeting), do: :ok, else: {:error, :closed}
  end

  defp add_to_meeting(meeting, organizer_user_id, emails) do
    existing = GuestQueries.list_for_meeting(meeting.id)
    known = MapSet.new(existing, &normalize(&1.email))
    room = @max_guests - length(existing)

    additions =
      emails
      |> sanitize_entries(meeting.attendee_email, @max_guests)
      |> Enum.reject(&MapSet.member?(known, &1.email))

    cond do
      additions == [] -> {:ok, []}
      room <= 0 -> {:error, :full}
      true -> invite_within_budget(meeting, organizer_user_id, Enum.take(additions, room))
    end
  end

  defp invite_within_budget(meeting, organizer_user_id, entries) do
    case SendingBudget.charge(organizer_user_id, Enum.map(entries, & &1.email)) do
      :ok -> create_for_meeting(meeting.id, entries, :organizer)
      {:error, :sending_limit, message} -> {:error, {:sending_limit, message}}
    end
  end

  defp schedule_invitations(_meeting, []), do: :ok

  defp schedule_invitations(meeting, added),
    do: EmailScheduler.schedule_guest_invitations(meeting.id, Enum.map(added, & &1.id))

  @doc """
  Looks up the open invitation behind an RSVP token without mutating anything.

  Returns the guest with its `:meeting` and `:participant` (the group-booking
  participant who invited them, or `nil`) preloaded. Returns
  `{:error, :not_found}` for an unknown token, or for a guest whose group
  booking participant has cancelled their seat, and `{:error, :meeting_closed}`
  when the meeting no longer takes responses (see the module doc).
  `{:error, :not_found}` also for a meeting whose host is pending deletion.
  """
  @spec get_open_invitation(String.t()) ::
          {:ok, GuestSchema.t()} | {:error, :not_found | :meeting_closed}
  def get_open_invitation(token) do
    with {:ok, guest} <- GuestQueries.get_by_token(token),
         :ok <- ensure_participant_open(guest),
         guest = Repo.preload(guest, [:meeting, :participant]),
         :ok <- ensure_host_active(guest.meeting) do
      if invitations_open?(guest.meeting), do: {:ok, guest}, else: {:error, :meeting_closed}
    end
  end

  @doc """
  The organiser of the meeting the invitation behind `token` is to, open or
  closed. A link that can no longer be answered still says whose meeting it was
  for; one naming no invitation, or a meeting whose host is pending deletion,
  says nothing.
  """
  @spec organizer_user_id(String.t()) :: {:ok, integer()} | {:error, :not_found}
  def organizer_user_id(token) do
    with {:ok, guest} <- GuestQueries.get_by_token(token),
         %{meeting: %{organizer_user_id: user_id} = meeting} when is_integer(user_id) <-
           Repo.preload(guest, :meeting),
         :ok <- ensure_host_active(meeting) do
      {:ok, user_id}
    else
      _unknown -> {:error, :not_found}
    end
  end

  # The meetings of a host pending deletion are about to go; their RSVP links
  # answer as unknown, like every other public page of that host.
  defp ensure_host_active(%{organizer_user_id: user_id}) when is_integer(user_id) do
    if Auth.deletion_pending?(user_id), do: {:error, :not_found}, else: :ok
  end

  defp ensure_host_active(_meeting), do: :ok

  @doc """
  Records a guest's RSVP from their token and notifies the organiser.

  `response` must be `:accepted` or `:declined`. Stamps `responded_at` with
  the current time and broadcasts `{:guest_rsvp_updated, meeting_id}` to the
  organiser's RSVP topic. Returns the updated guest with its `:meeting`
  preloaded, `{:error, :not_found}` for an unknown token,
  `{:error, :meeting_closed}` when the meeting no longer takes responses,
  `{:error, :full}` when a guest of a group booking who had declined answers
  yes while no seat is free (see `can_accept?/1`), and
  `{:error, :invalid_response}` for anything other than accept/decline.

  A guest of a group booking holds a seat until they decline; their seat is
  then free for others. An answer that frees or takes a seat refreshes what
  the booking page offers at once. On any meeting, a guest dropping out or
  coming back also queues an update of the organiser's calendar entry, which
  says who is coming.
  """
  @spec record_rsvp(String.t(), :accepted | :declined) ::
          {:ok, GuestSchema.t()}
          | {:error,
             :not_found | :meeting_closed | :full | :invalid_response | Ecto.Changeset.t()}
  def record_rsvp(token, response) when response in [:accepted, :declined] do
    result =
      with {:ok, guest} <- get_open_invitation(token),
           {:ok, updated} <- update_response(guest, response) do
        broadcast_rsvp_update(updated.meeting)

        if Seats.holds_seat?(guest) != Seats.holds_seat?(updated),
          do: attendance_changed(updated)

        {:ok, updated}
      end

    Telemetry.guest_rsvp(response, result)
    result
  end

  def record_rsvp(_token, _response), do: {:error, :invalid_response}

  @doc """
  Whether `guest` can answer yes now. Always, except for a guest of a group
  booking who declined and so gave their seat back: they can only while a
  seat is free. Read without a lock, for the page offering the answer;
  `record_rsvp/2` decides under the slot's lock.
  """
  @spec can_accept?(GuestSchema.t()) :: boolean()
  def can_accept?(%GuestSchema{status: :declined, participant_id: id, meeting: meeting})
      when is_binary(id) and is_struct(meeting, MeetingSchema),
      do: Seats.seats_left(meeting, meeting.capacity) > 0

  def can_accept?(_guest), do: true

  # A declined guest of a group booking answering yes takes a seat again, so
  # the seat is checked under the slot's lock, as a booking's are
  # (`GroupScheduling`): two such answers for the last seat cannot both win.
  defp update_response(%{status: :declined, participant_id: id} = guest, :accepted)
       when is_binary(id) do
    Repo.transaction(fn ->
      meeting = GroupMeetingQueries.lock_for_update(guest.meeting_id)

      with true <- seat_for_yes?(guest, meeting) || {:error, :full},
           {:ok, updated} <- GuestQueries.update_rsvp(guest, rsvp_attrs(:accepted)) do
        updated
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp update_response(guest, response), do: GuestQueries.update_rsvp(guest, rsvp_attrs(response))

  # The status is re-read under the lock: a yes submitted twice finds the
  # seat the first submit took already its own, rather than none left.
  defp seat_for_yes?(guest, meeting),
    do:
      GuestQueries.get_status(guest) != :declined or
        Seats.seats_left(meeting, meeting.capacity) > 0

  defp rsvp_attrs(response), do: %{status: response, responded_at: now()}

  # A decline gives a place up and a yes after a decline takes one. Only a
  # group booking's guests take seats others could book.
  defp attendance_changed(%{participant_id: participant_id, meeting: meeting}) do
    if is_binary(participant_id), do: SeatEffects.broadcast_and_invalidate(meeting)
    refresh_calendar_entry(meeting)
  end

  # The answer or invitation stands whether or not the entry can be updated. A
  # meeting that was never written to a calendar has no entry, and an update
  # would create one.
  defp refresh_calendar_entry(%{calendar_integration_id: nil, provider_event_id: nil}), do: :ok

  defp refresh_calendar_entry(meeting) do
    with {:error, reason} <- CalendarJobs.schedule_job(meeting, "update") do
      Logger.warning("Failed to queue a calendar update for a change of guests",
        meeting_id: meeting.id,
        reason: LogFormat.reason(reason)
      )
    end

    :ok
  end

  # A guest brought by a group-booking participant loses their invitation when
  # that participant cancels their seat, even though the meeting carries on.
  # The voided link answers :not_found, so the public page shows the same
  # invalid-link screen as a bad token.
  defp ensure_participant_open(%{participant_id: nil}), do: :ok

  defp ensure_participant_open(%{participant_id: participant_id}) do
    case ParticipantQueries.get(participant_id) do
      {:ok, %{cancelled_at: nil}} -> :ok
      {:ok, _cancelled} -> {:error, :not_found}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  @doc """
  Subscribes the calling process to RSVP updates on the meetings organised by
  `user_id`. Subscribers receive `{:guest_rsvp_updated, meeting_id}`.
  """
  @spec subscribe_to_rsvp_updates(integer()) :: :ok | {:error, term()}
  def subscribe_to_rsvp_updates(user_id) when is_integer(user_id) do
    Phoenix.PubSub.subscribe(@pubsub, rsvp_topic(user_id))
  end

  @doc "Lists the guests attached to a meeting, oldest first."
  @spec list_for_meeting(binary()) :: [GuestSchema.t()]
  def list_for_meeting(meeting_id), do: GuestQueries.list_for_meeting(meeting_id)

  @doc """
  The invitations owed by bookings still held for their booker's email
  verification, which go out once those are verified: `account`, to all the
  guests brought to `organizer_user_id`'s bookings, and `addresses`, to each
  of `emails` on any host's.
  """
  @spec held_invitations(integer(), [String.t()]) :: SendingBudget.held()
  def held_invitations(organizer_user_id, emails) when is_integer(organizer_user_id) do
    now = Clock.utc_now()

    %{
      account: GuestQueries.count_held_for_organizer(organizer_user_id, now),
      addresses: GuestQueries.count_held_by_email(emails, now)
    }
  end

  @doc "The guests one participant of a group meeting brought, oldest first."
  @spec list_for_participant(binary()) :: [GuestSchema.t()]
  def list_for_participant(participant_id), do: GuestQueries.list_for_participant(participant_id)

  @doc "Aggregates RSVP counts for a list of guests."
  @spec summarize([GuestSchema.t()]) :: summary()
  def summarize(guests) when is_list(guests) do
    Enum.reduce(guests, GuestSchema.empty_summary(), fn %GuestSchema{status: status}, acc ->
      acc
      |> Map.update!(:total, &(&1 + 1))
      |> Map.update!(status, &(&1 + 1))
    end)
  end

  defp insert_guests(base_attrs, entries) do
    result =
      Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
        case GuestQueries.insert_guest(Map.merge(base_attrs, guest_attrs(entry))) do
          {:ok, guest} -> {:cont, {:ok, [guest | acc]}}
          {:error, changeset} -> {:halt, {:error, changeset}}
        end
      end)

    case result do
      {:ok, guests} -> {:ok, Enum.reverse(guests)}
      error -> error
    end
  end

  defp guest_attrs(%{email: _email, name: _name} = entry),
    do: Map.take(entry, [:email, :name, :locale, :timezone])

  defp guest_attrs(email) when is_binary(email), do: %{email: email}

  defp broadcast_rsvp_update(%{organizer_user_id: user_id, id: meeting_id})
       when is_integer(user_id) do
    Phoenix.PubSub.broadcast(@pubsub, rsvp_topic(user_id), {:guest_rsvp_updated, meeting_id})
  end

  defp broadcast_rsvp_update(_meeting), do: :ok

  defp rsvp_topic(user_id), do: "guest_rsvps:#{user_id}"

  defp normalize(nil), do: ""
  defp normalize(value) when is_binary(value), do: value |> String.trim() |> String.downcase()
  defp normalize(_value), do: ""

  defp now, do: DateTime.utc_now(:second)
end
