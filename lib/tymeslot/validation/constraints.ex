defmodule Tymeslot.Validation.Constraints do
  @moduledoc """
  Centralised validation constraints for the Tymeslot application.

  This module is the single source of truth for numeric bounds, length limits,
  and Ecto-ready option lists used across schemas and domain modules. The
  validation architecture has four layers:

  1. **This module** defines the values (bounds, ranges, limits).
  2. **Field validators** (`Tymeslot.Security.FieldValidators.*`) own format
     rules (regex patterns, complexity checks).
  3. **Schemas** enforce constraints at the database boundary by calling
     `validate_number(field, Constraints.some_opts())` and delegating format
     checks to shared changeset validators.
  4. **Domain InputValidation modules** handle sanitisation, casting, rate
     limiting, and business rules not expressible in changesets.

  A validation rule lives in exactly one layer. If you need to change a bound,
  change it here — schemas and domain modules will pick it up automatically.
  """

  # Scheduling bounds

  @doc "The bounds both buffers share, in minutes."
  @spec buffer_minutes_range() :: Range.t()
  def buffer_minutes_range, do: 0..120

  @spec advance_booking_days_range() :: Range.t()
  def advance_booking_days_range, do: 1..365

  @doc """
  The bounds of the minimum notice, in hours: up to 90 days, for a host who
  needs weeks to prepare. The `meeting_types` check constraint repeats them.
  """
  @spec min_advance_hours_range() :: Range.t()
  def min_advance_hours_range, do: 0..2160

  @doc """
  How many years ahead of the owner's today a time-off period may end.

  Derived from `advance_booking_days_range/0` rather than picked: no schedule
  can offer a slot more than a year out, so a period reaching beyond that plus
  a generous margin closes nothing that was ever bookable. What a date past it
  really means is a mistyped year, and that mistake has no symptom other than
  an account nobody can book, for ever, with nothing on the booking page
  saying why.
  """
  @spec time_off_max_years_ahead() :: pos_integer()
  def time_off_max_years_ahead, do: 2

  @doc """
  The last day a time-off period may end on, read from the owner's `today`.

  Takes the date rather than reading the clock because only the caller knows
  whose timezone today is read in; a bound computed from UTC would be a day
  out for a host in Auckland.
  """
  @spec time_off_last_end_date(Date.t()) :: Date.t()
  def time_off_last_end_date(today), do: Date.shift(today, year: time_off_max_years_ahead())

  @doc """
  How long a meeting may be, in minutes.

  The floor is five rather than one because a booking shorter than that is a
  typo, not a product: it is below the smallest slot interval the grid can be
  drawn at (`slot_interval_minutes_range/0` starts at five too), so a
  three-minute meeting type has no honest way to be offered. The form has
  always shown five as its minimum; this is the rule behind it.
  """
  @spec duration_minutes_range() :: Range.t()
  def duration_minutes_range, do: 5..1440

  @doc """
  How many durations one meeting type may offer the booker to choose from,
  its own `duration_minutes` included. Enough for a 15-minute-to-two-hour
  ladder; beyond that the choice step stops being a quick pick.
  """
  @spec max_lengths_per_meeting_type() :: pos_integer()
  def max_lengths_per_meeting_type, do: 8

  @doc """
  The step a meeting type's duration moves in, in minutes: every duration is
  a whole multiple of it, matching the five-minute grid the slot intervals
  are drawn on.
  """
  @spec duration_step_minutes() :: pos_integer()
  def duration_step_minutes, do: 5

  @doc """
  How long a poll's proposed meeting may be, in minutes.

  Same floor and ceiling as `duration_minutes_range/0`, and for the same
  reasons: a whole-day workshop is a legitimate thing to schedule either way.
  """
  @spec poll_duration_minutes_range() :: Range.t()
  def poll_duration_minutes_range, do: 5..1440

  @spec slot_interval_minutes_range() :: Range.t()
  def slot_interval_minutes_range, do: 5..480

  @spec max_participants_range() :: Range.t()
  def max_participants_range, do: 1..999

  @doc """
  The participant limit a *group* meeting type may carry.

  `max_participants_range/0` starts at 1 because that is how a solo meeting
  type is stored. A type with group bookings switched on is a different
  question: 1 seat is not a small group, it is the toggle being off, so the
  form must reject it rather than silently store a solo type behind an
  enabled toggle.
  """
  @spec group_participants_range() :: Range.t()
  def group_participants_range, do: 2..max_participants_range().last

  @doc """
  The "last N spots" threshold of a group meeting type. A value at or above
  the type's capacity is allowed: the count then simply always shows.
  """
  @spec last_spots_threshold_range() :: Range.t()
  def last_spots_threshold_range, do: 1..max_participants_range().last

  @doc """
  How many guests a meeting type may let one booking bring, when its host
  sets the number: at least one (no guests at all is the guests switch). Its
  end is the overall limit on a meeting's guests,
  `Tymeslot.Meetings.Guests.max_guests/0`, which is also what the host may
  invite to their own meetings.
  """
  @spec guests_per_booking_range() :: Range.t()
  def guests_per_booking_range, do: 1..25

  @doc """
  How many guests one booking on the public booking page may bring when the
  meeting type sets no number of its own (`Tymeslot.Meetings.Guests.limit_for/1`).
  Lower than the overall limit on purpose: anyone can book, and every guest is
  sent an email, so a larger number is the host's choice for a type rather
  than every booking page's default.
  """
  @spec default_guests_per_booking() :: pos_integer()
  def default_guests_per_booking, do: 10

  @spec booking_limit_range() :: Range.t()
  def booking_limit_range, do: 1..500

  @doc """
  How long a host may take to answer a booking request, in hours.

  The lower bound is one hour rather than zero: a window a request cannot
  realistically be answered within is a request that always expires, which is
  worse for the invitee than not offering approval at all. The upper bound is
  two weeks, past which the hold on the slot costs more than the vetting is
  worth.
  """
  @spec approval_window_hours_range() :: Range.t()
  def approval_window_hours_range, do: 1..336

  @doc """
  How much a host may write when declining a booking request.

  The note is quoted verbatim into the invitee's email, so the cap is a
  boundary on what reaches a third party, not a storage limit: it is enforced
  where the reason is written, and mirrored as a `maxlength` on both places a
  host can type one.
  """
  @spec decline_reason_max_length() :: pos_integer()
  def decline_reason_max_length, do: 500

  @doc """
  The longest free-text place a meeting's location may carry.

  One value for the details of a phone or custom location on a meeting type,
  its translations, and the place an organiser types for an ad hoc booking or
  a poll, so that a poll and the meeting it creates accept the same text.
  """
  @spec location_details_max_length() :: pos_integer()
  def location_details_max_length, do: 500

  @doc """
  The approval window applied when a meeting type stores none.

  A day is long enough to cover an overnight or a weekend gap on either side of
  a working day, and short enough that an invitee is not left waiting without
  resolution.
  """
  @spec default_approval_window_hours() :: pos_integer()
  def default_approval_window_hours, do: 24

  @doc "The booking-limit fields, in day/week/month order."
  @spec booking_limit_fields() :: [atom()]
  def booking_limit_fields,
    do: [:max_bookings_per_day, :max_bookings_per_week, :max_bookings_per_month]

  @doc """
  The scheduling rules an availability schedule sets and a meeting type may
  override, in the order the editors show them.
  """
  @spec scheduling_policy_fields() :: [atom()]
  def scheduling_policy_fields,
    do: [:buffer_before_minutes, :buffer_after_minutes, :min_advance_hours, :advance_booking_days]

  @doc """
  The scheduling policy applied when no availability schedule can be resolved.

  These are also the column defaults on `availability_schedules`, pinned by
  `Tymeslot.Availability.AvailabilityScheduleSchemaTest`. A caller with no
  schedule and a schedule saved without explicit values must agree on what the
  rules are, or the slots offered on a half-configured account would differ from
  the ones its bookings are validated against.
  """
  @spec scheduling_policy_defaults() :: %{
          buffer_before_minutes: non_neg_integer(),
          buffer_after_minutes: non_neg_integer(),
          min_advance_hours: non_neg_integer(),
          advance_booking_days: pos_integer()
        }
  def scheduling_policy_defaults,
    do: %{
      buffer_before_minutes: 15,
      buffer_after_minutes: 15,
      min_advance_hours: 3,
      advance_booking_days: 90
    }

  # Ecto-ready options (for validate_number/3)

  @doc "Bounds for the buffer kept free before each booking."
  @spec buffer_before_minutes_opts() :: keyword()
  def buffer_before_minutes_opts, do: buffer_minutes_opts()

  @doc "Bounds for the buffer kept free after each booking."
  @spec buffer_after_minutes_opts() :: keyword()
  def buffer_after_minutes_opts, do: buffer_minutes_opts()

  # Both buffers share `buffer_minutes_range/0`, which the migration's check
  # constraints repeat.
  defp buffer_minutes_opts do
    range = buffer_minutes_range()
    [greater_than_or_equal_to: range.first, less_than_or_equal_to: range.last]
  end

  @spec advance_booking_days_opts() :: keyword()
  def advance_booking_days_opts do
    range = advance_booking_days_range()
    [greater_than_or_equal_to: range.first, less_than_or_equal_to: range.last]
  end

  @spec min_advance_hours_opts() :: keyword()
  def min_advance_hours_opts do
    range = min_advance_hours_range()
    [greater_than_or_equal_to: range.first, less_than_or_equal_to: range.last]
  end

  @spec duration_minutes_opts() :: keyword()
  def duration_minutes_opts do
    range = duration_minutes_range()
    [greater_than_or_equal_to: range.first, less_than_or_equal_to: range.last]
  end

  @spec max_participants_opts() :: keyword()
  def max_participants_opts do
    range = max_participants_range()
    [greater_than_or_equal_to: range.first, less_than_or_equal_to: range.last]
  end

  @spec last_spots_threshold_opts() :: keyword()
  def last_spots_threshold_opts do
    range = last_spots_threshold_range()
    [greater_than_or_equal_to: range.first, less_than_or_equal_to: range.last]
  end

  @spec guests_per_booking_opts() :: keyword()
  def guests_per_booking_opts do
    range = guests_per_booking_range()
    [greater_than_or_equal_to: range.first, less_than_or_equal_to: range.last]
  end

  @spec poll_duration_minutes_opts() :: keyword()
  def poll_duration_minutes_opts do
    range = poll_duration_minutes_range()
    [greater_than_or_equal_to: range.first, less_than_or_equal_to: range.last]
  end

  @spec approval_window_hours_opts() :: keyword()
  def approval_window_hours_opts do
    range = approval_window_hours_range()
    [greater_than_or_equal_to: range.first, less_than_or_equal_to: range.last]
  end

  @spec slot_interval_minutes_opts() :: keyword()
  def slot_interval_minutes_opts do
    range = slot_interval_minutes_range()
    [greater_than_or_equal_to: range.first, less_than_or_equal_to: range.last]
  end

  @spec booking_limit_opts() :: keyword()
  def booking_limit_opts do
    range = booking_limit_range()
    [greater_than_or_equal_to: range.first, less_than_or_equal_to: range.last]
  end

  # Field lengths

  @spec name_length_range() :: Range.t()
  def name_length_range, do: 1..100

  @doc """
  The name a person gives a Slack, Telegram, webhook, calendar or video
  integration. Names a provider supplies (a calendar collection title) are
  held only to their column's width.
  """
  @spec integration_name_length_range() :: Range.t()
  def integration_name_length_range, do: 1..100

  @spec integration_name_length_opts() :: keyword()
  def integration_name_length_opts do
    range = integration_name_length_range()
    [min: range.first, max: range.last]
  end

  @doc """
  The longest name a form may submit for an integration whose stored name is
  `stored_name` (nil on create). A name submitted unchanged is not held to a
  limit it predates, so an integration whose name is longer than the range
  can still be edited in every other field; a changed name is.
  """
  @spec integration_name_max_length(String.t() | nil, String.t() | nil) :: pos_integer()
  def integration_name_max_length(submitted, stored_name)
      when is_binary(submitted) and is_binary(stored_name) do
    limit = integration_name_length_range().last

    # Codepoints, the unit of `validate_length/3`. Counted here because modules
    # read this one at compile time, and would recompile with any it called.
    if String.trim(submitted) == stored_name,
      do: max(limit, length(String.codepoints(stored_name))),
      else: limit
  end

  def integration_name_max_length(_submitted, _stored_name),
    do: integration_name_length_range().last

  @spec url_max_length() :: pos_integer()
  def url_max_length, do: 2048

  @spec username_length_range() :: Range.t()
  def username_length_range, do: 3..30

  @spec password_length_range() :: Range.t()
  def password_length_range, do: 8..80

  @spec description_max_length() :: pos_integer()
  def description_max_length, do: 500

  @spec name_length_opts() :: keyword()
  def name_length_opts do
    range = name_length_range()
    [min: range.first, max: range.last]
  end

  @spec break_label_max_length() :: pos_integer()
  def break_label_max_length, do: 50

  @spec override_reason_max_length() :: pos_integer()
  def override_reason_max_length, do: 100

  @spec time_off_label_max_length() :: pos_integer()
  def time_off_label_max_length, do: 60

  # Booking-page introductory text. The caps are the point at which the copy
  # stops behaving on the tightest viewport the booker supports: at 80
  # characters a Rhythm heading pushes the primary action to the bottom edge of
  # an 812x375 landscape phone, so 60 keeps roughly 30px of headroom. The
  # greeting and instruction render smaller and sit above the action, so they
  # take the looser cap.

  @spec booking_heading_max_length() :: pos_integer()
  def booking_heading_max_length, do: 60

  @spec booking_welcome_line_max_length() :: pos_integer()
  def booking_welcome_line_max_length, do: 80

  # The organiser's introduction, shown by themes that present the organiser:
  # a headline that fits one line under their name on a phone, and a bio of a
  # few short paragraphs.

  @spec profile_headline_max_length() :: pos_integer()
  def profile_headline_max_length, do: 120

  @spec profile_bio_max_length() :: pos_integer()
  def profile_bio_max_length, do: 1000
end
