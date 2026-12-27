defmodule Tymeslot.Meetings.MeetingSchema do
  @moduledoc """
  Ecto schema for meetings with comprehensive fields for calendar integration,
  video conferencing, and meeting lifecycle management.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Tymeslot.Meetings.MeetingRules
  alias Tymeslot.Meetings.MeetingState
  alias Tymeslot.Meetings.UniqueInvitation
  alias Tymeslot.Meetings.UniqueSlot
  alias Tymeslot.MeetingTypes.LocationKind

  @type calendar_sync_status :: :externally_deleted | :externally_modified

  @type t :: %__MODULE__{
          id: binary() | nil,
          uid: String.t() | nil,
          calendar_uid: String.t() | nil,
          title: String.t() | nil,
          summary: String.t() | nil,
          description: String.t() | nil,
          start_time: DateTime.t() | nil,
          end_time: DateTime.t() | nil,
          duration: integer() | nil,
          location: String.t() | nil,
          location_kind: LocationKind.t() | nil,
          location_option_id: String.t() | nil,
          venue_id: integer() | nil,
          address_to_arrange: boolean(),
          meeting_type: String.t() | nil,
          capacity: pos_integer(),
          planned: boolean(),
          registration_closes_at: DateTime.t() | nil,
          seat:
            %{
              participant_id: binary(),
              seats_taken: non_neg_integer(),
              previous:
                %{seat_id: binary(), meeting_id: binary(), start_time: DateTime.t()} | nil,
              series_id: binary() | nil,
              series_position: pos_integer() | nil
            }
            | nil,
          organizer_name: String.t() | nil,
          organizer_email: String.t() | nil,
          organizer_title: String.t() | nil,
          organizer_user_id: integer() | nil,
          email_sender: Tymeslot.EmailSending.Sender.t() | nil,
          calendar_integration_id: integer() | nil,
          calendar_path: String.t() | nil,
          attendee_name: String.t() | nil,
          attendee_email: String.t() | nil,
          attendee_message: String.t() | nil,
          organizer_note: String.t() | nil,
          attendee_phone: String.t() | nil,
          attendee_company: String.t() | nil,
          attendee_timezone: String.t() | nil,
          attendee_locale: String.t(),
          unnamed_guests: non_neg_integer(),
          view_url: String.t() | nil,
          reschedule_url: String.t() | nil,
          cancel_url: String.t() | nil,
          meeting_url: String.t() | nil,
          video_room_id: String.t() | nil,
          video_room_ical_uid: String.t() | nil,
          video_provider: String.t() | nil,
          organizer_video_url: String.t() | nil,
          attendee_video_url: String.t() | nil,
          video_room_enabled: boolean(),
          video_room_created_at: DateTime.t() | nil,
          video_room_not_found_at: DateTime.t() | nil,
          video_room_expires_at: DateTime.t() | nil,
          reminder_time: String.t() | nil,
          default_reminder_time: String.t() | nil,
          reminders: [map()] | nil,
          reminders_sent: [map()] | nil,
          status: MeetingState.status(),
          cancelled_at: DateTime.t() | nil,
          cancellation_reason: String.t() | nil,
          reschedule_requested_at: DateTime.t() | nil,
          approval_requested_at: DateTime.t() | nil,
          approval_deadline_at: DateTime.t() | nil,
          verification_deadline_at: DateTime.t() | nil,
          verification_emails_sent: pos_integer() | nil,
          email_verified_at: DateTime.t() | nil,
          approval_resolved_at: DateTime.t() | nil,
          approval_declined_at: DateTime.t() | nil,
          approval_nudge_sent_at: DateTime.t() | nil,
          decline_reason: String.t() | nil,
          provisioning_started_at: DateTime.t() | nil,
          announced_at: DateTime.t() | nil,
          first_announced_at: DateTime.t() | nil,
          announced_without_link_at: DateTime.t() | nil,
          organizer_email_sent: boolean(),
          attendee_email_sent: boolean(),
          reminder_email_sent: boolean(),
          calendar_sync_status: calendar_sync_status() | nil,
          calendar_sync_status_dismissed_at: DateTime.t() | nil,
          provider_event_id: String.t() | nil,
          provider_event_ical_uid: String.t() | nil,
          deleted_calendar_event_id: String.t() | nil,
          seen_calendar_event_id: String.t() | nil,
          missing_event_notice: String.t() | nil,
          ical_sequence: integer(),
          last_notified_state: map(),
          notified_end_time: DateTime.t() | nil,
          seen_calendar_end_time: DateTime.t() | nil,
          accepted_calendar_start_time: DateTime.t() | nil,
          custom_fields_snapshot: [map()],
          custom_field_answers: map(),
          attendee_texts: map() | nil,
          show_as_free: boolean(),
          attachments_snapshot: [map()],
          utm_source: String.t() | nil,
          utm_medium: String.t() | nil,
          utm_campaign: String.t() | nil,
          utm_content: String.t() | nil,
          utm_term: String.t() | nil,
          referrer_host: String.t() | nil,
          tracking_params: map(),
          visitor_hash: String.t() | nil,
          invitee_data_erased_at: DateTime.t() | nil,
          series_id: Ecto.UUID.t() | nil,
          series_position: integer() | nil,
          booking_page_id: integer() | nil,
          invitation_id: integer() | nil,
          booking_page: any() | Ecto.Association.NotLoaded.t() | nil,
          confirming_poll: any() | Ecto.Association.NotLoaded.t() | nil,
          organizer_user: any() | Ecto.Association.NotLoaded.t() | nil,
          calendar_integration: any() | Ecto.Association.NotLoaded.t() | nil,
          video_integration: any() | Ecto.Association.NotLoaded.t() | nil,
          venue: any() | Ecto.Association.NotLoaded.t() | nil,
          meeting_type_ref: any() | Ecto.Association.NotLoaded.t() | nil,
          guests: [Tymeslot.Meetings.GuestSchema.t()] | Ecto.Association.NotLoaded.t(),
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "meetings" do
    # `uid` is the booking's bearer capability: the cancel and reschedule links
    # are built from it, so it must never leave Tymeslot except in those links.
    # `calendar_uid` is what the booking is called in external calendars (the
    # event UID written to the organiser's calendar and to the attendee's
    # `.ics`), and grants nothing. Every calendar create, match, update and
    # delete goes by `calendar_uid`, which `MeetingRules` mints.
    field(:uid, :string)
    field(:calendar_uid, :string)
    field(:title, :string)
    field(:summary, :string)
    field(:description, :string)
    field(:start_time, :utc_datetime)
    field(:end_time, :utc_datetime)
    field(:duration, :integer)
    field(:location, :string)
    # What kind of place `location` names, and which of the meeting type's
    # location options produced it. Stated rather than inferred from the
    # string, which stops carrying meaning the moment a host writes their own
    # label; the option id pins the choice so a later edit to the meeting type
    # cannot rewrite what this booking agreed to.
    field(:location_kind, Ecto.Enum, values: LocationKind.all())
    field(:location_option_id, :string)
    field(:meeting_type, :string)

    # Seats this slot was booked with, snapshotted once at creation (like
    # `title`/`organizer_name`) rather than re-read from the meeting type.
    # A solo meeting is always `1`. `Tymeslot.Meetings.group?/1` is the one
    # place that turns this into a group/solo predicate — see its @doc.
    field(:capacity, :integer, default: 1)

    # A session the host planned on a fixed-date group type
    # (`Tymeslot.Meetings.PlannedSessions`), created before anyone booked:
    # it stays when its last participant leaves, and is offered until
    # `registration_closes_at` (or its start, when that is nil).
    field(:planned, :boolean, default: false)
    field(:registration_closes_at, :utc_datetime)

    # Set only on the view of a group meeting as one seat sees it
    # (`Tymeslot.Meetings.SeatView`), never on a row read from the database:
    # which seat the view is of, the seats taken on the slot when the event
    # about it fired, and the seat a move replaced. Integrations read it to
    # address that seat, and the seat's place in a booking series, which the
    # group meeting row does not carry.
    field(:seat, :map, virtual: true)
    # Notification-only identity snapshot. It holds no credentials and is never
    # cast or persisted; a handler shares it across all recipient views.
    field(:email_sender, :any, virtual: true)
    # On the host's own list only: what keeps this date of a package from
    # being cancelled (`Tymeslot.Meetings.PackageDates.put_locks/2`).
    field(:package_lock, Ecto.Enum, values: [:booked, :held], virtual: true)

    # Organizer details
    field(:organizer_name, :string)
    field(:organizer_email, :string)
    field(:organizer_title, :string)
    # What the organiser wrote to the guest on a meeting they created
    # themselves. Never the attendee's words: those are `attendee_message`.
    field(:organizer_note, :string)

    belongs_to(:organizer_user, Tymeslot.Auth.UserSchema,
      foreign_key: :organizer_user_id,
      type: :id
    )

    # Calendar integration tracking
    belongs_to(:calendar_integration, Tymeslot.Integrations.Calendar.CalendarIntegrationSchema,
      type: :id
    )

    belongs_to(:video_integration, Tymeslot.Integrations.Video.VideoIntegrationSchema, type: :id)

    # The saved venue an in-person booking was made at, so a reschedule can
    # open on it. `location` keeps the text snapshot: the venue may be edited
    # or deleted later without rewriting what this booking agreed to.
    belongs_to(:venue, Tymeslot.Venues.VenueSchema, type: :id)

    # Set when an in-person booking was made on a location offering no venue,
    # so the host arranges the address afterwards and the emails say so.
    # Recorded rather than read off a nil `venue_id`, which also means a
    # venue deleted after booking.
    field(:address_to_arrange, :boolean, default: false)

    belongs_to(:meeting_type_ref, Tymeslot.MeetingTypes.MeetingTypeSchema,
      foreign_key: :meeting_type_id,
      type: :id
    )

    field(:calendar_path, :string)

    # Attendee details
    field(:attendee_name, :string)
    field(:attendee_email, :string)
    field(:attendee_message, :string)
    field(:attendee_phone, :string)
    field(:attendee_company, :string)
    field(:attendee_timezone, :string)
    field(:attendee_locale, :string, default: "en")
    # Guests the booker brings without an address. A group meeting's are on
    # its participants. See `Tymeslot.Bookings.BookerGuests`.
    field(:unnamed_guests, :integer, default: 0)

    # URLs and links. `view_url`, `reschedule_url` and `cancel_url` are a copy
    # taken at booking time and go stale when the host's username or the base
    # URL changes; links shown to anyone come from
    # `Tymeslot.Meetings.MeetingLinks.for_meeting/1`.
    field(:view_url, :string)
    field(:reschedule_url, :string)
    field(:cancel_url, :string)
    field(:meeting_url, :string)

    # Video room integration
    field(:video_room_id, :string)
    # Set for a room that is a calendar event of its own (`RoomData`).
    field(:video_room_ical_uid, :string)
    # Retained independently of `video_integration_id` so a meeting still knows
    # where its room lives after the integration is deleted and the foreign key
    # nulls the link.
    field(:video_provider, :string)
    field(:organizer_video_url, :string)
    field(:attendee_video_url, :string)
    field(:video_room_enabled, :boolean, default: false)
    field(:video_room_created_at, :utc_datetime)
    # Set until the host has been asked about it (`UnreachedRoomQueries`).
    field(:video_room_not_found_at, :utc_datetime)
    field(:video_room_expires_at, :utc_datetime)

    # Reminder settings
    field(:reminder_time, :string)
    field(:default_reminder_time, :string)
    field(:reminders, {:array, :map}, default: nil)
    field(:reminders_sent, {:array, :map}, default: nil)

    # Grouped and read by `Tymeslot.Meetings.MeetingState`, which explains each
    # value; closed in the database by `meetings_status_must_be_known`.
    field(:status, Ecto.Enum,
      values: ~w(pending awaiting_payment awaiting_approval awaiting_verification confirmed
                 cancelled completed expired reschedule_requested)a,
      default: :pending
    )

    field(:cancelled_at, :utc_datetime)
    field(:cancellation_reason, :string)
    # Set while an organizer reschedule request is pending; independent of
    # `status` (see `Tymeslot.Meetings.MeetingState`). Cleared once the
    # attendee books a new time.
    field(:reschedule_requested_at, :utc_datetime)

    # The manual-approval clock, set only while the meeting type requires the
    # host to confirm each booking. `approval_deadline_at` is denormalised
    # rather than derived: the meeting type's window can be edited, or the type
    # archived, while a request is still outstanding, and the deadline the
    # invitee was promised must not move underneath them.
    field(:approval_requested_at, :utc_datetime)
    field(:approval_deadline_at, :utc_datetime)
    # Stamped by every host answer, an approval included, so it means "the host
    # decided" and nothing narrower. It is not the field that identifies a
    # decline; see `approval_declined_at`.
    field(:approval_resolved_at, :utc_datetime)
    # Stamped only by `Meetings.Approval.decline/2`, and the single fact that
    # tells a declined booking apart from every other cancelled one. `status`
    # cannot: a decline lands on `:cancelled` deliberately, so that the whole
    # cancellation pipeline (calendar deletion, refund resolution, cache
    # invalidation) applies to it unchanged. Nor can `approval_resolved_at`,
    # which an approval sets too and which therefore survives on a meeting that
    # was approved, held, and later cancelled in the ordinary way. Read it
    # through `Meetings.Approval.declined?/1` rather than matching on it.
    field(:approval_declined_at, :utc_datetime)
    field(:approval_nudge_sent_at, :utc_datetime)
    # Email verification clock; see `Tymeslot.Meetings.EmailVerification`.
    field(:verification_deadline_at, :utc_datetime)
    field(:email_verified_at, :utc_datetime)
    field(:verification_emails_sent, :integer)
    # The host's optional note when declining. Absent whenever they gave no
    # reason, so it marks nothing on its own.
    field(:decline_reason, :string)
    # Notification tracking
    # Stamped when `meeting.created` is raised, so the event is claimed once and
    # cannot fan out twice; see `Tymeslot.Notifications.Events.meeting_created/1`.
    # This is the live claim, not a history: a reschedule that sends a confirmed
    # booking back into the approval gate clears it, so the host's second
    # approval can claim the fan-out for the new time.
    field(:announced_at, :utc_datetime)
    # The permanent counterpart, stamped beside the first claim and cleared by
    # nothing. It answers "was this booking ever a live meeting the attendee
    # was told about?", which `announced_at` stops being able to answer the
    # moment a reschedule re-opens the gate, and which decides whether a
    # released request is refunded automatically or left to the host.
    field(:first_announced_at, :utc_datetime)
    # Set while the meeting's people were told about it without the join link
    # its video room will bring. Attaching the room clears it and emails them
    # the link (`Tymeslot.Meetings.VideoRoomAttachment`).
    field(:announced_without_link_at, :utc_datetime)

    # Email tracking
    field(:organizer_email_sent, :boolean, default: false)
    field(:attendee_email_sent, :boolean, default: false)
    field(:reminder_email_sent, :boolean, default: false)

    # External calendar sync
    field(:calendar_sync_status, Ecto.Enum, values: [:externally_deleted, :externally_modified])
    field(:calendar_sync_status_dismissed_at, :utc_datetime)
    field(:provider_event_id, :string)
    # The iCalendar UID of that event, by which it is found once the provider
    # gives it another id (Outlook and Exchange do when it is moved to another
    # calendar).
    # nil where the provider reported none, and for one written before it was kept.
    field(:provider_event_ical_uid, :string)
    # The identifier of the event Tymeslot itself deleted, while the meeting
    # still carries it (`CalendarEventMapping.deleted?/1`).
    field(:deleted_calendar_event_id, :string)
    # The identifier of the event known to have stood in the calendar, while
    # the meeting still carries it (`CalendarEventMapping.seen?/1`). nil on a
    # meeting whose event nothing has looked at since this was kept.
    field(:seen_calendar_event_id, :string)
    # What the host was last told is missing
    # (`CalendarEventMapping.missing_notice/1`).
    field(:missing_event_notice, :string)
    # When the job creating the calendar event was last set off, its video
    # job with it; written by `Bookings.CalendarJobs.schedule_job/2`. nil on a
    # meeting whose event is not created by a job.
    field(:provisioning_started_at, :utc_datetime)

    # Attendee notification tracking
    field(:ical_sequence, :integer, default: 0)
    field(:last_notified_state, :map, default: %{})

    # The end the booker was last told by an end change notice, or held before
    # a change not yet announced; nil when it knows the meeting as booked or
    # last rescheduled. Written only by the end change and reschedule paths.
    field(:notified_end_time, :utc_datetime)
    # The calendar end when last in step: at a sync (`Calendar.TimingChange`), after a write of
    # Tymeslot's own (`CalendarWriteTiming`), or on insert.
    field(:seen_calendar_end_time, :utc_datetime)
    # A start other than its own the calendar showed at its first read, accepted then.
    field(:accepted_calendar_start_time, :utc_datetime)

    # Custom booking fields
    field(:custom_fields_snapshot, {:array, :map}, default: [])
    field(:custom_field_answers, :map, default: %{})

    # Attendees' per-locale copies of the snapshot strings above; the plain
    # columns keep the organiser's original (`ContentTranslations.AttendeeTexts`).
    field(:attendee_texts, :map)

    # Confirmed from a poll: only its host manages it (`Tymeslot.Meetings.HostManaged`).
    field(:managed_by_host, :boolean, default: false)

    # Snapshot of the meeting type's show_as_free setting at booking time —
    # drives TRANSP/transparency on the calendar event written to the host.
    field(:show_as_free, :boolean, default: false)

    # Snapshot of the meeting type's host-uploaded attachments at booking time.
    field(:attachments_snapshot, {:array, :map}, default: [])

    # Guests added by the attendee at booking time
    has_many(:guests, Tymeslot.Meetings.GuestSchema,
      foreign_key: :meeting_id,
      preload_order: [asc: :inserted_at],
      on_delete: :delete_all
    )

    has_many(:participants, Tymeslot.Meetings.ParticipantSchema, foreign_key: :meeting_id)

    # Source attribution
    field(:utm_source, :string)
    field(:utm_medium, :string)
    field(:utm_campaign, :string)
    field(:utm_content, :string)
    field(:utm_term, :string)
    field(:referrer_host, :string)
    # Cookieless join key to the booking-page view in analytics_events.
    field(:visitor_hash, :string)
    field(:tracking_params, :map, default: %{})
    # The booking page the booking came through; nil for `/<username>`, a
    # direct link under it, or a booking that came through no page at all.
    # Deleting the page nils it (`on_delete: :nilify_all`).
    belongs_to(:booking_page, Tymeslot.BookingPages.BookingPageSchema, type: :id)
    # The poll this meeting was confirmed from, if any.
    has_one(:confirming_poll, Tymeslot.Polls.PollSchema, foreign_key: :confirmed_meeting_id)

    # The single-use invitation link booked through, if any; at most one live
    # meeting carries it (`Tymeslot.Meetings.UniqueInvitation`).
    field(:invitation_id, :id)

    # Stamped once the retention purge has removed everything the invitees
    # gave, so the purge passes over the meeting from then on. See
    # `Tymeslot.InviteeData`.
    field(:invitee_data_erased_at, :utc_datetime)

    # Read `series_position` only with `series_id`: a nilified series leaves it.
    belongs_to(:series, Tymeslot.BookingSeries.SeriesSchema, type: :binary_id)
    field(:series_position, :integer)

    timestamps(type: :utc_datetime)
  end

  @required_fields [
    :uid,
    :title,
    :start_time,
    :end_time,
    :organizer_name,
    :organizer_email,
    :attendee_name,
    :attendee_email
  ]

  @optional_fields [
    :calendar_uid,
    :summary,
    :description,
    :duration,
    :location,
    :location_kind,
    :location_option_id,
    :meeting_type,
    :meeting_type_id,
    :capacity,
    :planned,
    :registration_closes_at,
    :organizer_title,
    :organizer_user_id,
    :calendar_integration_id,
    :video_integration_id,
    :venue_id,
    :address_to_arrange,
    :calendar_path,
    :attendee_message,
    :organizer_note,
    :attendee_phone,
    :attendee_company,
    :attendee_timezone,
    :attendee_locale,
    :unnamed_guests,
    :view_url,
    :reschedule_url,
    :cancel_url,
    :meeting_url,
    :video_room_id,
    :video_room_ical_uid,
    :video_provider,
    :organizer_video_url,
    :attendee_video_url,
    :video_room_enabled,
    :video_room_created_at,
    :video_room_not_found_at,
    :video_room_expires_at,
    :reminder_time,
    :default_reminder_time,
    :reminders,
    :reminders_sent,
    :status,
    :organizer_email_sent,
    :attendee_email_sent,
    :reminder_email_sent,
    :cancelled_at,
    :cancellation_reason,
    :reschedule_requested_at,
    :approval_requested_at,
    :approval_deadline_at,
    :verification_deadline_at,
    :email_verified_at,
    :approval_resolved_at,
    :approval_declined_at,
    :approval_nudge_sent_at,
    :decline_reason,
    :announced_at,
    :first_announced_at,
    :announced_without_link_at,
    :calendar_sync_status,
    :calendar_sync_status_dismissed_at,
    :provider_event_id,
    :provider_event_ical_uid,
    :deleted_calendar_event_id,
    :seen_calendar_event_id,
    :missing_event_notice,
    :ical_sequence,
    :last_notified_state,
    :custom_fields_snapshot,
    :custom_field_answers,
    :attendee_texts,
    :show_as_free,
    :attachments_snapshot,
    :utm_source,
    :utm_medium,
    :utm_campaign,
    :utm_content,
    :utm_term,
    :referrer_host,
    :tracking_params,
    :visitor_hash,
    :managed_by_host,
    :booking_page_id
  ]

  @group_required_fields [
    :uid,
    :title,
    :start_time,
    :end_time,
    :organizer_name,
    :organizer_email,
    :capacity
  ]

  @doc "The longest note an organiser may leave for the guest; see `Tymeslot.Meetings.MeetingRules`."
  defdelegate organizer_note_max_length, to: MeetingRules

  @doc "The longest title a meeting may have; see `Tymeslot.Meetings.MeetingRules`."
  defdelegate title_max_length, to: MeetingRules

  @doc """
  Changeset for a solo meeting, and for updates to any meeting.

  An already-persisted group meeting carries no attendee (its bookers live
  in `meeting_participants`), so updating one must not demand the attendee
  fields: it dispatches on the same `capacity > 1` predicate as
  `Tymeslot.Meetings.group?/1`. `group_changeset/2` is not usable here,
  because it also forces `status` back to `:confirmed`.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{capacity: capacity} = meeting, attrs) when capacity > 1 do
    base_changeset(meeting, attrs, @group_required_fields)
  end

  def changeset(meeting, attrs) do
    base_changeset(meeting, attrs, @required_fields)
  end

  @doc """
  Changeset for creating a group meeting's slot row.

  Group meetings hold no attendee — bookers live in `meeting_participants` —
  so `attendee_name`/`attendee_email` are not required. Status is
  `:confirmed` whatever the caller passes, with two exceptions: a slot held
  for its first booker's email check passes `:awaiting_verification`, and a
  slot created by a seat hold (`Tymeslot.Meetings.SeatHolds`) passes
  `status: :awaiting_payment`, and keeps it until its first paid seat
  confirms it. Any other status is ignored.

  An `:awaiting_payment` group meeting is outside
  `unique_confirmed_meeting_per_organizer_at_time`, which indexes only the
  slot-holding statuses (confirmed, awaiting approval, awaiting
  verification), so its single live row rests on the organiser's schedule
  lock alone (see `Tymeslot.Meetings.GroupScheduling`).
  """
  @spec group_changeset(t(), map()) :: Ecto.Changeset.t()
  def group_changeset(meeting, attrs) do
    changeset = base_changeset(meeting, attrs, @group_required_fields)
    put_change(changeset, :status, group_status(get_change(changeset, :status)))
  end

  defp group_status(status) when status in [:awaiting_payment, :awaiting_verification],
    do: status

  defp group_status(_status), do: :confirmed

  @status_transition_fields [
    :status,
    :cancelled_at,
    :cancellation_reason,
    :approval_requested_at,
    :approval_deadline_at
  ]

  @doc """
  Changeset for a bare status transition (cancel, external auto-cancel, a
  completed payment confirming its booking or moving it into the approval
  gate).

  Deliberately narrower than `changeset/2`: it casts and validates only the
  fields a status transition ever touches, so it works identically for solo
  meetings (attendee fields already set) and group meetings (which
  legitimately carry no `attendee_name`/`attendee_email` — see
  `group_changeset/2`). Reusing the full `changeset/2` here would wrongly
  demand attendee data the transition never changes; reusing
  `group_changeset/2` would silently force `status` back to `:confirmed`.
  """
  @spec status_changeset(t(), map()) :: Ecto.Changeset.t()
  def status_changeset(meeting, attrs) do
    meeting
    |> cast(attrs, @status_transition_fields)
    |> UniqueSlot.constrain()
    |> UniqueInvitation.constrain()
  end

  defp base_changeset(meeting, attrs, required_fields) do
    meeting
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> UniqueInvitation.cast_on_insert(attrs)
    |> cast_series_on_insert(attrs)
    |> MeetingRules.validate(required_fields)
  end

  # A booking joins its series when it is made, and nothing later moves it to
  # another series or another place in one.
  defp cast_series_on_insert(%Ecto.Changeset{data: %{__meta__: %{state: :built}}} = cs, attrs) do
    cs
    |> cast(attrs, [:series_id, :series_position])
    |> foreign_key_constraint(:series_id)
  end

  defp cast_series_on_insert(changeset, _attrs), do: changeset

  @doc "Whether a write lost the race for its slot; see `Tymeslot.Meetings.UniqueSlot`."
  defdelegate unique_slot_violation?(changeset), to: UniqueSlot, as: :violation?

  @doc """
  Whether the meeting was booked with room for more than one seat.

  The single owner of this predicate: `capacity` is snapshotted onto the
  row at creation and never re-derived from live participant counts or the
  meeting type, so the answer never flips later. Use
  `Tymeslot.MeetingTypes.MeetingTypeSchema.group?/1` instead where no
  meeting row exists yet.
  """
  @spec group?(t()) :: boolean
  def group?(%__MODULE__{capacity: capacity}), do: capacity > 1
end
