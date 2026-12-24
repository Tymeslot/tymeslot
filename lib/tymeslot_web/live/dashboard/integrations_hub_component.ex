defmodule TymeslotWeb.Dashboard.IntegrationsHubComponent do
  @moduledoc "Unified integrations dashboard: Calendars, Video, Payments tabs."
  use TymeslotWeb, :live_component
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Calendar
  alias Tymeslot.Integrations.Calendar.SystemPause
  alias Tymeslot.Integrations.HealthCheck
  alias Tymeslot.Integrations.Video
  alias Tymeslot.MeetingPayments
  alias TymeslotWeb.Components.Dashboard.Integrations.Shared.UIComponents
  alias TymeslotWeb.Dashboard.CalendarSettingsComponent
  alias TymeslotWeb.Dashboard.PaymentsSettingsComponent
  alias TymeslotWeb.Dashboard.VideoSettingsComponent
  alias TymeslotWeb.Helpers.FeaturePlaceholders

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    # `payments_allowed` is computed once at mount by `DashboardInitHook`
    # through `Features.meeting_payments_allowed?/1`, so the hub reuses it
    # rather than re-checking the feature here.
    payments_allowed? = Map.get(assigns, :payments_allowed, false)
    socket = assign(socket, assigns)
    user_id = socket.assigns.current_user.id
    payments_access = MeetingPayments.payments_access(user_id, payments_allowed?)
    payments_placeholder = payments_placeholder(payments_access, user_id)
    payments_tab? = payments_access != :none or payments_placeholder != nil

    calendars = Calendar.list_integrations(user_id)
    videos = Video.list_integrations(user_id)
    health_states = HealthCheck.health_states_for_user(user_id)
    stuck_changes = Calendar.stuck_changes(user_id)
    connect_account = load_connect_account(payments_access, user_id)
    payment_state = payment_attention_state(payments_access, connect_account)

    # A single attention list drives both the aggregated banner and the
    # per-tab status dots — one source of truth for "what needs attention".
    attention = attention_items(calendars, videos, health_states, stuck_changes, payment_state)

    {:ok,
     socket
     |> assign(:tabs, build_tabs(calendars, videos, attention, payments_tab?))
     |> assign(:attention, attention)
     # Handed down to the active tab's child component so it can reuse this
     # data instead of re-querying it in its own `update/2` — see the
     # `integrations`/`health_states`/`connect_account` props below.
     |> assign(:calendars, calendars)
     |> assign(:videos, videos)
     |> assign(:health_states, health_states)
     |> assign(:stuck_changes, stuck_changes)
     |> assign(:connect_account, connect_account)
     |> assign(:payments_access, payments_access)
     |> assign(:payments_placeholder, payments_placeholder)
     |> assign(:active_tab, parse_tab(assigns[:params], payments_tab?))}
  end

  # ── Summary data loading ──────────────────────────────────────────

  defp load_connect_account(:none, _user_id), do: nil

  defp load_connect_account(_payments_access, user_id),
    do: MeetingPayments.get_connect_account_for_user(user_id)

  # A host with no payments screen of their own is shown what an upgrade would
  # give them, where the deployment has registered something to show.
  defp payments_placeholder(:none, user_id), do: FeaturePlaceholders.meeting_payments(user_id)
  defp payments_placeholder(_payments_access, _user_id), do: nil

  # The account's onboarding and currency problems are about taking
  # payments, which a host settling up without access cannot do, so only
  # full access turns them into attention items. A restricted account can
  # also block the refunds the host still owes, so it is raised for both.
  defp payment_attention_state(:full, connect_account),
    do: MeetingPayments.connect_display_state(connect_account)

  defp payment_attention_state(_payments_access, connect_account) do
    case MeetingPayments.connect_display_state(connect_account) do
      :restricted -> :restricted
      _setup_only -> :not_connected
    end
  end

  # ── Tabs ──────────────────────────────────────────────────────────

  defp build_tabs(calendars, videos, attention, payments_tab?) do
    [
      tab(:calendars, dgettext("dashboard_integrations", "Calendars"), calendars, attention),
      tab(:video, dgettext("dashboard_integrations", "Video"), videos, attention)
    ] ++ payments_tab(payments_tab?, attention)
  end

  defp payments_tab(false, _attention), do: []

  defp payments_tab(true, attention),
    do: [tab(:payments, dgettext("dashboard_integrations", "Payments"), nil, attention)]

  # Each tab is a link to its own URL, carrying a count of what is connected
  # and, when something in it needs attention, a dot in the same tone as the
  # status pills on its rows.
  defp tab(id, label, integrations, attention) do
    status = worst_status(for i <- attention, i.tab == id, do: i)

    %{
      id: id,
      label: label,
      patch: ~p"/dashboard/integrations?tab=#{id}",
      count: count_badge(integrations),
      status: if(status != :ok, do: UIComponents.status_tone(status)),
      status_label: if(status != :ok, do: status_hint(status))
    }
  end

  defp status_hint(status),
    do:
      dgettext("dashboard_integrations", "%{status} - needs attention",
        status: status_word(status)
      )

  defp status_word(:warning), do: dgettext("dashboard_integrations", "Warning")
  defp status_word(:error), do: dgettext("dashboard_integrations", "Error")

  # A `0` badge is noise; only show a count once at least one is connected.
  defp count_badge(nil), do: nil
  defp count_badge([]), do: nil
  defp count_badge(list), do: length(list)

  # ── Attention aggregation ─────────────────────────────────────────

  defp attention_items(calendars, videos, health_states, stuck_changes, payment_state) do
    # Each item records the connection it is about, so the banner counts
    # connections, however many items one of them has.
    items =
      integration_attention(calendars, health_states.calendar, stuck_changes, :calendars) ++
        integration_attention(videos, health_states.video, %{}, :video) ++
        Enum.map(payment_attention(payment_state), &Map.put(&1, :source, :payments))

    Enum.sort_by(items, &severity_rank(&1.severity))
  end

  defp integration_attention(integrations, health_states, stuck_changes, tab) do
    Enum.flat_map(integrations, fn integration ->
      integration
      |> attention_for(health_states, stuck_changes, tab)
      |> Enum.map(&Map.put(&1, :source, {tab, integration.id}))
    end)
  end

  # Delegates precedence to the classifiers the per-row badges use
  # (`attention_status/3` below), so the two can never drift.
  defp attention_for(integration, health_states, stuck_changes, tab) do
    health = Map.get(health_states, integration.id)

    # Removed calendars are listed whatever the connection's state, since
    # the owner dismisses them from the card and must see what that clears.
    connection_attention(integration, health, stuck_changes, tab) ++
      removed_attention(integration, tab)
  end

  defp attention_status(:video, integration, health),
    do: Video.attention_status(integration, health)

  defp attention_status(:calendars, integration, health),
    do: HealthCheck.attention_status(integration, health)

  defp connection_attention(integration, health, stuck_changes, tab) do
    case attention_status(tab, integration, health) do
      :needs_reauth ->
        [
          %{
            tab: tab,
            severity: :warning,
            message:
              dgettext("dashboard_integrations", "%{name} needs reconnecting.",
                name: integration.name
              )
          }
        ]

      :unhealthy ->
        [
          %{
            tab: tab,
            severity: :warning,
            message:
              dgettext("dashboard_integrations", "%{name} stopped syncing.",
                name: integration.name
              )
          }
        ]

      # The provider accepts the connection but refuses its rooms.
      :rooms_refused ->
        [
          %{
            tab: tab,
            severity: :warning,
            message:
              dgettext("dashboard_integrations", "%{name}: new bookings get no video link.",
                name: integration.name
              )
          }
        ]

      # The same sentence as the notice on the integration's card.
      :meeting_link_invalid ->
        [
          %{
            tab: tab,
            severity: :warning,
            message:
              dgettext(
                "dashboard_video",
                "The meeting link placeholder is invalid, so all bookings currently share one room. Edit the integration to fix it."
              )
          }
        ]

      :ok ->
        stuck_attention(Map.get(stuck_changes, integration.id), integration, tab)

      :paused ->
        paused_attention(integration, tab)
    end
  end

  # One the owner switched off themselves is no news to them; one the system
  # paused is, until they act on it.
  defp paused_attention(integration, tab) do
    if SystemPause.paused?(integration),
      do: [
        %{
          tab: tab,
          severity: :warning,
          message:
            dgettext("dashboard_integrations", "%{name} is paused after repeated failures.",
              name: integration.name
            )
        }
      ],
      else: []
  end

  # CalDAV changes made in Tymeslot that the server kept refusing are no
  # longer sent (`Calendar.stuck_changes/1`), so the calendar differs from the
  # grid until the owner retries them from the calendar's card. Listed only
  # for an integration with nothing worse to report: a paused one or one
  # waiting to be reconnected gets its own line, and its card offers no
  # retry until that is resolved.
  defp stuck_attention(nil, _integration, _tab), do: []

  defp stuck_attention(%{count: count}, integration, tab),
    do: [
      %{
        tab: tab,
        severity: :warning,
        message:
          dngettext(
            "dashboard_integrations",
            "%{name}: 1 change made here was not saved to the calendar.",
            "%{name}: %{count} changes made here were not saved to the calendar.",
            count,
            name: integration.name
          )
      }
    ]

  # A calendar the server stopped listing, until its owner dismisses the
  # notice on the calendar's card. Only calendar integrations record them.
  defp removed_attention(%{removed_calendars: [%{name: calendar}]} = integration, tab),
    do: [
      %{
        tab: tab,
        severity: :warning,
        message:
          dgettext(
            "dashboard_integrations",
            "%{name}: “%{calendar}” is no longer on your calendar server, so Tymeslot has stopped using it.",
            name: integration.name,
            calendar: calendar
          )
      }
    ]

  defp removed_attention(%{removed_calendars: [_first | _rest] = removed} = integration, tab),
    do: [
      %{
        tab: tab,
        severity: :warning,
        message:
          dngettext(
            "dashboard_integrations",
            "%{name}: %{count} calendar is no longer on your calendar server, so Tymeslot has stopped using it.",
            "%{name}: %{count} calendars are no longer on your calendar server, so Tymeslot has stopped using them.",
            length(removed),
            name: integration.name
          )
      }
    ]

  defp removed_attention(_integration, _tab), do: []

  defp payment_attention(:restricted),
    do: [
      %{
        tab: :payments,
        severity: :error,
        message: dgettext("dashboard_integrations", "Your Stripe account is restricted.")
      }
    ]

  defp payment_attention(:unsupported_currency),
    do: [
      %{
        tab: :payments,
        severity: :warning,
        message:
          dgettext(
            "dashboard_integrations",
            "Your Stripe account's currency is not supported. Choose another to take payments."
          )
      }
    ]

  defp payment_attention(:pending_review),
    do: [
      %{
        tab: :payments,
        severity: :warning,
        message: dgettext("dashboard_integrations", "Stripe is still reviewing your account.")
      }
    ]

  defp payment_attention(:incomplete),
    do: [
      %{
        tab: :payments,
        severity: :warning,
        message:
          dgettext("dashboard_integrations", "Finish connecting Stripe to accept payments.")
      }
    ]

  defp payment_attention(_state), do: []

  defp severity_rank(:error), do: 0
  defp severity_rank(:warning), do: 1

  # `:ok` for an empty list keeps the tab dot hidden; the banner only renders
  # for a non-empty list, so it always receives a valid `:warning`/`:error`.
  defp worst_status([]), do: :ok

  defp worst_status(items) do
    if Enum.any?(items, &(&1.severity == :error)), do: :error, else: :warning
  end

  # Items are sorted worst-first, so the head carries the target tab.
  defp attention_headline(attention) do
    count = attention |> Enum.uniq_by(& &1.source) |> length()

    dngettext(
      "dashboard_integrations",
      "%{count} connection needs attention - %{message}",
      "%{count} connections need attention - %{message}",
      count,
      count: count,
      message: hd(attention).message
    )
  end

  @tab_params ~w(calendars video payments)

  @doc """
  The `?tab=` values the hub opens a tab for. Any other value opens the
  Calendars tab, so a link carrying a misspelt one lands there unannounced.
  """
  @spec tab_params() :: [String.t()]
  def tab_params, do: @tab_params

  # `?tab=payments` is only honoured when the host has a payments tab;
  # otherwise it falls back to calendars rather than rendering a gated tab.
  defp parse_tab(%{"tab" => "payments"}, false), do: :calendars

  defp parse_tab(%{"tab" => tab}, _payments_tab?) when tab in @tab_params,
    do: String.to_existing_atom(tab)

  defp parse_tab(_params, _payments_tab?), do: :calendars

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id="integrations-hub">
      <.dashboard_page icon="hero-puzzle-piece" title={dgettext("dashboard_common", "Integrations")}>
        <%!--
        Aggregated attention banner: one line summarising the worst issue
        across all categories, with a jump link to the offending tab. Rendered
        only when something actually needs attention.
      --%>
        <.info_box :if={@attention != []} variant={worst_status(@attention)}>
          {attention_headline(@attention)}
          <.link
            patch={~p"/dashboard/integrations?tab=#{hd(@attention).tab}"}
            class="font-semibold underline hover:no-underline"
          >
            {dgettext("dashboard_integrations", "Review")}
          </.link>
        </.info_box>

        <.tab_bar
          id="integrations-tabs"
          active_tab={@active_tab}
          tabs={@tabs}
          aria_label={dgettext("dashboard_integrations", "Integration categories")}
        />
        <div data-tab-panel={@active_tab}>
          <.live_component
            :if={@active_tab == :calendars}
            module={CalendarSettingsComponent}
            id="calendar-settings"
            current_user={@current_user}
            session_token={@session_token}
            integration_status={@integration_status}
            client_ip={@client_ip}
            user_agent={@user_agent}
            integrations={@calendars}
            health_states={@health_states.calendar}
            stuck_changes={@stuck_changes}
          />
          <.live_component
            :if={@active_tab == :video}
            module={VideoSettingsComponent}
            id="video-settings"
            current_user={@current_user}
            session_token={@session_token}
            integration_status={@integration_status}
            client_ip={@client_ip}
            user_agent={@user_agent}
            integrations={@videos}
            health_states={@health_states.video}
          />
          <.live_component
            :if={@active_tab == :payments and @payments_placeholder != nil}
            module={@payments_placeholder}
            id="payments-upgrade"
            feature={:meeting_payments}
            current_user={@current_user}
          />
          <.live_component
            :if={@active_tab == :payments and @payments_placeholder == nil}
            module={PaymentsSettingsComponent}
            id="payments-settings"
            current_user={@current_user}
            session_token={@session_token}
            profile={@profile}
            time_format={@time_format}
            connect_account={@connect_account}
            payments_access={@payments_access}
          />
        </div>
      </.dashboard_page>
    </div>
    """
  end
end
