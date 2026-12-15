defmodule Tymeslot.ThemeCustomizations do
  @moduledoc """
  The ThemeCustomizations context for managing user theme customizations.
  Main orchestrator that coordinates between functional submodules and handles I/O operations.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  require Logger

  alias Ecto.Changeset
  alias Tymeslot.BookingPages
  alias Tymeslot.BookingPages.Access
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Repo
  alias Tymeslot.ThemeCustomizations.OptionGroup
  alias Tymeslot.ThemeCustomizations.Options.Background
  alias Tymeslot.ThemeCustomizations.Options.CalendarView
  alias Tymeslot.ThemeCustomizations.Options.ColourMode
  alias Tymeslot.ThemeCustomizations.Options.Cover
  alias Tymeslot.ThemeCustomizations.Options.Palette
  alias Tymeslot.ThemeCustomizations.Spec
  alias Tymeslot.ThemeCustomizations.Specs
  alias Tymeslot.ThemeCustomizations.ThemeCustomizationQueries
  alias Tymeslot.ThemeCustomizations.ThemeCustomizationSchema
  alias Tymeslot.ThemeCustomizations.Tokens
  alias Tymeslot.Themes.Catalog

  # Functional submodules
  alias __MODULE__.{
    Assets,
    DataTransform,
    FileLifecycle,
    Storage
  }

  @type profile_id :: pos_integer()

  @typedoc """
  Whose customizations: a profile id for its own page at `/<username>`, or
  `{profile_id, page_id}` for one of its booking pages.
  """
  @type scope :: profile_id() | {profile_id(), pos_integer()}
  @type theme_id :: String.t()
  @type user_id :: pos_integer()
  @type customization_input :: ThemeCustomizationSchema.t() | map() | nil
  @type upload_attrs :: %{path: String.t(), filename: String.t()}
  @type persistence_result ::
          {:ok, ThemeCustomizationSchema.t()}
          | {:error, Changeset.t() | :not_found | :upgrade_required}

  @doc """
  Gets a theme customization by scope (see `t:scope/0`) and theme ID.
  """
  @spec get_by_profile_and_theme(scope(), theme_id()) :: ThemeCustomizationSchema.t() | nil
  def get_by_profile_and_theme({profile_id, page_id}, theme_id),
    do: ThemeCustomizationQueries.get_by_page_and_theme(profile_id, page_id, theme_id)

  def get_by_profile_and_theme(profile_id, theme_id),
    do: ThemeCustomizationQueries.get_by_profile_and_theme(profile_id, theme_id)

  @doc """
  The scope a profile's start page reads its colours from: the booking page it
  was resolved through (`Tymeslot.BookingPages.apply_to_profile/2`), or the
  profile's own.
  """
  @spec scope_for(map()) :: scope()
  def scope_for(%{id: profile_id, booking_page: %{id: page_id}}), do: {profile_id, page_id}
  def scope_for(%{id: profile_id}), do: profile_id

  @doc """
  The video-background preset keys a theme offers (e.g. `"preset:blue-wave"`),
  in its background group's order. `[]` for a theme without video backgrounds
  or an unknown id.
  """
  @spec video_preset_keys(theme_id()) :: [String.t()]
  def video_preset_keys(theme_id) do
    with {:ok, spec} <- Catalog.customization_spec(theme_id),
         %{kinds: kinds} = group <- Specs.group(spec, Background),
         true <- :video in kinds do
      group |> Background.presets(:video) |> Enum.map(&elem(&1, 0))
    else
      _no_video -> []
    end
  end

  @doc """
  Picks a preview video per theme from each theme's own list: one preset drawn
  from all of them, given to every theme that lists it, and a random one of its
  own to a theme that does not. Themes with an empty list are left out.

  Used to seed a fresh account with a moving background so its booking page,
  and the onboarding preview of it, has life out of the box.
  """
  @spec preview_videos(%{theme_id() => [String.t()]}) :: %{theme_id() => String.t()}
  def preview_videos(lists) do
    lists = Map.reject(lists, fn {_id, keys} -> keys == [] end)

    case lists |> Map.values() |> List.flatten() |> Enum.uniq() do
      [] ->
        %{}

      all ->
        shared = Enum.random(all)
        Map.new(lists, fn {id, keys} -> {id, preview_video(keys, shared)} end)
    end
  end

  defp preview_video(keys, shared),
    do: if(shared in keys, do: shared, else: Enum.random(keys))

  @doc """
  Whether a theme can show the given kind of background. `false` for an
  unknown theme.
  """
  @spec supports_background?(theme_id(), Spec.background_kind()) :: boolean()
  def supports_background?(theme_id, kind) do
    case Catalog.customization_spec(theme_id) do
      {:ok, spec} -> Specs.supports_background?(spec, kind)
      {:error, :theme_not_found} -> false
    end
  end

  # What a customisation spec offers, asked of the spec itself rather than a
  # theme id, so a caller holding a catalogue entry's spec can describe it.
  @option_modules %{
    palette: Palette,
    colour_mode: ColourMode,
    cover: Cover,
    calendar_view: CalendarView
  }

  @typedoc "An option a spec may offer: an option group, or one kind of background."
  @type offered_option ::
          :palette
          | :colour_mode
          | :cover
          | :calendar_view
          | {:background, Spec.background_kind()}

  @doc """
  Whether the customisation `spec` (a theme's `customization_spec`) offers
  `option`: a palette, a colour mode, a cover, a calendar view, or
  `{:background, kind}` for one kind of background.
  """
  @spec spec_offers?(module(), offered_option()) :: boolean()
  def spec_offers?(spec, {:background, kind}), do: Specs.supports_background?(spec, kind)

  def spec_offers?(spec, option) when is_map_key(@option_modules, option),
    do: Specs.group(spec, Map.fetch!(@option_modules, option)) != nil

  @doc """
  Stores an uploaded file for one of the theme's asset fields and saves it on
  the scope's customisation. See `Tymeslot.ThemeCustomizations.Assets`.
  """
  @spec attach_asset(scope(), theme_id(), atom(), upload_attrs()) ::
          Assets.result()
  defdelegate attach_asset(scope, theme_id, field, upload), to: Assets

  @doc """
  The upload columns the theme's customisation spec declares, with the kind of
  each; empty for an unknown theme.
  """
  @spec asset_fields(theme_id()) :: [{atom(), Spec.asset_kind()}]
  def asset_fields(theme_id) do
    case Catalog.customization_spec(theme_id) do
      {:ok, spec} -> spec.asset_fields()
      {:error, :theme_not_found} -> []
    end
  end

  @doc """
  `:ok` when the customisations of `scope` may be changed: always for the
  profile's own page, and for one of its booking pages only while the owner
  may change booking pages (`Tymeslot.BookingPages.Access`). A page that is
  not the profile's is `{:error, :not_found}`.
  """
  @spec check_write(scope()) :: :ok | {:error, :not_found | :upgrade_required}
  def check_write({profile_id, page_id}) do
    with {:ok, _page} <- BookingPages.fetch(profile_id, page_id) do
      Access.check_profile(profile_id)
    end
  end

  def check_write(_profile_id), do: :ok

  @doc """
  Creates or updates a theme customization for a profile and theme. A new
  row starts from the theme's defaults (the schema changeset reads an empty
  row through `Specs.settings/2`), so `attrs` need only hold what changes.
  See `save_customization/4`.
  """
  @spec upsert_theme_customization(
          scope(),
          theme_id(),
          map() | OptionGroup.stored_changes()
        ) :: persistence_result()
  def upsert_theme_customization(scope, theme_id, attrs) do
    case save_customization(scope, theme_id, attrs, &{:ok, &1}) do
      {:ok, saved} -> {:ok, saved}
      {:error, {:raised, error, stacktrace}} -> reraise error, stacktrace
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Saves `attrs` on the customisation of a theme for `scope` (see
  `t:scope/0`), creating it if there is none, then runs `then_fun` with the saved row in the same
  transaction and returns its result.

  The save takes the row's lock and applies `attrs` to the row as stored at
  that moment, never to a copy read earlier. So two saves close together (an
  upload in one tab, an accent change in another) each keep the other's
  change, and neither can point the row back at a file the other has
  already deleted. Once the transaction commits, the files of the asset
  fields this save changed are deleted (`FileLifecycle`).

  `attrs` is a map, or a function of the stored settings and the theme's
  defaults (`OptionGroup.stored_changes/0`) for changes that depend on what
  is stored, called on the locked row. `then_fun` returns `{:ok, result}`,
  or `{:error, reason}` to roll the save back.

  A booking page that is not the profile's is refused as `{:error, :not_found}`,
  and its colours as `{:error, :upgrade_required}` while its owner lacks the
  feature (`check_write/1`).

  A refused save returns its changeset, and `{:error, :not_found}` means the
  row was deleted while the save waited for it (its profile was deleted).
  Anything raised inside the transaction, which is then rolled back, comes
  back as `{:error, {:raised, exception, stacktrace}}` for the caller to
  clean up after and re-raise or report; nothing raised after the commit
  (the file clean-up) is caught.
  """
  @spec save_customization(
          scope(),
          theme_id(),
          map() | OptionGroup.stored_changes(),
          (ThemeCustomizationSchema.t() -> {:ok, result} | {:error, reason})
        ) :: {:ok, result} | {:error, reason | Changeset.t()}
        when result: term(), reason: term()
  def save_customization(scope, theme_id, attrs, then_fun) do
    with :ok <- check_write(scope) do
      do_save_customization(scope, theme_id, attrs, then_fun)
    end
  end

  defp do_save_customization(scope, theme_id, attrs, then_fun) do
    transaction =
      run_transaction(fn ->
        with {:ok, previous, saved} <- lock_and_write(scope, theme_id, attrs),
             {:ok, result} <- then_fun.(saved) do
          {previous, saved, result}
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    case transaction do
      {:ok, {previous, saved, result}} ->
        cleanup_replaced_files(theme_id, previous, saved)
        {:ok, result}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A COMMIT that raises although the server committed (the connection
  # dropped while it answered) is caught here as well, so the caller treats
  # a saved row as unsaved. That in-doubt case is accepted: it cannot be told
  # apart from a failed commit without another round trip, and the row is
  # still consistent; at worst an upload's file is deleted while the row
  # names it, and the page falls back as for a missing file.
  defp run_transaction(fun) do
    Repo.transaction(fun)
  rescue
    error -> {:error, {:raised, error, __STACKTRACE__}}
  end

  defp lock_and_write(scope, theme_id, attrs) do
    case lock(scope, theme_id) do
      nil -> create_or_write_locked(scope, theme_id, attrs)
      current -> write_locked(current, attrs)
    end
  end

  defp lock({profile_id, page_id}, theme_id),
    do: ThemeCustomizationQueries.lock_by_page_and_theme(profile_id, page_id, theme_id)

  defp lock(profile_id, theme_id),
    do: ThemeCustomizationQueries.lock_by_profile_and_theme(profile_id, theme_id)

  # A row created by another request between the read and the insert is
  # locked and updated instead; if it is gone again by then (its profile
  # or page was deleted), the save is refused.
  defp create_or_write_locked(scope, theme_id, attrs) do
    keyed =
      %{}
      |> resolve_attrs(theme_id, attrs)
      |> Map.merge(scope_attrs(scope))
      |> Map.put("theme_id", theme_id)

    case ThemeCustomizationQueries.create(keyed) do
      {:ok, :exists} ->
        case lock(scope, theme_id) do
          nil -> {:error, :not_found}
          current -> write_locked(current, attrs)
        end

      {:ok, created} ->
        {:ok, nil, created}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  defp write_locked(current, attrs) do
    changes = current |> to_map() |> resolve_attrs(current.theme_id, attrs)

    case ThemeCustomizationQueries.update(current, changes) do
      {:ok, updated} -> {:ok, current, updated}
      {:error, changeset} -> {:error, changeset}
    end
  end

  # Changes that depend on what is stored are worked out from the row as
  # stored (empty before it exists), never from defaults filled in, so a
  # theme's default cannot pass for the organiser's own choice.
  defp resolve_attrs(_stored, _theme_id, attrs) when is_map(attrs), do: attrs

  defp resolve_attrs(stored, theme_id, changes_fun) when is_function(changes_fun, 2),
    do: changes_fun.(stored, get_defaults(theme_id))

  defp cleanup_replaced_files(_theme_id, nil, _saved), do: :ok

  defp cleanup_replaced_files(theme_id, previous, saved),
    do: FileLifecycle.cleanup_replaced_files(Specs.for_theme(theme_id), previous, saved)

  @doc """
  Removes every theme background file stored for a deleted profile. The rows
  are expected to be gone already; this touches the filesystem only.
  """
  @spec delete_profile_files(profile_id()) :: :ok | {:error, File.posix(), Path.t()}
  def delete_profile_files(profile_id), do: Storage.delete_profile_directory(profile_id)

  @doc """
  The stored settings of a customisation as a string-keyed map, the shape specs
  and tokens work on. Empty for `nil`.
  """
  @spec to_map(customization_input()) :: map()
  def to_map(customization) do
    DataTransform.to_settings(customization)
  end

  @doc """
  The theme's customisation defaults as string-keyed attrs, from its spec.
  """
  @spec get_defaults(theme_id()) :: map()
  def get_defaults(theme_id) do
    Map.new(Specs.for_theme(theme_id).defaults(), fn {key, value} ->
      {Atom.to_string(key), value}
    end)
  end

  @doc """
  An unsaved customisation holding the theme's defaults, for a profile that has
  not customised the theme (or `nil` for a preview without one).
  """
  @spec default_customization(profile_id() | nil, theme_id()) :: ThemeCustomizationSchema.t()
  def default_customization(profile_id, theme_id) do
    %ThemeCustomizationSchema{
      profile_id: profile_id,
      theme_id: theme_id,
      settings: get_defaults(theme_id)
    }
  end

  @doc """
  The render tokens for a theme: the saved settings as the spec reads them
  (`Specs.settings/2`: the theme's defaults when nothing is saved, and a
  group's defaults in place of settings it no longer accepts) plus any
  per-request overrides, through the theme's customisation spec.
  """
  @spec tokens(theme_id(), ThemeCustomizationSchema.t() | nil, Palette.overrides()) ::
          Tokens.t()
  def tokens(theme_id, customization, overrides \\ %{}) do
    spec = Specs.for_theme(theme_id)
    spec.tokens(Specs.settings(spec, to_map(customization)), overrides)
  end

  @doc """
  The custom colour the organiser chose for the page `profile` presents (its
  own, or the booking page applied to it), as that page reads it: `nil` when
  it uses one of the theme's preset schemes, or is not customised.
  """
  @spec custom_colour(ProfileSchema.t()) :: String.t() | nil
  def custom_colour(%ProfileSchema{booking_theme: theme_id} = profile) do
    customization = profile |> scope_for() |> get_by_profile_and_theme(theme_id)

    theme_id
    |> Specs.for_theme()
    |> Specs.settings(to_map(customization))
    |> Map.get("custom_palette_seed")
  end

  @doc """
  The customisation the dashboard starts from: the saved one, or the theme's
  defaults unsaved, with its settings as the booking page reads them
  (`Specs.settings/2`), plus the saved original as stored.
  """
  @spec initialize_customization(scope(), theme_id()) :: %{
          customization: ThemeCustomizationSchema.t(),
          original: ThemeCustomizationSchema.t()
        }
  def initialize_customization(scope, theme_id) do
    saved = get_by_profile_and_theme(scope, theme_id)
    current = saved || default_customization(scope_profile_id(scope), theme_id)
    settings = Specs.settings(Specs.for_theme(theme_id), to_map(current))

    %{customization: %{current | settings: settings}, original: saved || current}
  end

  @default_custom_palette_seed "#06b6d4"

  @doc """
  Returns the brand default seed hex used when a user first activates the
  custom-palette mode and has no previously stored seed.
  """
  @spec default_custom_palette_seed() :: String.t()
  def default_custom_palette_seed, do: @default_custom_palette_seed

  @doc """
  Applies one option change from the customisation panel.

  `option_key` names one of the theme spec's `option_groups/0`; `params` is
  `%{"field" => field, "value" => value}` (the group's module says which it
  accepts, through `OptionGroup.changes/3`). The change goes through the spec
  changeset, so an option or value the theme does not support is refused; a
  stale value in another group never refuses it (`Specs.settings/2`).
  Returns a translated message on failure.
  """
  @spec apply_option(scope(), theme_id(), atom(), map()) ::
          {:ok, ThemeCustomizationSchema.t()} | {:error, String.t()}
  def apply_option(scope, theme_id, option_key, %{"field" => field, "value" => value})
      when is_binary(field) and is_binary(value) do
    with {:ok, group} <- option_group(theme_id, option_key),
         {:ok, changes} <- group.module.changes(field, value, group) do
      # The save starts from the stored settings as `Specs.settings/2` reads
      # them (the schema changeset), so only the change is passed and only
      # its group is judged. The save deletes any upload the change stops
      # naming (`save_customization/4`).
      scope
      |> upsert_theme_customization(theme_id, changes)
      |> format_persistence_error()
    else
      :error -> {:error, option_unavailable()}
    end
  end

  def apply_option(_profile_id, _theme_id, _option_key, _params),
    do: {:error, option_unavailable()}

  @doc "The theme spec's option groups, in panel order; empty for an unknown theme."
  @spec option_groups(theme_id()) :: [OptionGroup.group()]
  def option_groups(theme_id) do
    case Catalog.customization_spec(theme_id) do
      {:ok, spec} -> spec.option_groups()
      {:error, :theme_not_found} -> []
    end
  end

  @doc """
  What the onboarding wizard offers for a theme (`Spec.onboarding_choices/0`),
  or `nil` when its spec offers nothing. An unknown theme reads the default
  theme's spec.
  """
  @spec onboarding_choices(theme_id()) :: Spec.onboarding_choices()
  def onboarding_choices(theme_id) do
    spec = Specs.for_theme(theme_id)

    # Optional callback: a spec written without `use Spec` may leave it out.
    # `ensure_loaded?/1` first, because in dev and test a module is loaded on
    # first use and `function_exported?/3` is false until then.
    if Code.ensure_loaded?(spec) and function_exported?(spec, :onboarding_choices, 0),
      do: spec.onboarding_choices(),
      else: nil
  end

  defp option_group(theme_id, key) do
    case Enum.find(option_groups(theme_id), &(&1.key == key)) do
      nil -> :error
      group -> {:ok, group}
    end
  end

  defp option_unavailable,
    do: dgettext("dashboard_appearance", "This option is not available for this theme.")

  @doc """
  Gets a theme customization for a user, falling back to defaults.
  """
  @spec get_for_user(user_id(), theme_id()) :: ThemeCustomizationSchema.t() | nil
  def get_for_user(user_id, theme_id) do
    profile = get_profile_by_user_id(user_id)

    case profile do
      nil -> nil
      profile -> get_by_profile_and_theme(profile.id, theme_id)
    end
  end

  @spec get_profile_by_user_id(user_id()) :: ProfileSchema.t() | nil
  defp get_profile_by_user_id(user_id) do
    ThemeCustomizationQueries.get_profile_by_user_id(user_id)
  end

  @doc """
  Gives a new booking page copies of its profile's customizations.

  Each theme's settings are copied as the profile's page shows them
  (`Specs.settings/2`), so an option the current rules reject (a scheme or
  preset retired since it was saved) arrives as that option's default. An
  uploaded file is not copied: an option group holding one (an uploaded
  background image or video, say) starts from the theme's defaults on the page
  instead, since a file shared between two rows would be deleted from under
  one of them when the other replaced it.

  A row that cannot be copied at all (its theme was retired) is left out and
  logged, so it cannot stop the page being created. Stops at, and returns, the
  first insert the database refuses.
  """
  @spec copy_to_page(profile_id(), pos_integer()) :: :ok | {:error, Changeset.t()}
  def copy_to_page(profile_id, page_id) do
    profile_id
    |> ThemeCustomizationQueries.list_for_profile_page()
    |> Enum.reduce_while(:ok, fn row, :ok ->
      case create_copy({profile_id, page_id}, row.theme_id, copy_attrs(row)) do
        {:ok, _copy_or_exists} -> {:cont, :ok}
        {:error, changeset} -> skip_or_stop(changeset, row, page_id)
      end
    end)
  end

  # A constraint error is the database refusing the row; anything else is a
  # validation the row failed before it reached the database.
  defp skip_or_stop(%Changeset{errors: errors} = changeset, row, page_id) do
    if Enum.any?(errors, fn {_field, {_message, opts}} -> Keyword.has_key?(opts, :constraint) end) do
      {:halt, {:error, changeset}}
    else
      Logger.warning("Skipped a colour row the current rules reject while copying it to a page",
        profile_id: row.profile_id,
        page_id: page_id,
        theme_id: row.theme_id,
        reason: LogFormat.reason(errors)
      )

      {:cont, :ok}
    end
  end

  @doc """
  Deletes a booking page's customizations and returns them as they stood when
  deleted. Their uploaded files stay: give the rows to `cleanup_page_files/1`
  once the surrounding transaction has committed, so a rollback never leaves
  a row naming a file that is gone.
  """
  @spec delete_page_customizations(pos_integer()) :: [ThemeCustomizationSchema.t()]
  def delete_page_customizations(page_id), do: ThemeCustomizationQueries.delete_by_page(page_id)

  @doc "Deletes the uploaded files the deleted `customizations` named."
  @spec cleanup_page_files([ThemeCustomizationSchema.t()]) :: :ok
  def cleanup_page_files(customizations) do
    Enum.each(customizations, &FileLifecycle.cleanup_all_files(Specs.for_theme(&1.theme_id), &1))
  end

  @doc "The profile a scope (see `t:scope/0`) belongs to."
  @spec scope_profile_id(scope()) :: profile_id()
  def scope_profile_id({profile_id, _page_id}), do: profile_id
  def scope_profile_id(profile_id), do: profile_id

  # Private functions

  # The row's settings as its page reads them, less every option group that
  # names an uploaded file: leaving a group out lets the new row start it from
  # the theme's defaults.
  defp copy_attrs(row) do
    spec = Specs.for_theme(row.theme_id)

    Enum.reduce(spec.option_groups(), Specs.settings(spec, to_map(row)), fn group, settings ->
      if holds_upload?(settings, group),
        do: Map.drop(settings, Enum.map(Map.keys(group.module.types()), &Atom.to_string/1)),
        else: settings
    end)
  end

  defp holds_upload?(settings, group) do
    group
    |> OptionGroup.asset_fields()
    |> Enum.any?(fn {field, _kind} ->
      Map.get(settings, Atom.to_string(field)) not in [nil, ""]
    end)
  end

  # A plain insert rather than `save_customization/4`: `copy_to_page/2` runs
  # inside the page's creation transaction, which a nested save's rollback of
  # one refused row would doom, while a refused copy is meant to be skipped.
  defp create_copy(scope, theme_id, attrs) do
    attrs
    |> Map.merge(scope_attrs(scope))
    |> Map.put("theme_id", theme_id)
    |> ThemeCustomizationQueries.create()
  end

  defp scope_attrs({profile_id, page_id}),
    do: %{"profile_id" => profile_id, "booking_page_id" => page_id}

  defp scope_attrs(profile_id), do: %{"profile_id" => profile_id}

  # Converts a rejected write (an invalid changeset or an invalid seed) into a
  # user-safe string. Callers flash the returned message, and `Flash.error/1`
  # guards on binaries, so a raw changeset would crash the component.
  @spec format_persistence_error({:ok, ThemeCustomizationSchema.t()} | {:error, term()}) ::
          {:ok, ThemeCustomizationSchema.t()} | {:error, String.t()}
  defp format_persistence_error({:ok, _result} = ok), do: ok

  defp format_persistence_error({:error, :upgrade_required}),
    do: {:error, Access.locked_message()}

  defp format_persistence_error({:error, _reason}),
    do:
      {:error,
       dgettext(
         "dashboard_appearance",
         "Could not save your theme customisation. Please try again."
       )}
end
