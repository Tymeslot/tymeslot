defmodule Tymeslot.MeetingTypes.FormValidation do
  @moduledoc """
  Preconditions on a form-driven meeting-type write.

  Two different questions, both of which must be answered server-side because
  the form can be forged:

    * **May this host make this change?** Custom questions, group bookings,
      series, the redirect after booking and paid meeting types sit behind
      feature flags. Core's default checker allows everything,
      so self-hosters are unaffected; the managed overlay narrows them.

    * **Do the referenced records exist, still work, and belong to this host?**
      A video or calendar integration id can be stale by the time it is
      submitted: the integration may have been deleted, deactivated, or had the
      chosen calendar turn read-only since the picker rendered. An availability
      schedule id additionally has to be *owned*, because the referenced
      schedule goes on to drive what the public booking page offers. Every
      provider of every video location is checked, not just the one the
      schema projects onto `video_integration_id`: a meeting type may offer
      several, and an unchecked one would book rooms on someone else's
      account. Every venue an in-person location lists must be the host's
      own for the same reason: a foreign one would put someone else's
      address on this host's bookings.

  The gates deliberately restrict only the *permissive* direction. Turning
  payment off, saving no questions, or lowering (or keeping) a group type's
  participant limit is always allowed, so a host who has downgraded can
  still edit their way back into compliance rather than being locked out of
  their own meeting types.
  """

  alias Tymeslot.Availability.Schedules
  alias Tymeslot.Features
  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Video
  alias Tymeslot.MeetingTypes.LocationKind
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.MeetingTypes.RedirectAccess
  alias Tymeslot.MeetingTypes.RedirectUrl
  alias Tymeslot.MeetingTypes.SeriesAccess
  alias Tymeslot.Profiles
  alias Tymeslot.Utils.UriUtils
  alias Tymeslot.Venues

  @typedoc "Why a write was refused."
  @type error ::
          :video_integration_required
          | :invalid_video_integration
          | :invalid_location
          | :invalid_venue
          | :calendar_integration_required
          | :calendar_integration_invalid
          | :target_calendar_required
          | :target_calendar_invalid
          | :no_writable_calendars
          | :invalid_availability_schedule
          | :custom_questions_not_allowed
          | :group_bookings_not_allowed
          | :recurring_bookings_not_allowed
          | :booking_redirect_not_allowed
          | :meeting_payments_not_allowed
          | :meeting_payments_disabled
          | atom()

  @doc """
  Runs every precondition against the attributes about to be written.

  `current` is the meeting type as stored before this write, `nil` when
  creating: a gated feature it already uses may be kept without access, so
  only a write that turns one on, or extends it, needs the access.
  """
  @spec check(integer(), map(), MeetingTypeSchema.t() | nil) :: :ok | {:error, error()}
  def check(user_id, attrs, current \\ nil) do
    current = current || %MeetingTypeSchema{}

    with :ok <- gate_custom_fields(user_id, attrs),
         :ok <- gate_group_bookings(user_id, attrs, current.max_participants || 1),
         :ok <- gate_series(user_id, attrs, current.series_mode),
         :ok <- gate_redirect(user_id, attrs, current),
         :ok <- gate_payment(user_id, attrs),
         :ok <- validate_availability_schedule(attrs, user_id),
         :ok <- validate_video_integration(attrs, user_id),
         :ok <- validate_locations(attrs, user_id) do
      validate_calendar_integration(attrs, user_id)
    end
  end

  # Each video location must name at least one integration, and every one it
  # names must be this host's and active; every venue an in-person location
  # lists must be this host's own. The list arrives as raw form input, so it
  # can be either a list (the auto-save path, which builds params from socket
  # assigns) or the index-keyed map Plug parses `locations[0][kind]` into; the
  # values are likewise string- or atom-keyed. Both shapes are normalised
  # before the lookup, because a shape this function fails to recognise would
  # silently skip the check rather than fail it.
  defp validate_locations(%{locations: locations}, user_id) do
    locations = location_list(locations)

    with :ok <- validate_video_locations(locations, user_id) do
      validate_venues(locations, user_id)
    end
  end

  defp validate_locations(_attrs, _user_id), do: :ok

  defp validate_video_locations(locations, user_id) do
    locations
    |> Enum.filter(&(kind(&1) == {:ok, :video}))
    |> Enum.flat_map(&video_integration_ids/1)
    |> Enum.reduce_while(:ok, fn id, :ok ->
      case video_integration_active?(id, user_id) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  # An in-person location listing no venue is valid: it is the "address
  # arranged after booking" location. Any id it does list has to be owned;
  # `Venues.owns_all?/2` parses the ids itself and refuses one that is not a
  # valid id.
  defp validate_venues(locations, user_id) do
    ids =
      locations
      |> Enum.filter(&(kind(&1) == {:ok, :in_person}))
      |> Enum.flat_map(&(&1 |> location_field("venue_ids") |> List.wrap()))
      |> Enum.reject(&(&1 in [nil, ""]))

    if Venues.owns_all?(user_id, ids), do: :ok, else: {:error, :invalid_venue}
  end

  defp location_list(locations) when is_list(locations), do: locations

  # Plug turns `locations[0][kind]` into `%{"0" => %{"kind" => …}}`. The keys
  # are the submitted indices, so ordering by them keeps the list in the
  # order the form rendered it.
  defp location_list(locations) when is_map(locations) do
    locations
    |> Enum.sort_by(fn {index, _location} -> index end)
    |> Enum.map(fn {_index, location} -> location end)
  end

  defp location_list(_locations), do: []

  # A video location naming no integration becomes a single `nil`, which
  # `video_integration_active?/2` refuses, so an empty list cannot pass for
  # "nothing to check".
  defp video_integration_ids(location) do
    case location |> location_field("video_integration_ids") |> List.wrap() do
      [] -> [nil]
      ids -> ids
    end
  end

  # The kind is a string in posted params and an atom in params built from a
  # stored option, so both are read.
  defp kind(location), do: location |> location_field("kind") |> LocationKind.parse()

  defp location_field(location, key) when is_map(location) do
    Map.get(location, key) || Map.get(location, String.to_existing_atom(key))
  end

  defp location_field(_location, _key), do: nil

  defp video_integration_active?(id, user_id) do
    case integration_id(id) do
      :invalid ->
        {:error, :invalid_location}

      parsed ->
        case Video.fetch_integration_for_user(parsed, user_id) do
          {:ok, %{is_active: true}} -> :ok
          _other -> {:error, :invalid_video_integration}
        end
    end
  end

  defp integration_id(id) when is_integer(id) and id > 0, do: id

  defp integration_id(id) when is_binary(id) do
    case Integer.parse(String.trim(id)) do
      {parsed, ""} when parsed > 0 -> parsed
      _other -> :invalid
    end
  end

  defp integration_id(_id), do: :invalid

  # The picker only ever lists this profile's own schedules, but the form posts
  # a bare id and can be forged, and a foreign id would otherwise be accepted:
  # the schema's `foreign_key_constraint` proves the row exists, not who owns
  # it. `Schedules.resolve_for_meeting_type/1` looks the id up unscoped at
  # booking time, so an unowned id would silently drive this meeting type's
  # public availability from someone else's hours.
  # Both write paths reach here with the id as a string, so it is normalised
  # rather than matched on shape. A blank one means "follow the profile's
  # default" and needs no check.
  defp validate_availability_schedule(attrs, user_id) do
    case schedule_id(Map.get(attrs, :availability_schedule_id)) do
      :none -> :ok
      :invalid -> {:error, :invalid_availability_schedule}
      id -> schedule_owned?(id, user_id)
    end
  end

  defp schedule_id(nil), do: :none
  defp schedule_id(id) when is_integer(id) and id > 0, do: id

  defp schedule_id(id) when is_binary(id) do
    case Integer.parse(String.trim(id)) do
      {parsed, ""} when parsed > 0 -> parsed
      _other -> if String.trim(id) == "", do: :none, else: :invalid
    end
  end

  defp schedule_id(_other), do: :invalid

  defp schedule_owned?(id, user_id) do
    with %{id: profile_id} <- Profiles.get_profile(user_id),
         %{} <- Schedules.get_for_profile(id, profile_id) do
      :ok
    else
      _not_owned -> {:error, :invalid_availability_schedule}
    end
  end

  # Only writes that would add or modify a non-empty question list are gated —
  # an absent or empty list (the no-questions path) is always allowed.
  defp gate_custom_fields(user_id, attrs) do
    case Map.get(attrs, :custom_fields) do
      nil ->
        :ok

      fields when fields == [] or fields == %{} ->
        :ok

      _non_empty ->
        user_id
        |> Features.check_access(:custom_questions_allowed)
        |> name_plan_refusal(:custom_questions_not_allowed)
    end
  end

  # Enabling group bookings, or raising a group type's limit, needs access;
  # keeping or lowering it never does, so a host who lost access can go on
  # saving an existing group type, or turn it back into a one-to-one type.
  # A plan refusal is reported as its own reason, so the form can say which
  # feature it was about; a checker failure keeps its own reason too, since
  # it means "try again" rather than "upgrade".
  defp gate_group_bookings(user_id, %{max_participants: max}, current)
       when is_integer(max) and max > 1 and max > current do
    case Features.check_access(user_id, :group_bookings_allowed) do
      :ok -> :ok
      {:error, :feature_access_checker_failed} = error -> error
      {:error, _denied} -> {:error, :group_bookings_not_allowed}
    end
  end

  defp gate_group_bookings(_user_id, _attrs, _current), do: :ok

  # Switching a series on needs access; changing the settings of a series that
  # is already on, or switching it off, never does, so a host who lost access
  # keeps what they set up. A package is a way to book a group type's dates,
  # which group bookings already gates, so it never needs this access, and
  # turning one into a recurring or flexible series is switching a series on.
  defp gate_series(user_id, %{series_mode: mode}, current)
       when mode not in [nil, :package] and current in [nil, :package] do
    case Features.check_access(user_id, SeriesAccess.feature()) do
      :ok -> :ok
      {:error, :feature_access_checker_failed} = error -> error
      {:error, _denied} -> {:error, :recurring_bookings_not_allowed}
    end
  end

  defp gate_series(_user_id, _attrs, _current), do: :ok

  # Setting or changing the redirect address, or starting to pass the
  # booking's details on, needs access; keeping what is stored, clearing the
  # address or passing less never does, as for a series.
  defp gate_redirect(user_id, attrs, current) do
    if new_redirect_url?(attrs, current) or starts_passing_details?(attrs, current) do
      case Features.check_access(user_id, RedirectAccess.feature()) do
        :ok -> :ok
        {:error, :feature_access_checker_failed} = error -> error
        {:error, _denied} -> {:error, :booking_redirect_not_allowed}
      end
    else
      :ok
    end
  end

  # The address arrives as typed, so it is compared in its stored form.
  defp new_redirect_url?(%{redirect_url: url}, current) when is_binary(url),
    do: RedirectUrl.check(url) not in [{:ok, nil}, {:ok, current.redirect_url}]

  defp new_redirect_url?(_attrs, _current), do: false

  defp starts_passing_details?(%{redirect_pass_details: true}, current),
    do: current.redirect_pass_details != true

  defp starts_passing_details?(_attrs, _current), do: false

  # Mirrors `Features.meeting_payments_allowed?/1`'s yes/no decision
  # (`:stripe_required` counts as allowed: the host has the plan but no
  # charges-enabled Connect account yet, and the schema changeset, driven by
  # `FormMapper.payment_opts/1`'s `price_settable`, is the authority on
  # whether a price may actually be persisted), but
  # checks access only once so the denied reason it returns to the caller
  # (rendered into a specific message) reflects the same read. Payments
  # switched off for the whole deployment get a reason of their own, so the
  # form can say so rather than suggest an upgrade.
  defp gate_payment(user_id, %{payment_required: true}) do
    case Features.check_access(user_id, :meeting_payments) do
      {:error, :stripe_required} -> :ok
      {:error, :feature_disabled} -> {:error, :meeting_payments_disabled}
      result -> name_plan_refusal(result, :meeting_payments_not_allowed)
    end
  end

  defp gate_payment(_user_id, _attrs), do: :ok

  # A plan refusal is reported as the feature it was about, so the form can
  # say which one the plan leaves out. Any other refusal keeps its own
  # reason: the feature switched off for everyone, or a check that could not
  # be made, is not something an upgrade changes.
  defp name_plan_refusal({:error, :insufficient_plan}, feature_refusal),
    do: {:error, feature_refusal}

  defp name_plan_refusal(result, _feature_refusal), do: result

  defp validate_video_integration(%{allow_video: true, video_integration_id: nil}, _user_id) do
    {:error, :video_integration_required}
  end

  defp validate_video_integration(%{allow_video: true, video_integration_id: ""}, _user_id),
    do: {:error, :video_integration_required}

  defp validate_video_integration(%{allow_video: true, video_integration_id: id}, user_id)
       when is_integer(id) do
    case Video.fetch_integration_for_user(id, user_id) do
      {:ok, %{is_active: true}} -> :ok
      {:ok, _integration} -> {:error, :invalid_video_integration}
      {:error, :not_found} -> {:error, :invalid_video_integration}
    end
  end

  defp validate_video_integration(_attrs, _user_id), do: :ok

  defp validate_calendar_integration(
         %{calendar_integration_id: nil, target_calendar_id: nil},
         _user_id
       ),
       do: :ok

  defp validate_calendar_integration(
         %{calendar_integration_id: "", target_calendar_id: nil},
         _user_id
       ),
       do: :ok

  defp validate_calendar_integration(%{calendar_integration_id: nil}, _user_id),
    do: {:error, :calendar_integration_required}

  defp validate_calendar_integration(
         %{calendar_integration_id: "", target_calendar_id: _target},
         _user_id
       ),
       do: {:error, :calendar_integration_required}

  defp validate_calendar_integration(
         %{calendar_integration_id: id, target_calendar_id: target_calendar_id},
         user_id
       )
       when is_integer(id) do
    with {:ok, integration} <- Management.fetch_integration_for_user(id, user_id),
         :ok <- validate_target_calendar(target_calendar_id, integration) do
      :ok
    else
      {:error, :not_found} -> {:error, :calendar_integration_invalid}
      {:error, _reason} = error -> error
    end
  end

  defp validate_calendar_integration(%{calendar_integration_id: id}, _user_id)
       when is_binary(id) and id != "" do
    {:error, :calendar_integration_invalid}
  end

  defp validate_calendar_integration(_other_attrs, _user_id), do: :ok

  defp validate_target_calendar(nil, integration), do: target_calendar_missing_error(integration)

  defp validate_target_calendar("", integration), do: target_calendar_missing_error(integration)

  defp validate_target_calendar(target_calendar_id, integration) do
    calendar_list = integration.calendar_list

    if calendar_list == [] do
      :ok
    else
      # Only writable calendars are valid save targets — the same set the
      # picker offers (`Tymeslot.Integrations.Calendar.writable_calendars/1`).
      # A deselected or read-only id must be rejected here even though it is
      # still present in the full `calendar_list`, otherwise a stored
      # `target_calendar_id` that became read-only after a refresh would
      # keep saving successfully while every booking against it fails later.
      found? =
        Enum.any?(Calendar.writable_calendars(calendar_list), fn cal ->
          UriUtils.uri_safe_match?(cal.id, target_calendar_id)
        end)

      if found?, do: :ok, else: {:error, :target_calendar_invalid}
    end
  end

  # No target chosen yet. Distinguishes the ordinary "not selected yet" state
  # from the dead end where every calendar the user selected for this
  # integration is read-only, so the picker has nothing to offer and
  # `:target_calendar_required` would leave the user stuck with no way to
  # comply.
  defp target_calendar_missing_error(integration) do
    if Calendar.all_selected_read_only?(integration.calendar_list) do
      {:error, :no_writable_calendars}
    else
      {:error, :target_calendar_required}
    end
  end
end
