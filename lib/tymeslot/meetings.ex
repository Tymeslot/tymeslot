defmodule Tymeslot.Meetings do
  @moduledoc """
  Business logic for managing meetings and appointments.
  Handles the complete meeting creation workflow including database persistence,
  calendar integration, and email notifications.
  """

  @behaviour Tymeslot.Security.EncryptedStorage

  alias Tymeslot.Bookings.{Cancel, CancelSeat, HostMove, RescheduleRequest}

  alias Tymeslot.Meetings.{
    CalendarEventConference,
    CalendarEvents,
    CalendarExport,
    CalendarMove,
    Cancellation,
    GuestQueries,
    Guests,
    GuestSchema,
    Listing,
    MeetingAccess,
    MeetingAnalyticsQueries,
    MeetingCalendarQueries,
    MeetingListQueries,
    MeetingQueries,
    MeetingSchema,
    ParticipantSchema,
    Recipient,
    SeatLookup,
    VideoRoomAttachment,
    VideoRooms
  }

  alias Tymeslot.Pagination.CursorPage
  alias Tymeslot.Security.EncryptedString

  # The guests' RSVP tokens and the group participants' seat tokens.
  @impl Tymeslot.Security.EncryptedStorage
  def encrypted_storage do
    for schema <- [GuestSchema, ParticipantSchema],
        do: {schema.__schema__(:source), EncryptedString.columns(schema)}
  end

  @doc """
  Looks up the open invitation behind a guest's RSVP token, with its meeting
  and inviting participant preloaded. Returns `{:error, :meeting_closed}`
  once the meeting no longer takes responses.
  """
  defdelegate get_guest_invitation(token), to: Guests, as: :get_open_invitation

  @doc "The organiser a guest's meeting belongs to, still taking responses or not."
  @spec guest_organizer_user_id(String.t()) :: {:ok, integer()} | {:error, :not_found}
  defdelegate guest_organizer_user_id(token), to: Guests, as: :organizer_user_id

  @doc """
  Records a guest's RSVP (`:accepted` / `:declined`) from their token and
  notifies the organiser's dashboard.
  """
  defdelegate record_guest_rsvp(token, response), to: Guests, as: :record_rsvp

  @doc """
  Whether a guest can answer yes now: not a guest of a group booking who
  declined while no seat is free.
  """
  defdelegate guest_can_accept?(guest), to: Guests, as: :can_accept?

  @doc "Subscribes the caller to guest RSVP updates on a user's meetings."
  defdelegate subscribe_to_guest_rsvp_updates(user_id),
    to: Guests,
    as: :subscribe_to_rsvp_updates

  @doc "Aggregates RSVP counts for a list of guests."
  defdelegate guest_rsvp_summary(guests), to: Guests, as: :summarize

  @doc """
  Returns once no write taking the meeting's Meet conference off its Google
  event is in flight, so a read of that event that follows sees the write's
  result (`Tymeslot.Meetings.CalendarEventConference.clear_under_lock/2`).
  """
  defdelegate await_event_conference_writes(meeting_id), to: MeetingQueries

  @doc """
  Asks the meeting's Google event `event_id` for a Meet conference in place
  (`Tymeslot.Meetings.CalendarEventConference.request_under_lock/2`).
  """
  defdelegate request_event_conference(meeting_id, event_id),
    to: CalendarEventConference,
    as: :request_under_lock

  @doc """
  Which of the calendar event `uids` belong to the organiser's group meetings
  with live seats, in one query.
  """
  defdelegate group_booking_uids_among(user_id, uids), to: Tymeslot.Meetings.GroupMeetingQueries

  @doc """
  Whether the organiser's meeting behind a calendar event's `uid` is a group
  meeting with live seats.
  """
  defdelegate group_booking_uid?(user_id, uid), to: Tymeslot.Meetings.GroupMeetingQueries

  @doc "Whether `meeting` was booked with room for more than one seat."
  defdelegate group?(meeting), to: MeetingSchema

  @doc "The video link the organiser joins `meeting` with, or `nil` without video."
  defdelegate organizer_join_url(meeting), to: Tymeslot.Meetings.JoinUrl

  @doc """
  `meeting` (or each of a list of meetings) with its live participants
  loaded into `:participants`, oldest booking first: the people a group
  meeting is with.
  """
  @spec with_live_participants(MeetingSchema.t()) :: MeetingSchema.t()
  @spec with_live_participants([MeetingSchema.t()]) :: [MeetingSchema.t()]
  defdelegate with_live_participants(meeting),
    to: MeetingListQueries,
    as: :preload_live_participants

  @doc "`with_live_participants/1` and the guests whose invitation still stands, in one preload."
  @spec with_live_people(MeetingSchema.t()) :: MeetingSchema.t()
  @spec with_live_people([MeetingSchema.t()]) :: [MeetingSchema.t()]
  defdelegate with_live_people(meeting), to: MeetingListQueries, as: :preload_live_people

  @doc """
  Sets `capacity` on a meeting type's future, live group meetings so they
  follow the type's new seat limit. Solo meetings are left alone. Returns the
  number of meetings updated.
  """
  defdelegate set_future_group_capacity(meeting_type_id, capacity, now),
    to: Tymeslot.Meetings.GroupMeetingQueries

  @doc "Tells open booking pages that a meeting type's seat availability changed."
  defdelegate broadcast_seat_change(meeting_type_id), to: Tymeslot.Meetings.SeatBroadcast

  @doc """
  Cancels a meeting including all side effects.

  Delegates to Bookings.Cancel module, as the public cancel link: `opts`
  takes only `acted_by: :host`, for a signed-in host using that link.
  """
  @spec cancel_meeting(MeetingSchema.t(), acted_by: :attendee | :host) ::
          {:ok, MeetingSchema.t()} | {:error, term()}
  def cancel_meeting(%MeetingSchema{} = meeting, opts \\ []) do
    Cancel.execute(meeting, Keyword.take(opts, [:acted_by]))
  end

  @doc """
  Returns everyone on the meeting who should receive attendee-facing
  notifications: the attendee of a solo meeting the host does not manage,
  one entry per live participant of a group one. See `Meetings.Recipient`.
  """
  @spec recipients(MeetingSchema.t()) :: [Recipient.t()]
  defdelegate recipients(meeting), to: Recipient, as: :for_meeting

  @doc """
  The people to tell of on a synced calendar event, as the options
  `Tymeslot.Meetings.CalendarEventBuilder.build_event_data/2` takes.

  `:attendees` is `[]` for a solo meeting: the event already carries its one
  attendee via the meeting's own `attendee_*` fields. A group meeting, whose
  `attendee_*` columns are always empty, lists `recipients/1`: one entry per
  live participant. `:guests` are the guests invited by email, declined ones
  included, whom the builder leaves out.
  """
  @spec people_for_calendar(MeetingSchema.t()) :: [
          attendees: [Recipient.t()],
          guests: [GuestSchema.t()]
        ]
  def people_for_calendar(meeting) do
    [
      attendees: if(group?(meeting), do: recipients(meeting), else: []),
      guests: GuestQueries.list_live_for_meeting(meeting.id)
    ]
  end

  @doc """
  Returns the meeting as the given recipient sees it, with `attendee_*`
  fields and management URLs overlaid for participant recipients.
  """
  @spec meeting_as_seen_by(MeetingSchema.t(), Recipient.t()) :: MeetingSchema.t()
  defdelegate meeting_as_seen_by(meeting, recipient), to: Recipient, as: :as_seen_by

  @doc """
  Cancels a participant's seat from their management token.

  Delegates to Bookings.CancelSeat; the last leaver cancels the whole
  meeting.
  """
  @spec cancel_seat(String.t()) ::
          {:ok, :seat_cancelled | :meeting_cancelled} | {:error, term()}
  def cancel_seat(management_token), do: CancelSeat.execute(management_token)

  @doc "Loads a live group-booking seat by its management token. See `Tymeslot.Meetings.SeatLookup`."
  @spec fetch_live_seat(String.t()) ::
          {:ok, SeatLookup.seat()} | {:error, SeatLookup.dead_end()}
  defdelegate fetch_live_seat(token), to: SeatLookup

  @doc "The organiser a seat's meeting belongs to, live or not. See `Tymeslot.Meetings.SeatLookup`."
  @spec seat_organizer_user_id(String.t()) :: {:ok, integer()} | {:error, :not_found}
  defdelegate seat_organizer_user_id(token), to: SeatLookup, as: :organizer_user_id

  @doc """
  Loads a live seat its participant may still cancel, refusing what
  `cancel_seat/1` would. See `Tymeslot.Meetings.SeatLookup`.
  """
  @spec fetch_cancellable_seat(String.t()) ::
          {:ok, SeatLookup.seat()} | {:error, SeatLookup.dead_end() | SeatLookup.refusal()}
  defdelegate fetch_cancellable_seat(token), to: SeatLookup

  @doc "Where the package a seat is one date of is managed. See `Tymeslot.Meetings.SeatLookup`."
  @spec seat_package_path(String.t()) :: {:ok, String.t()} | {:error, :not_found}
  defdelegate seat_package_path(token), to: SeatLookup, as: :package_path

  @doc """
  Works out which refund a host's cancellation choice implies.

  See `Tymeslot.Meetings.Cancellation` for the rule.
  """
  @spec resolve_cancellation_refund(map() | nil, map()) ::
          {:ok, Cancellation.refund_action()} | {:error, Cancellation.refund_error()}
  defdelegate resolve_cancellation_refund(payment, params),
    to: Cancellation,
    as: :resolve_refund

  @doc "Works out what cancelling a group session refunds. See `Tymeslot.Meetings.Cancellation`."
  @spec resolve_seat_refund([struct()], map()) ::
          {:ok, :refund_seats | :none} | {:error, :acknowledgement_required}
  defdelegate resolve_seat_refund(payments, params), to: Cancellation

  @doc """
  Cancels a meeting as its organiser (`acting_user_id`, else
  `{:error, :not_found}`) and issues the resolved refund, or, for a group
  session, records one per paid seat (`:refund_seats`). Returns
  `{:ok, cancelled, :refund_pending}` when Stripe has not confirmed a
  one-to-one refund yet (Tymeslot finishes it), and `{:error,
  {:refund_failed, reason}}` when the meeting was cancelled but the refund
  was declined. `seat_payment_ids:` names the paid seats the host chose
  against; others paid under the lock are `{:error, {:payments_changed,
  payments}}`, with nothing cancelled. See `Tymeslot.Meetings.Cancellation`.
  """
  @spec cancel_meeting_with_refund(
          Ecto.Schema.t(),
          integer(),
          Cancellation.refund_action(),
          keyword()
        ) :: {:ok, Ecto.Schema.t()} | {:ok, Ecto.Schema.t(), :refund_pending} | {:error, term()}
  defdelegate cancel_meeting_with_refund(meeting, acting_user_id, refund_action, opts \\ []),
    to: Cancellation,
    as: :cancel

  @doc "Moves a meeting the host manages to `new_start`; see `Tymeslot.Bookings.HostMove.move/3`."
  defdelegate move_by_host(meeting_uid, new_start, organizer_user_id), to: HostMove, as: :move

  @doc "Deletes a meeting's calendar event through an Oban worker; scheduling failures are not fatal."
  defdelegate cancel_calendar_event(meeting), to: CalendarEvents

  @doc "Deletes the event a meeting is letting go of; see `Tymeslot.Meetings.CalendarEvents.release_calendar_event/1`."
  defdelegate release_calendar_event(meeting), to: CalendarEvents

  # =====================================
  # Video Room Integration Functions
  # =====================================

  @doc "Adds a secure video room to an existing meeting; see `Tymeslot.Meetings.VideoRooms.add_video_room_to_meeting/1`."
  @spec add_video_room_to_meeting(String.t()) :: {:ok, MeetingSchema.t()} | {:error, term()}
  defdelegate add_video_room_to_meeting(meeting_id), to: VideoRooms

  @doc """
  Lets go of a video room the provider no longer has, and refreshes the
  calendar event of a booking still to come so it stops carrying the dead
  join link. See `Tymeslot.Meetings.VideoRoomAttachment.forget/2`.
  """
  @spec forget_video_room(MeetingSchema.t()) :: :ok
  defdelegate forget_video_room(meeting), to: VideoRoomAttachment, as: :forget

  # =====================================
  # Meeting List and Query Functions
  # =====================================

  @doc """
  Lists the organiser's upcoming live bookings, soonest first, up to `limit`.
  """
  @spec list_upcoming_meetings_for_organizer(pos_integer(), integer()) :: [MeetingSchema.t()]
  defdelegate list_upcoming_meetings_for_organizer(organizer_user_id, limit),
    to: MeetingListQueries,
    as: :upcoming_meetings_for_organizer

  @doc """
  Lists every upcoming meeting the organiser holds, whatever its status.
  """
  @spec list_upcoming_meetings_for_organizer(pos_integer()) :: [MeetingSchema.t()]
  defdelegate list_upcoming_meetings_for_organizer(organizer_user_id), to: MeetingListQueries

  @doc """
  Lists the organiser's live bookings overlapping the `[from, to)` window,
  ordered by start time; past ones included, cancelled, voided and (unless
  `include_hidden: true`) organiser-hidden ones not.
  """
  @spec list_meetings_in_range_for_organizer(pos_integer(), DateTime.t(), DateTime.t(), list) ::
          [MeetingSchema.t()]
  defdelegate list_meetings_in_range_for_organizer(organizer_user_id, from, to, opts \\ []),
    to: MeetingListQueries,
    as: :list_for_organizer_in_range

  @doc "The organiser's expired, unanswered booking requests overlapping `[from, to)`, by start."
  @spec list_expired_requests_in_range_for_organizer(pos_integer(), DateTime.t(), DateTime.t()) ::
          [MeetingSchema.t()]
  defdelegate list_expired_requests_in_range_for_organizer(organizer_user_id, from, to),
    to: MeetingListQueries,
    as: :list_expired_requests_for_organizer_in_range

  @doc "Searches the organiser's drawn bookings around `:from`. See `MeetingListQueries.search_for_organizer/3`."
  @spec search_for_organizer(pos_integer(), String.t(), keyword()) ::
          %{upcoming: [MeetingSchema.t()], past: [MeetingSchema.t()]}
  defdelegate search_for_organizer(organizer_user_id, term, opts), to: MeetingListQueries

  @doc "Every meeting id `user_id` organises, past and future."
  @spec list_meeting_ids_for_organizer(pos_integer()) :: [Ecto.UUID.t()]
  defdelegate list_meeting_ids_for_organizer(user_id),
    to: MeetingListQueries,
    as: :list_ids_for_organizer

  @doc "Locks `user_id`'s active one-to-one meetings until the caller's transaction ends."
  @spec lock_active_meetings_for_organizer(integer()) :: :ok
  defdelegate lock_active_meetings_for_organizer(user_id),
    to: MeetingQueries,
    as: :lock_active_for_organizer

  @doc """
  How many booking requests this organiser has not yet answered, a series
  request counted once; drives the dashboard's Requests tab badge.
  """
  @spec count_awaiting_approval_for_organizer(integer()) :: non_neg_integer()
  defdelegate count_awaiting_approval_for_organizer(organizer_user_id), to: MeetingQueries

  @doc """
  Sends a reschedule request email for a meeting, logging the outcome. See
  `Tymeslot.Bookings.RescheduleRequest.request/1`.
  """
  @spec send_reschedule_request(MeetingSchema.t()) :: :ok | {:error, term()}
  defdelegate send_reschedule_request(meeting), to: RescheduleRequest, as: :request

  @doc """
  The organiser's meeting with `meeting_id`, as a one-item page of dashboard
  cards (empty when they own no meeting by that id): the dashboard view a
  meeting's organiser links lead to
  (`Tymeslot.Meetings.MeetingLinks.host_view_url/1`).
  """
  @spec list_user_meeting(integer(), term()) :: {:ok, CursorPage.t()}
  defdelegate list_user_meeting(user_id, meeting_id), to: Listing

  @doc """
  High-level function to list meetings for a user based on a filter string.
  """
  @spec list_user_meetings_by_filter(integer(), String.t(), keyword()) ::
          {:ok, CursorPage.t()} | {:error, :invalid_cursor}
  def list_user_meetings_by_filter(user_id, filter, opts \\ []) do
    Listing.list_user_meetings_by_filter(user_id, filter, opts)
  end

  @doc """
  Gets a single meeting by ID.
  """
  @spec get_meeting(String.t() | integer()) :: {:ok, MeetingSchema.t()} | {:error, :not_found}
  defdelegate get_meeting(id), to: MeetingAccess

  @doc """
  Fetches a meeting by ID only if the given `organizer_user_id` owns it.

  The dashboard's lookup for every action that accepts a meeting id from the
  client. It never matches on an email address: an attendee holding an account
  under the booking email, or whoever later verifies an address the organiser
  gave up, must not be able to open or act on the meeting.
  """
  @spec get_meeting_for_organizer(String.t(), integer()) ::
          {:ok, MeetingSchema.t()} | {:error, :not_found}
  def get_meeting_for_organizer(id, organizer_user_id) do
    MeetingQueries.get_meeting_for_organizer(id, organizer_user_id)
  end

  @doc """
  Fetches a meeting by UID only if `organizer_user_id` owns and may see it, else
  `{:error, :not_found}`. Use it on any route that takes a meeting UID from the URL, to
  prevent IDOR attacks; attendee links use `MeetingAccess.get_meeting_by_uid_for_attendee/2`.
  """
  @spec get_meeting_by_uid_for_organizer(String.t(), integer()) ::
          {:ok, MeetingSchema.t()} | {:error, :not_found}
  defdelegate get_meeting_by_uid_for_organizer(uid, organizer_user_id), to: MeetingAccess

  @doc """
  Exports a solo meeting's calendar entry, as an `.ics` file or a Google
  Calendar address. See `Tymeslot.Meetings.CalendarExport.meeting/3`.
  """
  @spec calendar_export(String.t(), integer(), CalendarExport.format()) ::
          {:ok, String.t()} | {:error, :not_found}
  defdelegate calendar_export(uid, organizer_user_id, format \\ :ics),
    to: CalendarExport,
    as: :meeting

  @doc """
  Exports a group-booking seat's own calendar entry, as an `.ics` file or a
  Google Calendar address. See `Tymeslot.Meetings.CalendarExport.seat/2`.
  """
  @spec seat_calendar_export(String.t(), CalendarExport.format()) ::
          {:ok, String.t()} | {:error, :not_found}
  defdelegate seat_calendar_export(token, format \\ :ics), to: CalendarExport, as: :seat

  @doc """
  Exports a guest's calendar entry, as an `.ics` file or a Google Calendar
  address. See `Tymeslot.Meetings.CalendarExport.guest/2`.
  """
  @spec guest_calendar_export(String.t(), CalendarExport.format()) ::
          {:ok, String.t()} | {:error, :not_found}
  defdelegate guest_calendar_export(token, format \\ :ics), to: CalendarExport, as: :guest

  @doc """
  Which calendar entry the booker of `meeting` adds. See
  `Tymeslot.Meetings.CalendarExport.for_booker/1`.
  """
  @spec booker_calendar(map()) :: {:seat, String.t()} | {:meeting, String.t()} | :none
  defdelegate booker_calendar(meeting), to: CalendarExport, as: :for_booker

  @doc """
  Dismisses the calendar sync status banner for a meeting by recording the current timestamp.

  Returns `{:ok, meeting}` on success or `{:error, :not_found}` if the meeting does not exist.
  """
  @spec dismiss_calendar_sync_status(String.t(), integer()) ::
          {:ok, MeetingSchema.t()} | {:error, :not_found}
  def dismiss_calendar_sync_status(meeting_id, user_id) do
    MeetingCalendarQueries.dismiss_calendar_sync_status(meeting_id, user_id)
  end

  @doc """
  The time `meeting` can follow its moved calendar event to, or why it cannot.
  See `Tymeslot.Meetings.CalendarMove.offer/1`.
  """
  @spec calendar_move_offer(MeetingSchema.t()) ::
          {:ok, CalendarMove.offer()} | {:error, CalendarMove.refusal()}
  defdelegate calendar_move_offer(meeting), to: CalendarMove, as: :offer

  @doc """
  The calendar-move offers for the movable meetings among `meetings`, keyed by
  meeting id. See `Tymeslot.Meetings.CalendarMove.offers/1`.
  """
  @spec calendar_move_offers([MeetingSchema.t()]) :: %{String.t() => CalendarMove.offer()}
  defdelegate calendar_move_offers(meetings), to: CalendarMove, as: :offers

  @doc """
  Moves the organiser's booking to its calendar event's current time, provided
  it is still the `confirmed` offer the host agreed to. See
  `Tymeslot.Meetings.CalendarMove.move/3`.
  """
  @spec move_to_calendar_time(String.t(), integer(), CalendarMove.offer()) ::
          {:ok, MeetingSchema.t()} | {:error, CalendarMove.move_error()}
  defdelegate move_to_calendar_time(meeting_id, organizer_user_id, confirmed),
    to: CalendarMove,
    as: :move

  # =====================================
  # Analytics Query Functions
  # =====================================

  @doc "Counts all bookings (any status) for an organizer in the window; analytics volume primitive."
  @spec count_bookings(integer(), DateTime.t(), DateTime.t()) :: non_neg_integer()
  defdelegate count_bookings(organizer_user_id, from, to), to: MeetingAnalyticsQueries

  @doc "Booking counts grouped by `utm_source` (set rows only), one per booker; primitive for `Analytics.attribution_table/3`."
  @spec bookings_by_utm_source(integer(), DateTime.t(), DateTime.t()) :: [
          %{utm_source: String.t(), bookings: non_neg_integer()}
        ]
  defdelegate bookings_by_utm_source(organizer_user_id, from, to),
    to: MeetingAnalyticsQueries,
    as: :count_by_utm_source

  @doc "Counts distinct converting visitors (bookers carrying a `visitor_hash`) in the window."
  @spec count_converting_visitors(integer(), DateTime.t(), DateTime.t()) :: non_neg_integer()
  defdelegate count_converting_visitors(organizer_user_id, from, to), to: MeetingAnalyticsQueries

  @doc """
  Of `organizer_user_ids`, those who have had a real booking: not cancelled,
  booked by someone other than the organiser, group meetings included. See
  `Tymeslot.Meetings.MeetingAnalyticsQueries.organisers_with_real_booking/1`.
  """
  @spec organisers_with_real_booking([integer()]) :: [integer()]
  defdelegate organisers_with_real_booking(organizer_user_ids), to: MeetingAnalyticsQueries

  @doc "Distinct converting-visitor counts grouped by `utm_source`; primitive for `Analytics.attribution_table/3`."
  @spec converting_visitors_by_utm_source(integer(), DateTime.t(), DateTime.t()) :: [
          %{utm_source: String.t(), converting_visitors: non_neg_integer()}
        ]
  defdelegate converting_visitors_by_utm_source(organizer_user_id, from, to),
    to: MeetingAnalyticsQueries
end
