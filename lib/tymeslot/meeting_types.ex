defmodule Tymeslot.MeetingTypes do
  @moduledoc """
  Context for managing meeting types.
  """
  alias Tymeslot.AccountLimits.AccountTotals
  alias Tymeslot.Availability
  alias Tymeslot.BookingPage.Publication
  alias Tymeslot.Clock
  alias Tymeslot.ContentTranslations
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.MeetingPayments.BookingPayments
  alias Tymeslot.Meetings
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes.BookingCalendar
  alias Tymeslot.MeetingTypes.Defaults
  alias Tymeslot.MeetingTypes.Duplication
  alias Tymeslot.MeetingTypes.Duration
  alias Tymeslot.MeetingTypes.FixedDates
  alias Tymeslot.MeetingTypes.FormMapper
  alias Tymeslot.MeetingTypes.FormValidation
  alias Tymeslot.MeetingTypes.LocationChoices
  alias Tymeslot.MeetingTypes.LocationOption
  alias Tymeslot.MeetingTypes.LocationSelection
  alias Tymeslot.MeetingTypes.MeetingTypeQueries
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.MeetingTypes.PublicListing
  alias Tymeslot.MeetingTypes.ReminderValidation
  alias Tymeslot.MeetingTypes.Slugs
  alias Tymeslot.MeetingTypes.Telemetry
  alias Tymeslot.Repo
  alias Tymeslot.Utils.UriUtils
  alias Tymeslot.Venues

  @doc """
  The locations this meeting type offers, in the host's order.

  See `Tymeslot.MeetingTypes.LocationSelection` for what a meeting type
  with no stored list falls back to.
  """
  @spec location_options(map() | nil) :: [LocationOption.t()]
  defdelegate location_options(meeting_type), to: LocationSelection, as: :options

  @doc """
  A meeting's location as a reader sees it in the current locale: a default
  location label in their language, anything the host wrote as written; see
  `Tymeslot.MeetingTypes.LocationSelection.display_location/2`.
  """
  @spec display_location(String.t(), LocationOption.kind() | nil) :: String.t()
  @spec display_location(nil, LocationOption.kind() | nil) :: nil
  defdelegate display_location(location, kind), to: LocationSelection

  @doc """
  Whether `meeting_type` lets several people book the same slot. Anything
  that is not a stored meeting type (`nil`, a plain map) is not.
  """
  @spec group_type?(MeetingTypeSchema.t() | map() | nil) :: boolean()
  defdelegate group_type?(meeting_type), to: MeetingTypeSchema, as: :group?

  @doc """
  Resolves a booker's location choice into the meeting fields that follow
  from it, honouring only what the host's current integrations and venues
  still offer; see `Tymeslot.MeetingTypes.LocationChoices.resolve_location/2`.
  """
  @spec resolve_location(map() | nil, LocationChoices.location_choice()) ::
          LocationSelection.resolution()
  defdelegate resolve_location(meeting_type, choice), to: LocationChoices

  @doc """
  The video providers the booker can pick between, per video location; see
  `Tymeslot.MeetingTypes.LocationChoices.location_video_choices/1`.
  """
  @spec location_video_choices(map() | nil) :: %{
          String.t() => [%{id: integer(), name: String.t(), provider: String.t()}]
        }
  defdelegate location_video_choices(meeting_type), to: LocationChoices

  @doc """
  The venues the booker can pick between, per in-person location; see
  `Tymeslot.MeetingTypes.LocationChoices.location_venue_choices/1`.
  """
  @spec location_venue_choices(map() | nil, String.t() | nil) :: %{
          String.t() => [Venues.choice()]
        }
  defdelegate location_venue_choices(meeting_type, content_locale \\ nil), to: LocationChoices

  @doc """
  Gets all active meeting types for a user. A pure read: a host may have
  none (the defaults are seeded once, with the profile; see
  `seed_default_meeting_types/1`).
  """
  @spec get_active_meeting_types(integer()) :: [Ecto.Schema.t()]
  def get_active_meeting_types(user_id),
    do: MeetingTypeQueries.list_active_meeting_types(user_id)

  @doc "The host's types guests can book now: active, not archived, in the host's order."
  @spec get_bookable_meeting_types(integer()) :: [Ecto.Schema.t()]
  defdelegate get_bookable_meeting_types(user_id), to: MeetingTypeQueries

  @doc """
  The longest booking window, in days, any of the user's active meeting types
  sets for itself, or nil when every one uses its schedule's window. Callers
  that must cover every bookable date (the calendar prefetch) take the larger
  of this and the schedules' own windows.
  """
  @spec max_advance_booking_days_override(integer()) :: pos_integer() | nil
  def max_advance_booking_days_override(user_id),
    do: MeetingTypeQueries.max_advance_booking_days_override(user_id)

  @doc """
  Gets all meeting types for a user (active and inactive). A pure read, like
  `get_active_meeting_types/1`.
  """
  @spec get_all_meeting_types(integer()) :: [Ecto.Schema.t()]
  def get_all_meeting_types(user_id), do: MeetingTypeQueries.list_all_meeting_types(user_id)

  @doc """
  Gets the publicly listed meeting types for a user (active, neither private
  nor invitation-only). This feeds the public booking overview; private types
  are excluded and reachable only by their direct link, and invitation-only
  types only through a personal invitation link.

  A pure read, like the two owner-facing listings above: a host with no
  meeting types shows the booking page's empty state.

  A paused group type (`Tymeslot.MeetingTypes.GroupAccess`) is left out, as an
  inactive one is: it takes no new bookings, so the page must not offer it. So
  is a fixed-date type with nothing left to book: no session open for
  sign-up, or no offered time a booker can pick now
  (`Tymeslot.MeetingTypes.FixedDates.reject_unbookable/1`), and so is a paid
  type while its host is not accepting payments
  (`Tymeslot.MeetingTypes.PaymentAccess`), since its booking could never be
  submitted.
  """
  @spec get_public_meeting_types(integer()) :: [Ecto.Schema.t()]
  def get_public_meeting_types(user_id) do
    user_id
    |> MeetingTypeQueries.list_public_meeting_types()
    |> PublicListing.offered()
  end

  @doc """
  Gets a meeting type by ID and user ID.
  """
  @spec get_meeting_type(integer(), integer()) :: Ecto.Schema.t() | nil
  def get_meeting_type(id, user_id) do
    MeetingTypeQueries.get_meeting_type(id, user_id)
  end

  @doc """
  Returns true if the user has at least one meeting type with a price set.
  """
  @spec has_priced_meeting_types?(integer()) :: boolean()
  def has_priced_meeting_types?(user_id) do
    MeetingTypeQueries.has_priced_meeting_types?(user_id)
  end

  @doc """
  Returns true if the user has at least one active meeting type.
  """
  @spec has_active_meeting_types?(integer()) :: boolean()
  def has_active_meeting_types?(user_id) do
    MeetingTypeQueries.has_active_meeting_types?(user_id)
  end

  @doc """
  Creates a new meeting type.

  `opts` are forwarded to the changeset for payment-validation context, bar
  `:translations`: a copy carries its source's
  (`Tymeslot.MeetingTypes.Duplication.translations/1`), pruned to the copy's
  own texts and checked (`Tymeslot.ContentTranslations.put_copied/2`). The
  changeset never casts `translations`, which only
  `Tymeslot.ContentTranslations` writes.

  An owner already holding their total of unarchived meeting types is refused
  with `{:error, {:total_reached, :meeting_types}}`
  (`Tymeslot.AccountLimits.AccountTotals`).
  """
  @spec create_meeting_type(map(), keyword()) ::
          {:ok, Ecto.Schema.t()}
          | {:error, Ecto.Changeset.t() | :not_found | AccountTotals.refusal()}
  def create_meeting_type(attrs, opts \\ []), do: create(attrs, opts, :created)

  defp create(attrs, opts, action) do
    with :ok <- check_total(attrs, action),
         {:ok, meeting_type} <- do_create_meeting_type(attrs, opts) do
      # A new event is created inside the transaction that also plans its
      # session, which can still roll back: `OneOffEvents.create/1` reports it
      # once that transaction has committed. A copy stands alone.
      if action != :created or meeting_type.one_off != true,
        do: Telemetry.changed(action, meeting_type)

      {:ok, meeting_type}
    end
  end

  # Attributes without an owner are left to the changeset to refuse.
  defp check_total(%{user_id: user_id}, action) when is_integer(user_id) do
    with {:error, _refusal} = refused <- AccountTotals.check(:meeting_types, user_id) do
      Telemetry.limit_reached(action)
      refused
    end
  end

  defp check_total(_attrs, _action), do: :ok

  defp do_create_meeting_type(attrs, opts) do
    {translations, opts} = Keyword.pop(opts, :translations)

    result =
      Repo.transaction(fn ->
        changeset =
          %MeetingTypeSchema{}
          |> MeetingTypeSchema.changeset(attrs, opts)
          |> ContentTranslations.put_copied(translations)

        with {:ok, changeset} <- Slugs.claim_address(changeset),
             {:ok, promotion} <- BookingCalendar.promote(changeset),
             {:ok, meeting_type} <- MeetingTypeQueries.insert_meeting_type(changeset) do
          {meeting_type, promotion}
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    with {:ok, {meeting_type, promotion}} <- result do
      # An active type can be booked further ahead than any other of the host's,
      # past what their cached calendar events cover.
      if promotion == :promoted or meeting_type.is_active,
        do: invalidate_after_commit(meeting_type.user_id)

      Publication.maybe_publish(meeting_type.user_id)
      {:ok, meeting_type}
    end
  end

  @doc """
  Copies a meeting type under a "(copy)" name, switched off, for its owner to
  adjust (`Tymeslot.MeetingTypes.Duplication` says what a copy carries).

  The copy is a new meeting type in every respect, so it passes the same
  checks as one created from the form: a feature the owner's plan no longer
  includes, or an integration they have since disconnected, refuses it.
  """
  @spec duplicate_meeting_type(MeetingTypeSchema.t()) ::
          {:ok, MeetingTypeSchema.t()}
          | {:error, atom() | Ecto.Changeset.t() | AccountTotals.refusal()}
  def duplicate_meeting_type(%MeetingTypeSchema{user_id: user_id} = source) do
    attrs = Duplication.copy_attrs(source)

    with :ok <- FormValidation.check(user_id, attrs) do
      create(
        attrs,
        [translations: Duplication.translations(source)] ++ FormMapper.payment_opts(user_id),
        :duplicated
      )
    end
  end

  @doc """
  Updates a meeting type.

  `opts` are forwarded to the changeset for payment-validation context.
  """
  @spec update_meeting_type(Ecto.Schema.t(), map(), keyword()) ::
          {:ok, Ecto.Schema.t()} | {:error, Ecto.Changeset.t() | :not_found}
  def update_meeting_type(meeting_type, attrs, opts \\ []) do
    case Repo.transaction(fn -> do_update_meeting_type(meeting_type, attrs, opts) end) do
      {:ok, {updated, promotion}} ->
        Publication.maybe_publish(updated.user_id)
        maybe_broadcast_seat_change(meeting_type, updated)
        # Offered slots are cached per meeting type, and an edit can change which
        # availability schedule the type resolves to, so the cached answer must go.
        invalidate_after_commit(
          updated.user_id,
          calendar_touched?(meeting_type, updated, promotion)
        )

        {:ok, updated}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_update_meeting_type(meeting_type, attrs, opts) do
    changeset = MeetingTypeSchema.changeset(meeting_type, attrs, opts)

    # The address lock before the schedule lock, the order in which
    # `OneOffEvents.create/1` takes the two: the other way round, a type saved
    # while a one-off event is created could deadlock with it.
    with {:ok, changeset} <- Slugs.claim_address(changeset),
         stored = FixedDates.lock_stored(meeting_type, changeset),
         :ok <- FixedDates.check_sessions_kept(stored, changeset),
         :ok <- FixedDates.check_package_kept(stored, changeset),
         :ok <- FixedDates.check_offered_times_kept(stored, changeset),
         :ok <- FixedDates.check_series_settings(stored, changeset),
         {:ok, promotion} <- BookingCalendar.promote(changeset),
         {:ok, updated} <- MeetingTypeQueries.update_meeting_type(changeset) do
      sync_group_capacity(meeting_type, updated)
      {updated, promotion}
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # Capacity follows the type: a new seat limit above one applies to the
  # type's future group meetings, in the same transaction as the type itself.
  # A limit below the seats already taken on a meeting leaves that meeting
  # exactly full rather than over capacity, and nobody is cancelled. Solo
  # bookings are never touched, so a one-to-one booking stays private when its
  # type becomes a group type.
  # Turning group bookings off (a limit of one) leaves existing group
  # meetings' capacity alone; they keep their seats but take no new joins,
  # because joins and availability check the type as well.
  defp sync_group_capacity(%{max_participants: before}, %{max_participants: now} = updated)
       when now > 1 and before != now do
    Meetings.set_future_group_capacity(updated.id, now, Clock.utc_now())
  end

  defp sync_group_capacity(_before, _updated), do: 0

  defp maybe_broadcast_seat_change(%{max_participants: same}, %{max_participants: same}), do: :ok

  defp maybe_broadcast_seat_change(_before, updated),
    do: Meetings.broadcast_seat_change(updated.id)

  @doc """
  Switches a meeting type on or off without validating video integration. One
  already in the state asked for is returned as it is, with nothing written,
  published or reported.
  """
  @spec toggle_meeting_type_status(Ecto.Schema.t(), map()) ::
          {:ok, Ecto.Schema.t()} | {:error, Ecto.Changeset.t()}
  def toggle_meeting_type_status(%{is_active: same} = meeting_type, %{is_active: same}),
    do: {:ok, meeting_type}

  def toggle_meeting_type_status(meeting_type, attrs) do
    with {:ok, updated} <- MeetingTypeQueries.toggle_meeting_type_status(meeting_type, attrs) do
      Publication.maybe_publish(updated.user_id)
      # As on a create: a type switched on can move the fetch window.
      if updated.is_active, do: invalidate_after_commit(updated.user_id)
      report_status_change(updated)
      {:ok, updated}
    end
  end

  defp report_status_change(%{is_active: true} = updated),
    do: Telemetry.changed(:activated, updated)

  defp report_status_change(updated), do: Telemetry.changed(:deactivated, updated)

  @doc """
  Deletes a meeting type.

  A fixed-date type's upcoming dates are cancelled first, through the host's own
  cancel path, which tells everyone booked on them (`PlannedSessions.cancel/3`):
  deleted with the type, they would stay on the calendar with nothing left to
  manage them from. The dates of a package go too, whoever is booked on it.
  Should a cancellation fail, the type is kept, so the host can try again.
  `upcoming_sign_ups/1` is what the confirmation shows.
  """
  @spec delete_meeting_type(Ecto.Schema.t()) ::
          {:ok, Ecto.Schema.t()} | {:error, Ecto.Changeset.t() | term()}
  def delete_meeting_type(meeting_type) do
    with :ok <- cancel_planned_sessions(meeting_type),
         {:ok, deleted} <- Repo.transaction(fn -> do_delete_meeting_type(meeting_type) end) do
      Telemetry.changed(:deleted, deleted)
      {:ok, deleted}
    end
  end

  defp do_delete_meeting_type(meeting_type) do
    with :ok <- BookingCalendar.leave(meeting_type),
         {:ok, deleted} <- MeetingTypeQueries.delete_meeting_type(meeting_type) do
      deleted
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @doc """
  The upcoming planned dates of `meeting_type` and how many people are
  booked on them, which deleting the type cancels: `{dates, people}`.
  `{0, 0}` for a type without fixed dates.
  """
  @spec upcoming_sign_ups(map()) :: {non_neg_integer(), non_neg_integer()}
  def upcoming_sign_ups(meeting_type) do
    sessions = PlannedSessions.upcoming(meeting_type)
    {length(sessions), PlannedSessions.booker_count(meeting_type, sessions)}
  end

  @doc """
  What deleting `meeting_type` refunds of the paid seats on its upcoming
  planned dates, each in full, and a package for its dates still to come
  (`PlannedSessions.seat_refunds/1`).
  """
  @spec upcoming_seat_refunds(map()) :: BookingPayments.outstanding_refunds_summary()
  def upcoming_seat_refunds(meeting_type),
    do: meeting_type |> PlannedSessions.upcoming() |> PlannedSessions.seat_refunds()

  defp cancel_planned_sessions(meeting_type) do
    meeting_type
    |> PlannedSessions.upcoming()
    |> Enum.reduce_while(:ok, fn session, :ok ->
      case PlannedSessions.cancel(session, meeting_type.user_id, withdraw: true) do
        {:ok, _cancelled} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc """
  Sets whether a meeting type is private. A private type is excluded from the
  organiser's public booking page but stays reachable by its direct link.
  """
  @spec set_private(Ecto.Schema.t(), boolean()) ::
          {:ok, Ecto.Schema.t()} | {:error, Ecto.Changeset.t()}
  def set_private(meeting_type, is_private) when is_boolean(is_private) do
    MeetingTypeQueries.set_visibility(meeting_type, %{is_private: is_private})
  end

  @doc """
  Sets whether a meeting type is invitation-only. An invitation-only type is
  hidden from every public listing and is booked only through an invitation
  link. Only one-to-one types qualify; a group type gets an error on
  `:invitation_only`.

  Switching it off leaves the type's invitation links in place but makes them
  resolve as not found; switching it back on revives every one that was never
  used, revoked or let expire (see `Tymeslot.Invitations`).
  """
  @spec set_invitation_only(Ecto.Schema.t(), boolean()) ::
          {:ok, Ecto.Schema.t()} | {:error, Ecto.Changeset.t()}
  def set_invitation_only(meeting_type, invitation_only) when is_boolean(invitation_only) do
    MeetingTypeQueries.set_visibility(meeting_type, %{invitation_only: invitation_only})
  end

  @doc """
  Reorders meeting types for a user.
  """
  @spec reorder_meeting_types(integer(), [integer()]) :: {:ok, any()} | {:error, any()}
  def reorder_meeting_types(user_id, meeting_type_ids) when is_list(meeting_type_ids) do
    MeetingTypeQueries.reorder_meeting_types(user_id, meeting_type_ids)
  end

  @typedoc """
  The health of a meeting type's stored booking target, as of the last
  calendar list refresh.
  """
  @type target_calendar_status :: :ok | :read_only | :missing

  @doc """
  Reports whether the calendar a meeting type books into can still take a
  booking.

  A meeting type may override where its bookings land
  (`calendar_integration_id` plus `target_calendar_id`), and the override is
  chosen once and then used for every booking of that type. The provider can
  withdraw write access at any point afterwards: a shared Google calendar
  downgraded to "see all event details", a CalDAV collection made read-only,
  a calendar deleted outright. Saving the meeting type again would be
  rejected (`Tymeslot.MeetingTypes.FormValidation`), but nothing forces the
  host to save it again, so the dashboard uses this to say so unprompted.

  Returns:

    * `:ok` — the target is still writable, or there is nothing to check:
      no override, or an integration whose `calendar_list` has never been
      populated, which `FormValidation` likewise treats as unverifiable
    * `:read_only` — the calendar is still on the account but the host can no
      longer write to it
    * `:missing` — the calendar is gone from the account altogether

  The answer is only as fresh as the last calendar list refresh, so it is a
  warning for the host, never a booking-time gate: see
  `Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver`.
  """
  @spec target_calendar_status(MeetingTypeSchema.t() | map()) :: target_calendar_status()
  def target_calendar_status(%{calendar_integration: %{calendar_list: calendar_list}} = type),
    do: target_calendar_status(calendar_list, type.target_calendar_id)

  def target_calendar_status(_meeting_type), do: :ok

  @doc """
  The same check against a raw calendar list and target id, for callers
  holding the two apart from a persisted meeting type (the meeting type
  editor, whose selection changes before anything is saved).

  Ids are compared with `Tymeslot.Utils.UriUtils.uri_safe_match?/2`, as
  `FormValidation` does: CalDAV ids are URLs whose percent-encoding varies
  between listings, and `==` would report healthy calendars as `:missing`.
  """
  @spec target_calendar_status([CalendarEntry.t()] | nil, String.t() | nil) ::
          target_calendar_status()
  def target_calendar_status([_entry | _rest] = calendar_list, target_calendar_id)
      when is_binary(target_calendar_id) and target_calendar_id != "" do
    case Enum.find(calendar_list, &UriUtils.uri_safe_match?(&1.id, target_calendar_id)) do
      nil -> :missing
      %{read_only: true} -> :read_only
      _writable -> :ok
    end
  end

  def target_calendar_status(_calendar_list, _target_calendar_id), do: :ok

  # Slug resolution and custom-slug management live in the focused sibling
  # module Tymeslot.MeetingTypes.Slugs; these delegations keep the context's
  # public API stable.
  defdelegate find_by_slug(user_id, slug), to: Slugs
  defdelegate effective_slug(meeting_type), to: Slugs
  defdelegate generate_random_slug(user_id), to: Slugs
  defdelegate update_slug(meeting_type, slug), to: Slugs
  defdelegate slug_in_use?(user_id, slug), to: Slugs, as: :in_use?

  # Which meeting types offer a saved venue, asked by `Tymeslot.Venues` for
  # the Locations page, and the rewrite that takes a deleted venue off them.
  defdelegate list_using_venue(user_id, venue_id), to: MeetingTypeQueries
  defdelegate venue_usage_counts(user_id), to: MeetingTypeQueries
  defdelegate remove_venue_from_locations(user_id, venue_id), to: MeetingTypeQueries

  # Which of `user_ids` have at least one meeting type, active or not.
  defdelegate user_ids_with_meeting_type(user_ids), to: MeetingTypeQueries, as: :user_ids_with_any

  @doc """
  The owner's meeting types, by name, that deleting `venue_id` would leave
  with an in-person location listing no venue: those with a location whose
  only venue it is. Such a location then means "the address is arranged
  after booking", which the Locations page warns about before a delete.
  """
  @spec left_without_venue(integer(), integer()) :: [MeetingTypeSchema.t()]
  def left_without_venue(user_id, venue_id) do
    user_id
    |> list_using_venue(venue_id)
    |> Enum.filter(&MeetingTypeSchema.left_without_venue?(&1, venue_id))
  end

  @doc """
  Of `left_without_venue/2`, the group types. A group type's address is
  fixed in advance (`Tymeslot.MeetingTypes.GroupLocationRule`), so it can
  never be left to be arranged after booking: these keep the venue from
  being deleted until they name another one.
  """
  @spec group_types_left_without_venue(integer(), integer()) :: [MeetingTypeSchema.t()]
  def group_types_left_without_venue(user_id, venue_id) do
    user_id
    |> left_without_venue(venue_id)
    |> Enum.filter(&MeetingTypeSchema.group?/1)
  end

  # Duration parsing, normalisation, and booking-flow validation live in the
  # focused sibling module Tymeslot.MeetingTypes.Duration; these delegations
  # keep the context's public API stable.
  defdelegate normalize_duration_slug(duration), to: Duration
  defdelegate find_by_duration_string(user_id, slug), to: Duration
  defdelegate validate_duration_selection(duration, available_types), to: Duration

  @doc """
  The maximum number of reminders one meeting type may carry.

  The rule itself lives in `Tymeslot.MeetingTypes.ReminderValidation`; it is
  exposed here so callers outside the domain, the form UI in particular, offer
  exactly the number the save path enforces.
  """
  defdelegate max_reminders(), to: ReminderValidation

  # Once the write commits, never inside a caller's transaction, where a read
  # in between would cache the old answer again.
  #
  # An edit that leaves the host's calendars and the fetch window alone (a
  # name, a length, a place, a schedule) keeps the cached calendar events, so
  # only the folded ranges go. The window is the longest of the host's
  # schedules and active types' `advance_booking_days` overrides
  # (`Calendar.Events`), so a type that changes its override or its active
  # state can move it, and then the cached events no longer cover it.
  defp invalidate_after_commit(user_id, calendar_touched? \\ true)

  defp invalidate_after_commit(user_id, calendar_touched?) do
    cond do
      MeetingTypeQueries.in_transaction?() -> :ok
      calendar_touched? -> Availability.changed(user_id)
      true -> Availability.offer_changed(user_id)
    end
  end

  defp calendar_touched?(_before, _after, :promoted), do: true

  defp calendar_touched?(before, updated, _promotion) do
    Enum.any?(
      [:calendar_integration_id, :advance_booking_days, :is_active],
      &(Map.fetch!(before, &1) != Map.fetch!(updated, &1))
    )
  end

  @doc """
  Creates a meeting type from form parameters with validation.
  """
  @spec create_meeting_type_from_form(integer(), map(), map()) ::
          {:ok, Ecto.Schema.t()}
          | {:error, atom() | Ecto.Changeset.t() | AccountTotals.refusal()}
  def create_meeting_type_from_form(user_id, form_params, ui_state) do
    payment_opts = FormMapper.payment_opts(user_id)

    with {:ok, attrs} <- FormMapper.build_attrs(form_params, ui_state, payment_opts[:currency]),
         :ok <- FormValidation.check(user_id, attrs) do
      create_meeting_type(Map.put(attrs, :user_id, user_id), payment_opts)
    end
  end

  @doc """
  Updates a meeting type from form parameters with validation.
  """
  @spec update_meeting_type_from_form(Ecto.Schema.t(), map(), map()) ::
          {:ok, Ecto.Schema.t()} | {:error, atom() | Ecto.Changeset.t()}
  def update_meeting_type_from_form(meeting_type, form_params, ui_state) do
    user_id = meeting_type.user_id

    payment_opts = FormMapper.payment_opts(user_id)

    with {:ok, attrs} <-
           FormMapper.build_attrs(form_params, ui_state, payment_opts[:currency]),
         :ok <-
           FormValidation.check(user_id, attrs, meeting_type) do
      update_meeting_type(meeting_type, attrs, payment_opts)
    end
  end

  @doc """
  Updates only the given attributes of a meeting type, with the same
  preconditions a form save checks (`FormValidation`: the video
  integrations and venues a location names must be the host's own and
  active). For a caller that edits a few fields rather than the whole form,
  such as the onboarding wizard's meeting step.
  """
  @spec update_meeting_type_checked(Ecto.Schema.t(), map()) ::
          {:ok, Ecto.Schema.t()} | {:error, atom() | Ecto.Changeset.t()}
  def update_meeting_type_checked(meeting_type, attrs) do
    user_id = meeting_type.user_id

    with :ok <-
           FormValidation.check(user_id, attrs, meeting_type) do
      update_meeting_type(meeting_type, attrs, FormMapper.payment_opts(user_id))
    end
  end

  @doc """
  Seeds the default meeting type for a new user, once, as the profile is
  created; see `Tymeslot.MeetingTypes.Defaults.seed_default_meeting_types/1`.
  """
  @spec seed_default_meeting_types(integer()) :: :ok
  defdelegate seed_default_meeting_types(user_id), to: Defaults

  @doc """
  Creates the default meeting type, through the changeset, for a host whose
  types are all archived, so a first-run wizard has a type to edit without
  bringing an archived one back. Its name is the default's, numbered past
  any of the host's types already using it.
  """
  @spec create_default_meeting_type(integer()) ::
          {:ok, Ecto.Schema.t()}
          | {:error, Ecto.Changeset.t() | :not_found | AccountTotals.refusal()}
  def create_default_meeting_type(user_id) when is_integer(user_id) do
    taken = user_id |> get_all_meeting_types() |> MapSet.new(& &1.name)
    user_id |> Defaults.default_attrs(taken) |> create([], :seeded)
  end
end
