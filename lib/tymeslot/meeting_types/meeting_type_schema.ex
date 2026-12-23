defmodule Tymeslot.MeetingTypes.MeetingTypeSchema do
  @moduledoc """
  Schema for meeting types that users can configure.
  """
  use Ecto.Schema
  use Gettext, backend: TymeslotWeb.Gettext
  import Ecto.Changeset
  import Tymeslot.ChangesetValidators.BookingLimits, only: [validate_booking_limits: 2]
  import Tymeslot.ChangesetValidators.SchedulingPolicy, only: [validate_scheduling_policy: 2]

  alias Tymeslot.CustomFields.FieldDefinition
  alias Tymeslot.MeetingTypes.EmailVerificationRule
  alias Tymeslot.MeetingTypes.GroupValidation
  alias Tymeslot.MeetingTypes.Lengths
  alias Tymeslot.MeetingTypes.LocationOption
  alias Tymeslot.MeetingTypes.LocationSelection
  alias Tymeslot.MeetingTypes.MeetingTypeAttachment
  alias Tymeslot.MeetingTypes.PaymentValidation
  alias Tymeslot.MeetingTypes.RedirectUrl
  alias Tymeslot.MeetingTypes.ReminderValidation
  alias Tymeslot.MeetingTypes.SeriesSettings
  alias Tymeslot.MeetingTypes.SlugRules
  alias Tymeslot.Validation.Constraints

  @type t :: %__MODULE__{
          id: integer() | nil,
          name: String.t() | nil,
          description: String.t() | nil,
          translations: map(),
          duration_minutes: integer() | nil,
          extra_lengths_minutes: [integer()] | nil,
          slot_interval_minutes: integer() | nil,
          icon: String.t() | nil,
          is_active: boolean(),
          is_private: boolean(),
          invitation_only: boolean(),
          slug: String.t() | nil,
          show_as_free: boolean(),
          allow_video: boolean(),
          allow_guests: boolean(),
          guest_mode: :email | :number,
          sort_order: integer(),
          reminder_config: [map()],
          payment_required: boolean(),
          price_cents: integer() | nil,
          max_participants: integer(),
          fixed_dates: boolean(),
          one_off: boolean(),
          series_mode: :recurring | :flexible | :package | nil,
          series_frequency: :daily | :weekly | :monthly | nil,
          series_interval: pos_integer(),
          series_min_occurrences: pos_integer() | nil,
          series_max_occurrences: pos_integer() | nil,
          series_required: boolean(),
          show_seat_availability: boolean(),
          last_spots_threshold: pos_integer() | nil,
          max_guests_per_booking: pos_integer() | nil,
          requires_approval: boolean(),
          requires_email_verification: boolean(),
          allow_booker_changes: boolean(),
          approval_window_hours: pos_integer() | nil,
          is_archived: boolean(),
          max_bookings_per_day: pos_integer() | nil,
          max_bookings_per_week: pos_integer() | nil,
          max_bookings_per_month: pos_integer() | nil,
          buffer_before_minutes: non_neg_integer() | nil,
          buffer_after_minutes: non_neg_integer() | nil,
          min_advance_hours: non_neg_integer() | nil,
          advance_booking_days: pos_integer() | nil,
          redirect_url: String.t() | nil,
          redirect_pass_details: boolean(),
          custom_fields: [FieldDefinition.t()],
          locations: [LocationOption.t()],
          attachments: [MeetingTypeAttachment.t()],
          user_id: integer() | nil,
          video_integration_id: integer() | nil,
          calendar_integration_id: integer() | nil,
          target_calendar_id: String.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "meeting_types" do
    field(:name, :string)
    field(:description, :string)
    field(:duration_minutes, :integer)
    # Further lengths the booker may pick instead of `duration_minutes`.
    # Empty (or NULL, for rows predating the column) means the type offers
    # its one duration only. See `Tymeslot.MeetingTypes.Lengths`.
    field(:extra_lengths_minutes, {:array, :integer}, default: [])
    field(:slot_interval_minutes, :integer)
    field(:icon, :string)
    field(:is_active, :boolean, default: true)
    field(:is_private, :boolean, default: false)
    # Bookable only through a single-use invitation link (`Tymeslot.Invitations`).
    field(:invitation_only, :boolean, default: false)
    field(:slug, :string)
    field(:show_as_free, :boolean, default: false)
    field(:allow_video, :boolean, default: false)
    field(:allow_guests, :boolean, default: false)
    # How a type that takes guests asks for them. See `Tymeslot.Bookings.BookerGuests`.
    field(:guest_mode, Ecto.Enum, values: [:email, :number], default: :email)
    field(:sort_order, :integer, default: 0)
    field(:target_calendar_id, :string)
    field(:reminder_config, {:array, :map}, default: nil)
    field(:payment_required, :boolean, default: false)
    field(:price_cents, :integer)
    field(:max_participants, :integer, default: 1)
    # See `Tymeslot.MeetingTypes.FixedDates` and `Tymeslot.MeetingTypes.OneOffEvents`.
    field(:fixed_dates, :boolean, default: false)
    field(:one_off, :boolean, default: false)
    # See `Tymeslot.MeetingTypes.SeriesSettings`; nil mode is no series.
    field(:series_mode, Ecto.Enum, values: [:recurring, :flexible, :package])
    field(:series_frequency, Ecto.Enum, values: [:daily, :weekly, :monthly])
    field(:series_interval, :integer, default: 1)
    field(:series_min_occurrences, :integer)
    field(:series_max_occurrences, :integer)
    field(:series_required, :boolean, default: true)
    # A package's number of dates, for the pages that list the type; nil until
    # `Tymeslot.Meetings.PackageDates.put_counts/1` has read them.
    field(:package_dates_count, :integer, virtual: true)
    # The lengths of the dates a fixed-date group type still offers one by one;
    # nil until `Tymeslot.Meetings.PlannedSessions.put_lengths/1` has read them.
    field(:planned_lengths, {:array, :integer}, virtual: true)
    field(:show_seat_availability, :boolean, default: true)
    field(:last_spots_threshold, :integer)
    # Guests one booking may bring; nil is the public page's default (`Guests.limit_for/1`).
    field(:max_guests_per_booking, :integer)

    # Bookings on this meeting type are held until the host approves them,
    # rather than confirmed on submission. `approval_window_hours` nil means
    # "use `Constraints.default_approval_window_hours/0`", the same way a nil
    # `availability_schedule_id` means "use the profile default".
    field(:requires_approval, :boolean, default: false)
    field(:requires_email_verification, :boolean, default: false)
    # Whether the booker may cancel and reschedule from their emails and the
    # public pages (`Tymeslot.MeetingTypes.BookerChanges`).
    field(:allow_booker_changes, :boolean, default: true)
    field(:approval_window_hours, :integer)
    field(:is_archived, :boolean, default: false)
    field(:max_bookings_per_day, :integer)
    field(:max_bookings_per_week, :integer)
    field(:max_bookings_per_month, :integer)

    # Overrides of the scheduling rules the availability schedule sets. Nil
    # means "use the schedule's value" (`Schedules.config/2` resolves them), so
    # one schedule can serve meeting types with different buffers or notice.
    field(:buffer_before_minutes, :integer)
    field(:buffer_after_minutes, :integer)
    field(:min_advance_hours, :integer)
    field(:advance_booking_days, :integer)

    # After-booking redirect: `Tymeslot.MeetingTypes.RedirectUrl`, `Bookings.RedirectParams`.
    field(:redirect_url, :string)
    field(:redirect_pass_details, :boolean, default: false)

    belongs_to(:user, Tymeslot.Auth.UserSchema)
    belongs_to(:video_integration, Tymeslot.Integrations.Video.VideoIntegrationSchema)
    belongs_to(:calendar_integration, Tymeslot.Integrations.Calendar.CalendarIntegrationSchema)

    belongs_to(
      :availability_schedule,
      Tymeslot.Availability.AvailabilityScheduleSchema
    )

    embeds_many(:custom_fields, FieldDefinition, on_replace: :delete)
    embeds_many(:attachments, MeetingTypeAttachment, on_replace: :delete)

    # Where this meeting type can be held. One entry states the location;
    # two or more make the booker choose. `allow_video` and
    # `video_integration_id` above are kept as a projection of this list
    # (see `project_video_fields/1`), so the many readers that only ask
    # "does this type do video, and on which integration" keep working.
    embeds_many(:locations, LocationOption, on_replace: :delete)

    # Translations of the name, description, questions and locations, keyed
    # by path (`Tymeslot.ContentTranslations`): the embeds carry none of their
    # own. No changeset here casts it, so the form, its autosave and the
    # question and location editors can never wipe it.
    field(:translations, :map, default: %{})

    timestamps(type: :utc_datetime)
  end

  @valid_icons [
    "none",
    "hero-bolt",
    "hero-chat-bubble-left-right",
    "hero-hand-raised",
    "hero-chart-bar",
    "hero-flag",
    "hero-clock",
    "hero-phone",
    "hero-light-bulb",
    "hero-wrench-screwdriver",
    "hero-book-open",
    "hero-rocket-launch",
    "hero-beaker",
    "hero-building-office-2",
    "hero-map-pin",
    "hero-video-camera",
    "hero-globe-alt"
  ]

  # A custom booking slug: lowercase letters, digits and single hyphens.
  @slug_format ~r/^[a-z0-9]+(?:-[a-z0-9]+)*$/

  @doc """
  Changeset for creating/updating meeting types.

  Payment-related validation is performed when `payment_required` is true.
  Because the host's payment context lives in a separate domain, callers
  pass it in via `opts`:

    * `:host_charges_enabled` (default `false`) — whether the host's Stripe
      Connect account can accept charges.
    * `:price_settable` (default `false`) — whether the host may set or
      change a price (`Tymeslot.MeetingPayments.price_settable?/1`). Without
      it, turning payment on or changing a price is refused; turning payment
      off is not.
    * `:currency` (default `"usd"`) — the host's pricing currency, used only
      to format the minimum-charge error message in major units.
    * `:currency_minimum_cents` (default `50`) — minimum charge amount in
      cents for the host's currency. Callers should retrieve this via
      `Tymeslot.MeetingPayments.currency_minimum_cents/1`.
  """
  @spec changeset(Ecto.Schema.t(), map(), keyword()) :: Ecto.Changeset.t()
  def changeset(meeting_type, attrs, opts \\ []) do
    meeting_type
    |> cast(attrs, [
      :name,
      :description,
      :duration_minutes,
      :extra_lengths_minutes,
      :slot_interval_minutes,
      :icon,
      :is_active,
      :is_private,
      :invitation_only,
      :slug,
      :show_as_free,
      :allow_video,
      :allow_guests,
      :guest_mode,
      :sort_order,
      :user_id,
      :video_integration_id,
      :calendar_integration_id,
      :availability_schedule_id,
      :target_calendar_id,
      :reminder_config,
      :payment_required,
      :price_cents,
      :max_participants,
      :fixed_dates,
      :one_off,
      :series_mode,
      :series_frequency,
      :series_interval,
      :series_min_occurrences,
      :series_max_occurrences,
      :series_required,
      :show_seat_availability,
      :last_spots_threshold,
      :max_guests_per_booking,
      :requires_approval,
      :requires_email_verification,
      :allow_booker_changes,
      :approval_window_hours,
      :is_archived,
      :max_bookings_per_day,
      :max_bookings_per_week,
      :max_bookings_per_month,
      :buffer_before_minutes,
      :buffer_after_minutes,
      :min_advance_hours,
      :advance_booking_days,
      :redirect_url,
      :redirect_pass_details
    ])
    |> cast_embed(:custom_fields, with: &FieldDefinition.changeset/2)
    |> cast_embed(:attachments, with: &MeetingTypeAttachment.changeset/2)
    |> cast_embed(:locations, with: &location_changeset/2)
    |> validate_locations()
    |> project_video_fields()
    |> validate_required([:name, :duration_minutes, :user_id, :guest_mode])
    |> validate_length(:name, Constraints.name_length_opts())
    |> validate_length(:description, max: Constraints.description_max_length())
    |> validate_numbers()
    |> validate_booking_limits(:meeting_types)
    |> validate_scheduling_policy(:meeting_types)
    |> validate_inclusion(:icon, @valid_icons,
      message: dgettext_noop("errors", "must be one of the available icons")
    )
    |> normalize_slug()
    |> put_slug_for_unspellable_name()
    |> validate_slug()
    |> validate_derived_slug()
    |> validate_video_integration()
    |> validate_calendar_destination()
    |> ReminderValidation.validate_changeset()
    |> PaymentValidation.validate_changeset(opts)
    |> EmailVerificationRule.validate_changeset()
    |> GroupValidation.validate_changeset()
    |> SeriesSettings.validate_changeset()
    |> RedirectUrl.validate_changeset()
    |> check_constraint(:series_mode, name: :meeting_types_series_check)
    |> check_constraint(:guest_mode, name: :meeting_types_guest_mode_known)
    |> unique_constraint([:user_id, :name],
      error_key: :name,
      message: dgettext_noop("errors", "You already have a meeting type with this name")
    )
    |> unique_constraint([:user_id, :slug],
      name: :meeting_types_user_id_slug_index,
      message: dgettext_noop("errors", "is already taken")
    )
    |> foreign_key_constraint(:user_id)
    |> foreign_key_constraint(:video_integration_id)
    |> foreign_key_constraint(:calendar_integration_id)
    |> foreign_key_constraint(:availability_schedule_id)
  end

  defp validate_numbers(changeset) do
    changeset
    |> validate_number(:duration_minutes, Constraints.duration_minutes_opts())
    |> validate_duration_step()
    |> Lengths.validate_changeset()
    |> validate_number(:slot_interval_minutes, Constraints.slot_interval_minutes_opts())
    |> validate_number(:sort_order, greater_than_or_equal_to: 0)
    |> validate_number(:max_participants, Constraints.max_participants_opts())
    |> validate_number(:last_spots_threshold, Constraints.last_spots_threshold_opts())
    |> validate_number(:max_guests_per_booking, Constraints.guests_per_booking_opts())
    |> validate_number(:approval_window_hours, Constraints.approval_window_hours_opts())
  end

  @doc """
  A changeset taking `venue_id` off every in-person location that lists it,
  for a venue being deleted. The remaining venues keep their order, and
  every other location, and every other field of the rewritten ones, is
  kept exactly as stored. The meeting type's own validation does not run:
  nothing else it checks changes, and a location listing no venue is valid
  for a one-to-one type.

  A group type is the exception: its address is fixed in advance
  (`Tymeslot.MeetingTypes.GroupLocationRule`), so a location whose only
  venue this is would be left invalid, and the changeset carries an error
  on `:locations` instead. Only the violation this rewrite would create is
  checked, so a venue can still be taken off a group type that lists it
  among several.
  """
  @spec without_venue_changeset(t(), integer()) :: Ecto.Changeset.t()
  def without_venue_changeset(%__MODULE__{locations: locations} = meeting_type, venue_id)
      when is_integer(venue_id) do
    locations =
      Enum.map(locations, fn
        %LocationOption{kind: :in_person, venue_ids: ids} = location ->
          %{location | venue_ids: Enum.reject(ids, &(&1 == venue_id))}

        location ->
          location
      end)

    changeset = meeting_type |> change() |> put_embed(:locations, locations)

    if group?(meeting_type) and left_without_venue?(meeting_type, venue_id),
      do: add_error(changeset, :locations, GroupValidation.venue_required_message()),
      else: changeset
  end

  @doc """
  Whether taking `venue_id` off the meeting type's locations would leave one
  of them in person with no venue: a location whose only venue it is.
  """
  @spec left_without_venue?(t(), integer()) :: boolean()
  def left_without_venue?(%__MODULE__{locations: locations}, venue_id) do
    Enum.any?(locations, fn
      %LocationOption{kind: :in_person, venue_ids: [^venue_id]} -> true
      _location -> false
    end)
  end

  @doc """
  Simple changeset for toggling active status.
  Only validates the is_active field without checking video integration requirements.
  """
  @spec toggle_active_changeset(Ecto.Schema.t(), map()) :: Ecto.Changeset.t()
  def toggle_active_changeset(meeting_type, attrs) do
    cast(meeting_type, attrs, [:is_active])
  end

  @doc """
  Focused changeset for changing a meeting type's visibility (`is_private`
  and `invitation_only`), without re-validating unrelated fields (e.g. video
  integration). An invitation-only type must stay one-to-one and cannot be a
  series; those are the rules checked here.
  """
  @spec visibility_changeset(Ecto.Schema.t(), map()) :: Ecto.Changeset.t()
  def visibility_changeset(meeting_type, attrs) do
    meeting_type
    |> cast(attrs, [:is_private, :invitation_only])
    |> GroupValidation.validate_invitation_only_not_group()
    |> SeriesSettings.validate_conflicts()
  end

  @doc """
  Focused changeset for setting/clearing the custom booking slug, without
  re-validating unrelated fields. Applies the same normalisation, format rules
  and uniqueness constraint as the full changeset.
  """
  @spec slug_changeset(Ecto.Schema.t(), map()) :: Ecto.Changeset.t()
  def slug_changeset(meeting_type, attrs) do
    meeting_type
    |> cast(attrs, [:slug])
    |> normalize_slug()
    |> put_slug_for_unspellable_name()
    |> validate_slug()
    |> validate_derived_slug()
    |> unique_constraint([:user_id, :slug],
      name: :meeting_types_user_id_slug_index,
      message: dgettext_noop("errors", "is already taken")
    )
  end

  # An empty/blank custom slug means "derive the slug from the name", stored as
  # NULL. Otherwise trim and downcase so the stored slug is URL-canonical.
  defp normalize_slug(changeset) do
    update_change(changeset, :slug, fn
      nil ->
        nil

      slug when is_binary(slug) ->
        case slug |> String.trim() |> String.downcase() do
          "" -> nil
          normalized -> normalized
        end
    end)
  end

  # Without a custom slug a type's address comes from its name; one whose name
  # gives none (emoji only) gets a random slug instead, on any save, so no
  # type is ever stored without an address.
  defp put_slug_for_unspellable_name(changeset) do
    name = get_field(changeset, :name)

    with true <- get_field(changeset, :slug) in [nil, ""] and is_binary(name),
         slug when is_binary(slug) <- SlugRules.slug_for_unspellable(name) do
      put_change(changeset, :slug, slug)
    else
      _addressed -> changeset
    end
  end

  # Only on a changed duration, so a type saved before the rule keeps saving.
  defp validate_duration_step(changeset) do
    step = Constraints.duration_step_minutes()
    message = {dgettext_noop("errors", "must be a multiple of %{step} minutes"), step: step}

    validate_change(changeset, :duration_minutes, fn :duration_minutes, minutes ->
      if is_integer(minutes) and rem(minutes, step) != 0,
        do: [duration_minutes: message],
        else: []
    end)
  end

  # Only a newly supplied (non-nil) slug needs format checking — clearing it to
  # NULL or leaving it untouched is always valid.
  defp validate_slug(changeset) do
    case get_change(changeset, :slug) do
      nil ->
        changeset

      slug ->
        cond do
          String.length(slug) > SlugRules.max_length() ->
            add_error(changeset, :slug, dgettext_noop("errors", "is too long"))

          SlugRules.reserved?(slug) ->
            add_error(changeset, :slug, "is reserved")

          not Regex.match?(@slug_format, slug) ->
            add_error(
              changeset,
              :slug,
              dgettext_noop("errors", "may only contain lowercase letters, numbers and hyphens")
            )

          true ->
            changeset
        end
    end
  end

  # Without a custom slug, a type's address comes from its name
  # (`SlugRules.effective/1`), so a name such as "Thank you" would give it an
  # address a fixed route shadows. Checked only when the name or the slug
  # changes, so a type saved before the rule keeps saving its other settings.
  # The error goes on the field the organiser changed: the name, or else the
  # slug they cleared.
  defp validate_derived_slug(changeset) do
    name = get_field(changeset, :name)
    name_changed? = changed?(changeset, :name)

    if get_field(changeset, :slug) == nil and is_binary(name) and
         (name_changed? or changed?(changeset, :slug)) and
         SlugRules.reserved?(SlugRules.from_name(name)) do
      add_error(
        changeset,
        if(name_changed?, do: :name, else: :slug),
        dgettext_noop(
          "errors",
          "would give a reserved booking link; choose another name or set a custom link"
        ),
        validation: :reserved
      )
    else
      changeset
    end
  end

  # A location's label is stored with any localised default put back into
  # English (`LocationSelection.stored_label/2`), so a label the editor showed
  # in the host's language and posted back untouched is not saved as theirs.
  defp location_changeset(option, attrs) do
    changeset = LocationOption.changeset(option, attrs)
    label = get_field(changeset, :label)

    case LocationSelection.stored_label(get_field(changeset, :kind), label) do
      ^label -> changeset
      stored -> put_change(changeset, :label, stored)
    end
  end

  # A meeting type has to be held somewhere. Only checked when the caller
  # actually supplied a list: a changeset that never casts `locations`
  # (toggling `is_active`, renaming, the attachment paths) must not fail on a
  # list it was not asked to touch.
  #
  # The presence of the key is read from `params` rather than from `changes`,
  # because casting an empty list over an already-empty embed produces no
  # change at all, and "the caller sent nothing" and "the caller sent
  # nothing *left*" are exactly the two cases that have to be told apart.
  defp validate_locations(changeset) do
    supplied? = Map.has_key?(changeset.params || %{}, "locations")

    if supplied? and get_field(changeset, :locations) == [] do
      add_error(
        changeset,
        :locations,
        dgettext_noop("errors", "must include at least one location")
      )
    else
      changeset
    end
  end

  # `allow_video` / `video_integration_id` are derived, never independently
  # authored: they answer "can this type produce a video room, and on which
  # integration" for every caller that predates the list. The first video
  # option wins, and within it the first provider, matching the room a
  # booker who changes nothing would get.
  #
  # Only applied when `locations` is part of the changeset, so a changeset
  # that does not touch the list leaves the pair exactly as it found it.
  defp project_video_fields(%{changes: %{locations: _locations}} = changeset) do
    changeset
    |> get_field(:locations)
    |> Enum.find(&(&1.kind == :video))
    |> apply_video_projection(changeset)
  end

  defp project_video_fields(changeset), do: changeset

  defp apply_video_projection(%LocationOption{video_integration_ids: [id | _rest]}, changeset) do
    changeset
    |> put_change(:allow_video, true)
    |> put_change(:video_integration_id, id)
  end

  defp apply_video_projection(nil, changeset) do
    changeset
    |> put_change(:allow_video, false)
    |> put_change(:video_integration_id, nil)
  end

  # Validate that video integration is set when allow_video is true
  defp validate_video_integration(changeset) do
    allow_video = get_field(changeset, :allow_video)
    video_integration_id = get_field(changeset, :video_integration_id)

    if allow_video && is_nil(video_integration_id) do
      add_error(
        changeset,
        :video_integration_id,
        dgettext_noop("errors", "is required when video meetings are enabled")
      )
    else
      changeset
    end
  end

  # Validate that target calendar is set when calendar integration is chosen
  defp validate_calendar_destination(changeset) do
    integration_id = get_field(changeset, :calendar_integration_id)
    target_id = get_field(changeset, :target_calendar_id)

    case {integration_id, target_id} do
      {id, nil} when is_integer(id) ->
        add_error(
          changeset,
          :target_calendar_id,
          dgettext_noop("errors", "is required when a calendar integration is selected")
        )

      {nil, tid} when is_binary(tid) ->
        add_error(
          changeset,
          :calendar_integration_id,
          dgettext_noop("errors", "is required when a target calendar is selected")
        )

      _other ->
        changeset
    end
  end

  @doc """
  True when the meeting type accepts more than one participant per slot.

  Anything that is not a stored meeting type (`nil` before one is resolved,
  or a plain map a demo provider may describe one by) is not a group
  type: group bookings need the seat machinery behind a stored type.
  """
  @spec group?(t() | map() | nil) :: boolean()
  def group?(%__MODULE__{max_participants: max}) when is_integer(max) and max > 1, do: true
  def group?(_not_a_group_type), do: false

  @doc """
  Returns the list of valid icons for meeting types.
  """
  @spec valid_icons() :: [String.t()]
  def valid_icons, do: @valid_icons
end
