defmodule Tymeslot.Demo do
  @moduledoc """
  Facade module for demo functionality.

  This delegates to the configured demo provider (NoOp by default, or SaaS implementation).
  """

  alias Tymeslot.AppEnv
  alias Tymeslot.Bookings.Orchestrator

  @doc """
  Gets the configured demo provider module.
  """
  @spec provider() :: module()
  def provider do
    AppEnv.get_env(:tymeslot, :demo_provider, Tymeslot.Demo.NoOp)
  end

  # Delegate all behavior functions to the provider

  @spec get_user_by_id(integer()) :: map() | nil
  def get_user_by_id(user_id), do: provider().get_user_by_id(user_id)

  @spec get_profile_by_user_id(integer()) :: map() | nil
  def get_profile_by_user_id(user_id), do: provider().get_profile_by_user_id(user_id)

  @doc """
  Whether `username` is reserved for the demo provider's pages, so no organiser
  may choose it. Reservation only: see `c:Tymeslot.Demo.Behaviour.demo_username?/1`.
  """
  @spec demo_username?(String.t()) :: boolean()
  def demo_username?(username), do: provider().demo_username?(username)

  @spec demo_profile?(map() | nil) :: boolean()
  def demo_profile?(profile), do: provider().demo_profile?(profile)

  @spec demo_mode?(map()) :: boolean()
  def demo_mode?(context), do: provider().demo_mode?(context)

  @spec resolve_organizer_context(String.t()) :: {:ok, map()} | {:error, :profile_not_found}
  def resolve_organizer_context(username), do: provider().resolve_organizer_context(username)

  @spec get_theme_customization(integer() | {integer(), integer()}, String.t()) :: any()
  def get_theme_customization(scope, theme_id),
    do: provider().get_theme_customization(scope, theme_id)

  @spec booking_window_days(map()) :: non_neg_integer()
  def booking_window_days(profile), do: provider().booking_window_days(profile)

  @spec avatar_url(map() | nil, atom()) :: String.t()
  def avatar_url(profile, version \\ :original), do: provider().avatar_url(profile, version)

  @spec avatar_alt_text(map() | nil) :: String.t()
  def avatar_alt_text(profile), do: provider().avatar_alt_text(profile)

  @spec find_by_slug(integer(), String.t()) :: map() | nil
  def find_by_slug(user_id, slug),
    do: provider().find_by_slug(user_id, slug)

  @spec find_by_duration_string(integer(), String.t()) :: map() | nil
  def find_by_duration_string(user_id, duration_string),
    do: provider().find_by_duration_string(user_id, duration_string)

  @doc """
  The `Tymeslot.Bookings.Submitter` a booking in `context` goes through: the
  provider's choice, with `:default` meaning Core's real orchestrator.
  """
  @spec get_orchestrator(map()) :: module()
  def get_orchestrator(context) do
    case provider().get_orchestrator(context) do
      :default -> Orchestrator
      submitter -> submitter
    end
  end

  @spec get_available_slots(String.t(), String.t(), String.t(), integer(), map(), map() | nil) ::
          {:ok, [map()]} | {:error, any()}
  def get_available_slots(
        date_string,
        duration,
        user_timezone,
        organizer_user_id,
        organizer_profile,
        context
      ),
      do:
        provider().get_available_slots(
          date_string,
          duration,
          user_timezone,
          organizer_user_id,
          organizer_profile,
          context
        )

  @spec get_range_availability(
          integer(),
          Date.t(),
          Date.t(),
          String.t(),
          map(),
          map() | nil,
          integer() | nil
        ) :: {:ok, map()} | {:error, any()}
  def get_range_availability(
        user_id,
        start_date,
        end_date,
        user_timezone,
        organizer_profile,
        context,
        duration_minutes
      ),
      do:
        provider().get_range_availability(
          user_id,
          start_date,
          end_date,
          user_timezone,
          organizer_profile,
          context,
          duration_minutes
        )

  @doc """
  The demo's day predicate for `organizer_profile`'s calendars, or `nil` when
  the profile is not a demo. See `c:Tymeslot.Demo.Behaviour.day_available_fn/2`.
  """
  @spec day_available_fn(map(), String.t()) :: (Date.t() -> boolean()) | nil
  def day_available_fn(organizer_profile, user_timezone),
    do: provider().day_available_fn(organizer_profile, user_timezone)
end
