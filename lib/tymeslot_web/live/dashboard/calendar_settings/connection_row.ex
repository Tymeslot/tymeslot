defmodule TymeslotWeb.Dashboard.CalendarSettings.ConnectionRow do
  @moduledoc """
  The card for one connected calendar on the calendar settings dashboard:
  its status badge, one-line summary, last-sync line and action bar.
  """
  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.Integrations.Calendar.BookingEligibility
  alias Tymeslot.Integrations.Calendar.DisplayHelpers
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.SystemPause
  alias Tymeslot.Integrations.HealthCheck
  alias TymeslotWeb.Components.Dashboard.Integrations.Shared.ConnectionLabels
  alias TymeslotWeb.Components.Dashboard.Integrations.Shared.IntegrationCard
  alias TymeslotWeb.Components.Icons.ProviderIcon
  alias TymeslotWeb.Dashboard.CalendarSettings.CardNotice
  alias TymeslotWeb.Dashboard.CalendarSettings.ContactsToggle
  alias TymeslotWeb.Dashboard.CalendarSettings.FeedControls
  alias TymeslotWeb.Dashboard.CalendarSettings.Helpers
  alias TymeslotWeb.Helpers.TimeAgo

  @doc """
  Renders a single connected calendar integration as a shared
  `integration_card`: a status-first card with a one-line summary and an
  always-visible action bar: Upgrade (Google scope, when needed), Manage
  calendars (opens the selection modal), Reconnect (promoted when the
  integration needs re-authentication), and a Delete icon. There is no
  expand/collapse; every action is one click away.
  """
  attr :integration, :map, required: true
  attr :myself, :any, required: true
  attr :health_state, :map, default: nil

  attr :stuck, :map,
    default: nil,
    doc: "Its changes the server kept refusing (`Calendar.stuck_changes/1`), if any"

  attr :booking_ids, :list,
    default: [],
    doc: "Its calendars bookings go into"

  @spec calendar_connection_row(map()) :: Phoenix.LiveView.Rendered.t()
  def calendar_connection_row(assigns) do
    integration = assigns.integration
    provider_name = Helpers.format_provider_name(integration.provider)
    calendar_list = integration.calendar_list || []

    # Two distinct questions: a subscribed feed carries no credentials and
    # exactly one calendar, so it gets neither the reconnect nor the
    # manage-calendars action, and it is also the one provider that is
    # read-only by construction, which is what the badge states.
    subscription? = ProviderConfig.subscription?(integration.provider)
    read_only? = ProviderConfig.read_only?(integration.provider)

    assigns =
      assigns
      |> assign(:calendar_list, calendar_list)
      |> assign(:status, integration_status(integration, assigns.health_state))
      |> assign(:summary, calendar_summary(integration))
      |> assign(:last_synced, last_synced(integration))
      |> assign(:subscription?, subscription?)
      |> assign(:feed, subscription? && List.first(calendar_list))
      |> assign(:read_only?, read_only?)
      |> assign(
        :display_name,
        if(integration.name == provider_name, do: provider_name, else: integration.name)
      )

    ~H"""
    <IntegrationCard.integration_card
      id={to_string(@integration.id)}
      title={@display_name}
      type_tag={if @read_only?, do: dgettext("dashboard_calendar_settings", "Read-only")}
      summary={@summary}
      notice={CardNotice.notice(@integration, @health_state, @stuck, @booking_ids)}
      status={@status}
      active={@integration.is_active}
      toggle_event="toggle_integration"
      target={@myself}
    >
      <:icon>
        <ProviderIcon.provider_icon
          provider={@integration.provider}
          type="calendar"
          size="medium"
          alt=""
        />
      </:icon>
      <:last_activity :if={@last_synced}>{@last_synced}</:last_activity>
      <:actions>
        <.tooltip
          :let={tip}
          :if={Helpers.needs_scope_upgrade?(@integration)}
          id={"calendar-#{@integration.id}-upgrade-tip"}
          text={upgrade_tooltip(@integration.provider)}
        >
          <button
            phx-click="upgrade_scope"
            phx-value-id={@integration.id}
            phx-target={@myself}
            class={Helpers.tile_class(upgrade_variant(@integration.provider))}
            aria-describedby={tip}
          >
            <.icon name="hero-bolt" class="w-4 h-4" /> {dgettext(
              "dashboard_calendar_settings",
              "Upgrade"
            )}
          </button>
        </.tooltip>
        <%!-- Shown even when no calendars have been discovered yet: the modal
             also carries the name and colour, which apply to any connection.
             Not for a subscription, though: it has exactly one calendar,
             always selected, so the modal would offer a choice that does not
             exist. --%>
        <.tooltip
          :let={tip}
          :if={not @subscription?}
          id={"calendar-#{@integration.id}-manage-tip"}
          text={
            dgettext(
              "dashboard_calendar_settings",
              "Rename, recolour, and choose which calendars sync"
            )
          }
        >
          <button
            phx-click="manage_calendars"
            phx-value-id={@integration.id}
            phx-target={@myself}
            class={Helpers.tile_class(:neutral)}
            aria-describedby={tip}
            aria-label={dgettext("dashboard_calendar_settings", "Manage calendars")}
          >
            <.icon name="hero-squares-2x2" class="w-4 h-4" /><span>{dgettext(
              "dashboard_calendar_settings",
              "Manage calendars"
            )}</span>
          </button>
        </.tooltip>
        <.tooltip
          :let={tip}
          :if={retry_offered?(@integration, @stuck)}
          id={"calendar-#{@integration.id}-retry-tip"}
          text={
            dgettext(
              "dashboard_calendar_settings",
              "Send the changes this calendar's server refused to it again"
            )
          }
        >
          <button
            phx-click="retry_stuck_changes"
            phx-value-id={@integration.id}
            phx-target={@myself}
            class={Helpers.tile_class(:warning)}
            aria-describedby={tip}
          >
            <.icon name="hero-arrow-path" class="w-4 h-4" /> {dgettext(
              "dashboard_calendar_settings",
              "Retry changes"
            )}
          </button>
        </.tooltip>
        <.tooltip
          :let={tip}
          :if={Map.get(@integration, :removed_calendars, []) != []}
          id={"calendar-#{@integration.id}-dismiss-tip"}
          text={
            dgettext(
              "dashboard_calendar_settings",
              "Dismiss the notice about calendars no longer on the server"
            )
          }
        >
          <button
            phx-click="dismiss_removed_calendars"
            phx-value-id={@integration.id}
            phx-value-shown={
              @integration |> Map.get(:removed_calendars, []) |> Enum.map(& &1.id) |> Jason.encode!()
            }
            phx-target={@myself}
            class={Helpers.tile_class(:neutral)}
            aria-describedby={tip}
          >
            <.icon name="hero-x-mark" class="w-4 h-4" /> {dgettext(
              "dashboard_calendar_settings",
              "Dismiss"
            )}
          </button>
        </.tooltip>
        <ContactsToggle.contacts_toggle integration={@integration} myself={@myself} />
        <FeedControls.feed_controls
          :if={@subscription?}
          integration={@integration}
          feed={@feed}
          display_name={@display_name}
          myself={@myself}
        />
        <%!-- Reconnecting a subscription means pasting a new feed URL, not
        re-entering credentials, so the CalDAV reconnect modal does not apply.
        A revoked feed is replaced by removing this row and subscribing again. --%>
        <.reconnect_button
          :if={not @subscription?}
          provider={@integration.provider}
          integration_id={@integration.id}
          myself={@myself}
          variant={if SystemPause.awaiting_owner?(@integration), do: :attention, else: :normal}
        />
      </:actions>
      <:end_actions>
        <.icon_button
          id={"calendar-delete-#{@integration.id}"}
          icon="hero-trash"
          variant={:danger}
          label={dgettext("dashboard_calendar_settings", "Delete %{name}", name: @display_name)}
          tooltip={dgettext("dashboard_calendar_settings", "Delete")}
          phx-click="show"
          phx-value-id={@integration.id}
          phx-target="#delete-calendar-modal"
        />
      </:end_actions>
    </IntegrationCard.integration_card>
    """
  end

  defp upgrade_tooltip("outlook"),
    do:
      dgettext(
        "dashboard_calendar_settings",
        "Allow Tymeslot to use calendars other people share with you"
      )

  defp upgrade_tooltip("google"),
    do: dgettext("dashboard_calendar_settings", "Upgrade Google Calendar permissions")

  # Google without write access cannot book at all, so its upgrade is a
  # warning. Outlook books into its own calendars either way; its upgrade only
  # widens what it can reach, so it is offered without alarm.
  defp upgrade_variant("google"), do: :warning
  defp upgrade_variant(_provider), do: :neutral

  # Always-visible reconnect control: oauth providers reauthorise the
  # integration through `reconnect_oauth`, everything else opens the CalDAV
  # reconnect modal.
  # `variant` picks the tile style: `:attention` when the integration needs
  # re-authentication or the system paused it, `:normal` otherwise (see
  # `reconnect_button_class/1`).
  attr :provider, :string, required: true
  attr :integration_id, :any, required: true
  attr :myself, :any, required: true
  attr :variant, :atom, values: [:normal, :attention], required: true

  defp reconnect_button(assigns) do
    assigns =
      assign(assigns,
        action: reconnect_action(assigns.provider, assigns.integration_id, assigns.myself),
        class: reconnect_button_class(assigns.variant),
        label_class: reconnect_label_class(assigns.variant)
      )

    ~H"""
    <button
      {@action}
      class={@class}
      aria-label={dgettext("dashboard_calendar_settings", "Reconnect integration")}
    >
      <.icon name="hero-arrow-path" class="w-4 h-4" /><span class={@label_class}>{dgettext(
        "dashboard_calendar_settings",
        "Reconnect"
      )}</span>
    </button>
    """
  end

  defp reconnect_action(provider, integration_id, myself) when provider in ["google", "outlook"],
    do: ["phx-click": "reconnect_oauth", "phx-value-id": integration_id, "phx-target": myself]

  defp reconnect_action(_provider, integration_id, _myself),
    do: [
      "phx-click": "show_reconnect",
      "phx-value-id": integration_id,
      "phx-target": "#caldav-reconnect-modal"
    ]

  # The promoted (:attention) style is the amber warning tile; the subtle
  # (:normal) one is the neutral tile.
  defp reconnect_button_class(:attention), do: Helpers.tile_class(:warning)

  defp reconnect_button_class(:normal),
    do: [Helpers.tile_class(:neutral), "max-sm:h-9 max-sm:w-9 max-sm:px-0 max-sm:py-0"]

  # On a phone the routine Reconnect shrinks to its icon so Manage calendars,
  # Reconnect and Delete share one row; a promoted Reconnect is the action the
  # owner has to take, so it keeps its label there too.
  defp reconnect_label_class(:attention), do: nil
  defp reconnect_label_class(:normal), do: "max-sm:sr-only"

  # Retrying resets the changes for the next sync to send, so it is offered
  # only while syncs run: not while the calendar waits to be reconnected or
  # is paused.
  defp retry_offered?(%{is_active: false}, _stuck), do: false

  defp retry_offered?(integration, stuck),
    do: stuck != nil and not SystemPause.awaiting_owner?(integration)

  @doc """
  Builds a one-line human summary for a calendar integration: account
  email, conflict-check coverage and booking target, dropping absent segments
  gracefully. When it last synced is the card's last-activity line instead.

  Only the OAuth providers record an account email, so a CalDAV-family row
  names its server instead; without it the line would identify neither the
  account nor the host it belongs to.
  """
  @spec calendar_summary(%{:provider => atom() | String.t() | nil, optional(atom()) => term()}) ::
          String.t()
  def calendar_summary(integration) do
    calendar_list = integration.calendar_list || []

    [
      integration.provider_account_email ||
        ConnectionLabels.server_label(Map.get(integration, :base_url)),
      conflict_segment(integration, calendar_list),
      booking_segment(integration)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end

  # Status-first badge mapping. Precedence lives in the canonical
  # `HealthCheck.attention_status/2` classifier; this just maps the atom to
  # the card's status tone/label.
  defp integration_status(integration, health) do
    case HealthCheck.attention_status(integration, health) do
      :paused -> {:neutral, dgettext("dashboard_calendar_settings", "Paused")}
      :needs_reauth -> {:warning, dgettext("dashboard_calendar_settings", "Reconnect")}
      :unhealthy -> {:warning, dgettext("dashboard_calendar_settings", "Connection issues")}
      :ok -> {:success, dgettext("dashboard_calendar_settings", "Healthy")}
    end
  end

  # A calendar the system paused is not checked; its card's notice says what
  # that does to the booking page.
  defp conflict_segment(%{paused_by_system_at: %DateTime{}}, _calendar_list), do: nil

  defp conflict_segment(%{is_active: true} = integration, calendar_list)
       when calendar_list != [] do
    blocking = Blocking.blocking_count(integration)

    # A mailbox read as a whole counts without being listed, so the total
    # is never below the calendars checked.
    dngettext(
      "dashboard_calendar_settings",
      "checks %{selected} of %{count} calendar for conflicts",
      "checks %{selected} of %{count} calendars for conflicts",
      max(length(calendar_list), blocking),
      selected: blocking
    )
  end

  defp conflict_segment(_integration, _calendar_list), do: nil

  # This is a display-only summary, so it only names a booking target once one
  # is set; see `Calendar.booking_target/1`, which follows the calendar bookings
  # are actually written to. A read-only target is a problem the user needs to
  # fix, not an absent one, so it is surfaced rather than dropped.
  #
  # No booking is written to a calendar the system paused, whichever one it
  # names; a subscription never took any.
  defp booking_segment(%{paused_by_system_at: %DateTime{}} = integration),
    do: if(BookingEligibility.bookable?(integration), do: nil, else: feed_segment(integration))

  defp booking_segment(integration) do
    case Calendar.booking_target(integration) do
      {:ok, calendar} ->
        dgettext("dashboard_calendar_settings", "books into %{calendar}",
          calendar: DisplayHelpers.extract_calendar_display_name(calendar)
        )

      {:read_only, _calendar} ->
        read_only_target_segment(integration)

      :none ->
        if BookingEligibility.bookable?(integration), do: nil, else: feed_segment(integration)
    end
  end

  # Two situations, two sentences, and the provider is what tells them apart.
  # A provider that is read-only by construction gets a plain description: a
  # subscribed feed never takes bookings, which is nothing to fix. The
  # warning below says "no longer", which is the right thing to tell someone
  # whose writable calendar has become read-only on the server and whose
  # bookings are now failing; saying it about a feed would report a breakage
  # where nothing has changed and nothing is wrong.
  defp read_only_target_segment(integration) do
    if BookingEligibility.bookable?(integration) do
      dgettext("dashboard_calendar_settings", "booking target can no longer accept bookings")
    else
      feed_segment(integration)
    end
  end

  # A feed set not to block keeps its stored `all_events_busy`, which has
  # nothing to act on, so whether it blocks is asked first.
  defp feed_segment(%{calendar_list: [%{blocks_availability: false} | _rest]}),
    do:
      dgettext(
        "dashboard_calendar_settings",
        "read-only, doesn't block time and takes no bookings"
      )

  defp feed_segment(%{all_events_busy: true}),
    do:
      dgettext(
        "dashboard_calendar_settings",
        "read-only, every event blocks time, also those marked free"
      )

  defp feed_segment(_integration),
    do: dgettext("dashboard_calendar_settings", "read-only, blocks time but takes no bookings")

  # The card's last-activity line; nothing for a connection never synced.
  # `last_external_sync_at` is what every sync worker stamps and what the
  # staleness banner reads. Whole sentences rather than "Last synced
  # %{time}" around a relative phrase, so each language words the time as
  # its own sentence needs.
  defp last_synced(%{last_external_sync_at: %DateTime{} = synced_at}) do
    case TimeAgo.since(synced_at) do
      :just_now ->
        dgettext("dashboard_calendar_settings", "Last synced just now")

      {:minutes, count} ->
        dngettext(
          "dashboard_calendar_settings",
          "Last synced %{count} minute ago",
          "Last synced %{count} minutes ago",
          count
        )

      {:hours, count} ->
        dngettext(
          "dashboard_calendar_settings",
          "Last synced %{count} hour ago",
          "Last synced %{count} hours ago",
          count
        )

      {:days, count} ->
        dngettext(
          "dashboard_calendar_settings",
          "Last synced %{count} day ago",
          "Last synced %{count} days ago",
          count
        )
    end
  end

  defp last_synced(_integration), do: nil
end
