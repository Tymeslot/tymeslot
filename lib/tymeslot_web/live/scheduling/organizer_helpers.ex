defmodule TymeslotWeb.Live.Scheduling.OrganizerHelpers do
  @moduledoc """
  Per-request organizer setup helpers for the scheduling flow.

  Owns the slice of socket state that does not depend on calendar
  availability: username resolution, the booking form, and the client
  IP captured at mount.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  require Logger

  alias Phoenix.Component
  alias Tymeslot.AddressForm
  alias Tymeslot.Availability.Schedules
  alias Tymeslot.BookingPages
  alias Tymeslot.BookingSeries
  alias Tymeslot.ContentTranslations
  alias Tymeslot.ContentTranslations.Languages
  alias Tymeslot.Demo
  alias Tymeslot.MeetingPayments
  alias Tymeslot.Meetings.PlannedSessions
  alias Tymeslot.MeetingTypes.FixedDates
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.GuestAddress
  alias Tymeslot.Profiles.OrganizerContext
  alias Tymeslot.Profiles.ProfileSchema
  alias TymeslotWeb.Helpers.ClientIP

  import Component, only: [assign: 2, assign: 3]

  @default_booking_window_days 90

  @doc """
  Handles username resolution and organizer setup.
  """
  @spec handle_username_resolution(
          Phoenix.LiveView.Socket.t(),
          ProfileSchema.t() | String.t() | nil
        ) ::
          Phoenix.LiveView.Socket.t()
  def handle_username_resolution(socket, nil) do
    socket
    |> store_client_ip()
    |> assign(:username_context, nil)
    |> assign(:host_currency, nil)
  end

  # A booking URL's organiser, already settled by `PageAddress` with its user
  # and the page it presents: its context is built without looking it up
  # again. A username the demo overlay may claim still goes through it.
  def handle_username_resolution(socket, %ProfileSchema{username: username} = organiser) do
    if Demo.demo_username?(username),
      do: handle_username_resolution(socket, BookingPages.public_address(organiser)),
      else: assign_organizer_context(socket, {:ok, Profiles.organizer_context(organiser)})
  end

  def handle_username_resolution(socket, address) when is_binary(address),
    do: assign_organizer_context(socket, Demo.resolve_organizer_context(address))

  defp assign_organizer_context(socket, resolution) do
    # Store client IP during username resolution to ensure it's available later
    socket = store_client_ip(socket)

    case resolution do
      {:error, :profile_not_found} ->
        # During mount, we can't use put_flash/redirect - let the mount handle this
        socket
        |> assign(:username_context, nil)
        |> assign(:organizer_profile, nil)
        |> assign(:legal_links, Profiles.public_legal_links(nil))
        |> assign(booking_bounds(nil, nil))
        |> assign(:organizer_user_id, nil)
        |> assign(:meeting_types, [])
        |> assign(:host_currency, nil)
        |> assign(:page_title, dgettext("errors", "Page not found"))

      {:ok, context} ->
        socket
        |> assign(:organizer_source, Map.take(context, [:profile, :meeting_types, :page_title]))
        |> assign_localised_organizer(nil)
        |> assign(:username_context, context.username)
        |> assign(:legal_links, Profiles.public_legal_links(context.profile))
        |> assign(booking_bounds(context.profile, nil))
        |> assign(:organizer_user_id, context.user_id)
        |> assign(:host_currency, host_currency(context))
    end
  end

  @doc """
  Follows the language a meeting was booked in (`booked`, its
  `attendee_locale`) on that meeting's own pages, where it ranks below the
  visitor's own pick and above their browser
  (`Languages.visitor_locale/2`).

  The organiser was set up before the meeting was known; when the booked
  language changes the page's language, their texts are put into the new one
  again from the profile and meeting types `handle_username_resolution/2`
  kept as loaded, without looking the organiser up a second time.
  """
  @spec follow_booked_language(Phoenix.LiveView.Socket.t(), String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def follow_booked_language(socket, booked) do
    case socket.assigns[:organizer_source] do
      %{profile: profile} ->
        if Languages.visitor_locale(profile, language_preferences(socket, booked)) ==
             socket.assigns[:locale],
           do: socket,
           else: assign_localised_organizer(socket, booked)

      _no_organizer ->
        socket
    end
  end

  # The organiser's profile, meeting types and page title in the page's
  # language, from the organiser as loaded.
  defp assign_localised_organizer(socket, booked) do
    %{profile: raw_profile} = source = socket.assigns.organizer_source
    socket = assign_page_language(socket, raw_profile, booked)
    content_locale = socket.assigns.content_locale
    profile = ContentTranslations.localise(raw_profile, content_locale)

    socket
    |> assign(:organizer_profile, profile)
    |> assign(:meeting_types, ContentTranslations.localise(source.meeting_types, content_locale))
    |> assign(:page_title, page_title(profile, source))
  end

  @doc """
  Assigns a public page's language among the ones the organiser offers
  (`Languages.visitor_locale/2`): the URL's `?locale=` (`:locale_param`),
  else the visitor's remembered choice (`:locale_choice`), else the language
  the meeting was `booked` in, else the first of the browser's languages
  (`:browser_locales`) offered, else the organiser's original. A pick the
  organiser does not offer gives the original, as does a remembered choice
  they do not offer.

  Also assigns `:offered_locales`, which the language switcher lists,
  `:content_locale`, the language the organiser's texts are shown in (nil
  for the original), and `:stale_locale_param`, whether the URL's own
  `?locale=` was set aside, which `TymeslotWeb.Themes.Shared.LocaleHandler`
  replaces by reloading. The page then addresses the visitor in the
  organiser's form (`GuestAddress.of_profile/1`), whatever its language.

  A remembered choice set aside is left as it is: the
  session's choice is shared by every organiser's pages, and another
  organiser may offer it.
  """
  @spec assign_page_language(Phoenix.LiveView.Socket.t(), map(), String.t() | nil) ::
          Phoenix.LiveView.Socket.t()
  def assign_page_language(socket, profile, booked \\ nil) do
    preferences = language_preferences(socket, booked)
    locale = Languages.visitor_locale(profile, preferences)

    # Global: reaches every Gettext backend in this process, not just Core's.
    Gettext.put_locale(locale)
    AddressForm.put(GuestAddress.of_profile(profile))

    socket
    |> assign(:locale, locale)
    |> assign(:offered_locales, Languages.offered(profile))
    |> assign(:content_locale, Languages.content_locale(profile, locale))
    |> assign(:stale_locale_param, Languages.stale_pick?(profile, preferences[:picked]))
  end

  # A socket mounted without `TymeslotWeb.Hooks.LocaleHook` has only its
  # locale to go on.
  defp language_preferences(socket, booked) do
    [
      picked: socket.assigns[:locale_param],
      remembered: socket.assigns[:locale_choice],
      booked: booked,
      browser: socket.assigns[:browser_locales] || List.wrap(socket.assigns[:locale])
    ]
  end

  # Built again in the page's language, with the page's translated name. An
  # organiser a demo provider describes as a plain map brings their own.
  defp page_title(%ProfileSchema{} = profile, _context), do: OrganizerContext.page_title(profile)
  defp page_title(_plain_map, context), do: context.page_title

  # The currency the organiser's paid meeting types are priced in, for the
  # steps that show a price (`BookingText.price_label/3`): the currency
  # checkout charges (`MeetingPayments.charge_currency/1`), even one outside
  # the allowlist that new prices can no longer be set in. Looked up only when
  # one of them is paid, so a page without a paid type costs no query. A demo
  # provider's meeting types may be plain maps without the field.
  defp host_currency(%{user_id: user_id, meeting_types: meeting_types}) do
    if Enum.any?(meeting_types, &(Map.get(&1, :payment_required) == true)) do
      MeetingPayments.charge_currency(user_id)
    else
      nil
    end
  end

  @doc """
  Resolves the booking window, in days, to show a visitor for an organiser.

  The given meeting type's own window when it overrides one, else the window of
  the schedule it resolves to, falling back to the organiser's default schedule
  before a meeting type is chosen. A fixed-date type's planned sessions
  widen it to the last of them. It cannot be read from the default alone:
  this figure both advertises the window and disables the calendar's forward
  navigation, and a meeting type (or its schedule) may open a *longer* window
  than the default, whose dates would then be unreachable.

  Demo organisers are supplied by the overlay rather than persisted, so they
  carry no schedule and are answered by the demo provider.
  """
  @spec booking_window_days(map() | nil, map() | nil) :: pos_integer()
  def booking_window_days(profile, meeting_type \\ nil),
    do: booking_bounds(profile, meeting_type).booking_window_days

  # The dates a visitor can book between, as the assigns the calendar reads:
  # the window's length and the minimum notice (`:min_notice_hours`), which
  # decides the day it opens on (`CalendarHelpers.anchor_on_opening_day/1`).
  # The demo provider states no notice, so a demo opens on today.
  defp booking_bounds(nil, _meeting_type),
    do: %{booking_window_days: @default_booking_window_days, min_notice_hours: 0}

  defp booking_bounds(profile, meeting_type) do
    if Demo.demo_profile?(profile) do
      %{booking_window_days: Demo.booking_window_days(profile), min_notice_hours: 0}
    else
      schedule = Schedules.resolve_for(meeting_type, profile)
      rule = &Schedules.effective_policy(schedule, meeting_type, &1)

      reach_sessions(
        %{
          booking_window_days: rule.(:advance_booking_days),
          min_notice_hours: rule.(:min_advance_hours)
        },
        meeting_type
      )
    end
  end

  # A planned session is booked by its own registration close, whatever the
  # type's notice and window say (`Bookings.Create`), so for a fixed-date
  # type the calendar opens on today and reaches at least its last session.
  defp reach_sessions(bounds, meeting_type) do
    if FixedDates.sessions?(meeting_type) do
      %{
        booking_window_days:
          BookingSeries.reach_days(bounds.booking_window_days, last_session_date(meeting_type)),
        min_notice_hours: 0
      }
    else
      bounds
    end
  end

  defp last_session_date(meeting_type) do
    case meeting_type |> PlannedSessions.upcoming() |> List.last() do
      nil -> nil
      session -> DateTime.to_date(session.start_time)
    end
  end

  @doc """
  Re-reads the booking window and the minimum notice for whatever meeting type
  is now selected.

  Call after assigning `:meeting_type`; both are first assigned at mount,
  when no meeting type has been picked yet. A reschedule of a series session
  reaches as far as the series does.
  """
  @spec assign_booking_window(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assign_booking_window(socket) do
    bounds = booking_bounds(socket.assigns[:organizer_profile], socket.assigns[:meeting_type])

    socket
    |> assign(bounds)
    |> assign(
      :booking_window_days,
      BookingSeries.reach_days(bounds.booking_window_days, series_reach(socket.assigns))
    )
  end

  # Moving a session of a series, the page reaches as far as the series
  # does (`BookingSeries.window_until/1`), past the booking window.
  defp series_reach(%{seat_move_context: %{window_until: until}}), do: until
  defp series_reach(%{reschedule_context: %{window_until: until}}), do: until
  defp series_reach(_assigns), do: nil

  @doc "Initialises form, touched-field, validation-error, and saving assigns."
  @spec setup_form_state(Phoenix.LiveView.Socket.t(), map(), keyword()) ::
          Phoenix.LiveView.Socket.t()
  def setup_form_state(socket, form_data, opts) do
    as = Keyword.get(opts, :as)

    socket
    |> assign(:form, Component.to_form(form_data, as: as))
    |> assign(:touched_fields, MapSet.new())
    |> assign(:validation_errors, %{})
    |> assign(:saving, false)
  end

  @doc """
  Marks a form field as touched.
  """
  @spec mark_field_touched(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def mark_field_touched(socket, field_name) do
    assign(socket, :touched_fields, MapSet.put(socket.assigns.touched_fields, field_name))
  end

  # Stores client IP in socket assigns during mount, to capture the IP for
  # later use.
  @spec store_client_ip(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  defp store_client_ip(socket) do
    # Try mount-specific extraction first if not already in assigns
    ip =
      case socket.assigns[:client_ip] do
        ip when is_binary(ip) ->
          ip

        _other ->
          # get_from_mount/1 should only be called during mount.
          # We wrap it in try-rescue to prevent crashes if called during events.
          try do
            ClientIP.get_from_mount(socket)
          rescue
            exception ->
              # Debug rather than warning: this is the expected outcome whenever
              # the helper runs outside mount, which is why it is wrapped at all.
              Logger.debug("Client IP unavailable outside mount",
                error: Exception.message(exception)
              )

              "unknown"
          end
      end

    assign(socket, :client_ip, ip)
  end
end
