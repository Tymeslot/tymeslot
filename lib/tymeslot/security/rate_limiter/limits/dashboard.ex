defmodule Tymeslot.Security.RateLimiter.Limits.Dashboard do
  @moduledoc """
  The rate limits for the dashboard's write actions, per organiser: webhooks,
  integrations, calendar edits, availability, meeting types, polls, uploads,
  theme and embed settings, the SMTP test send, payments, the meeting
  actions, and the organiser's sending budget with the per-address limit that
  goes with it.
  """

  @behaviour Tymeslot.Security.RateLimiter.Limits.Area

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.AppEnv
  alias Tymeslot.Security.RateLimiter.Limits
  alias Tymeslot.Security.RateLimiter.Limits.Area

  @minute 60_000
  @hour 60 * @minute
  @day 24 * @hour

  @payment_limits Application.compile_env(:tymeslot, :payment_rate_limits, [])

  # The account standings `config :tymeslot, :sending_budget` has a budget for.
  @typep standing :: :new | :established | :trusted

  # Invitations to addresses the organiser chooses, counted per address
  # (`Tymeslot.AccountLimits.SendingBudget`), with one entry per account standing
  # for the account's budget and one for each address's. The entries of each
  # kind share their prefix and labels, so an account whose standing changes
  # keeps what it has already spent, and an address's count is the same
  # whoever reads it. Their tiers are read from
  # `config :tymeslot, :sending_budget` as they are used, so runtime config
  # can change them.

  @doc false
  @spec sending_tiers(standing()) :: [Limits.tier()]
  def sending_tiers(standing), do: budget_tiers(standing, :per_hour, :per_day)

  @doc false
  @spec recipient_tiers(standing()) :: [Limits.tier()]
  def recipient_tiers(standing),
    do: budget_tiers(standing, :per_recipient_hour, :per_recipient_day)

  defp budget_tiers(standing, hour_key, day_key) do
    budget = :tymeslot |> AppEnv.get_env(:sending_budget) |> Keyword.fetch!(standing)

    [
      {"1h", Keyword.fetch!(budget, hour_key), @hour},
      {"1d", Keyword.fetch!(budget, day_key), @day}
    ]
  end

  @limits %{
    # Contact suggestions (`Tymeslot.Contacts`): one request per pause in
    # typing, each of which may reach the host's address book servers.
    contact_search: [
      prefix: "contact_search",
      scope: :user,
      limit: 120,
      window_ms: @minute,
      operation: "contact search",
      log: false
    ],
    webhook_write: [
      prefix: "webhook_write",
      scope: :user,
      limit: 30,
      window_ms: 30 * @minute,
      operation: "webhook write"
    ],
    webhook_test: [
      prefix: "webhook_test",
      scope: :user,
      limit: 30,
      window_ms: 5 * @minute,
      operation: "webhook test"
    ],
    webhook_token_regen: [
      prefix: "webhook_token_regen",
      scope: :user,
      limit: 10,
      window_ms: @hour,
      operation: "webhook token regeneration"
    ],
    # The webhook form, keyed per actor (`"user:<id>"` or `"ip:<source>"`) so
    # that one organiser can never spend another's budget. Validation fires
    # on every keystroke, so it has a wider budget than the save.
    webhook_form: [
      prefix: "webhook_form",
      scope: :key,
      limit: 60,
      window_ms: @minute,
      operation: "webhook form",
      log: false
    ],
    webhook_form_validate: [
      prefix: "webhook_form_validate",
      scope: :key,
      limit: 180,
      window_ms: @minute,
      operation: "webhook form validation",
      log: false
    ],
    calendar_refresh: [
      prefix: "calendar_refresh",
      scope: :user,
      limit: 10,
      window_ms: 10 * @minute,
      operation: "calendar refresh"
    ],
    integration_write: [
      prefix: "integration_write",
      scope: :user,
      limit: 30,
      window_ms: 30 * @minute,
      operation: "integration write"
    ],
    # How an integration is presented (its name and event colour): one column
    # on a row the user owns, driven by a swatch grid where clicking through
    # colours is how the control is meant to be used. It would exhaust the
    # connection-sized `:integration_write` budget in under a minute.
    integration_appearance: [
      prefix: "integration_appearance",
      scope: :user,
      limit: 150,
      window_ms: 30 * @minute,
      operation: "integration appearance"
    ],
    # Which of a connection's calendars are used and which block: a local
    # setting, written without a call to the provider, that an organiser sets
    # one calendar at a time while setting a connection up. Kept apart from
    # `:integration_write`, which creating and deleting connections share,
    # and from `:calendar_refresh`, which meters calls to the provider.
    calendar_selection: [
      prefix: "calendar_selection",
      scope: :user,
      limit: 150,
      window_ms: 30 * @minute,
      operation: "calendar selection"
    ],
    # Deliberately the loosest dashboard budget. Toggling a calendar is a view
    # control an organiser may click repeatedly while scanning a busy week:
    # 300 in ten minutes is one click every two seconds for the whole window.
    # It exists to stop a script hammering the write, not to cap normal use.
    calendar_visibility: [
      prefix: "calendar_visibility",
      scope: :user,
      limit: 300,
      window_ms: 10 * @minute,
      operation: "calendar visibility"
    ],
    calendar_event_edit: [
      prefix: "calendar_event_edit",
      scope: :user,
      limit: 30,
      window_ms: 5 * @minute,
      operation: "calendar event edit"
    ],
    calendar_ics_import: [
      prefix: "calendar_ics_import",
      scope: :user,
      limit: 5,
      window_ms: @hour,
      operation: "calendar ics import"
    ],
    # Reading a file to plan its import, which each file picked and each
    # cutoff tried does; far more work than its size suggests.
    calendar_ics_read: [
      prefix: "calendar_ics_read",
      scope: :user,
      limit: 30,
      window_ms: @hour,
      operation: "calendar ics read"
    ],
    calendar_event_move: [
      prefix: "calendar_event_move",
      scope: :user,
      tiers: [
        {"1m", 3, @minute},
        {"5m", 5, 5 * @minute},
        {"1h", 15, @hour},
        {"1d", 30, @day}
      ],
      operation: "calendar event move",
      action: dgettext_noop("errors", "calendar event moves")
    ],
    meeting_type_write: [
      prefix: "meeting_type_write",
      scope: :user,
      limit: 60,
      window_ms: 30 * @minute,
      operation: "meeting type write"
    ],
    # New polls and drafts, charged once the submission is valid
    # (`Tymeslot.Polls.Creation`).
    poll_create: [
      prefix: "poll_create",
      scope: :user,
      tiers: [{"10m", 20, 10 * @minute}, {"1d", 100, @day}],
      operation: "poll creation",
      action: dgettext_noop("errors", "new polls")
    ],
    meeting_type_autosave: [
      prefix: "meeting_type_autosave",
      scope: :user,
      limit: 600,
      window_ms: 30 * @minute,
      operation: "meeting type autosave"
    ],
    meeting_filter: [
      prefix: "meeting_filter",
      scope: :user,
      limit: 100,
      window_ms: 5 * @minute,
      operation: "meeting filter"
    ],
    avatar_upload: [
      prefix: "avatar_upload",
      scope: :user,
      limit: 20,
      window_ms: @hour,
      operation: "avatar upload"
    ],
    # Shared across every theme upload field: video encoding is the
    # expensive part, and a budget per field would multiply the ceiling.
    theme_upload: [
      prefix: "theme_upload",
      scope: :user,
      limit: 5,
      window_ms: 10 * @minute,
      operation: "theme asset upload",
      log: false
    ],
    theme_customization: [
      prefix: "theme_customization",
      scope: :user,
      limit: 150,
      window_ms: 5 * @minute,
      operation: "theme customization"
    ],
    embed_domain_update: [
      prefix: "embed_domain_update",
      scope: :user,
      limit: 10,
      window_ms: @hour,
      operation: "embed domain update"
    ],
    dashboard_cancel: [
      prefix: "dashboard_cancel",
      scope: :user,
      limit: 20,
      window_ms: 10 * @minute,
      operation: "meeting cancellation"
    ],
    dashboard_reschedule: [
      prefix: "dashboard_reschedule",
      scope: :user,
      limit: 20,
      window_ms: 10 * @minute,
      operation: "reschedule request",
      action: dgettext_noop("errors", "meeting moves")
    ],
    # The dashboard's answer to a booking request; the emailed link's answer is
    # `:meeting_approval`, keyed on the client.
    dashboard_meeting_approval: [
      prefix: "dashboard_meeting_approval",
      scope: :user,
      limit: 20,
      window_ms: 10 * @minute,
      operation: "booking request answer"
    ],
    sending_budget_new: [
      prefix: "sending_budget:user",
      scope: :user,
      tiers: {__MODULE__, :sending_tiers, [:new]},
      operation: "sending budget"
    ],
    sending_budget_established: [
      prefix: "sending_budget:user",
      scope: :user,
      tiers: {__MODULE__, :sending_tiers, [:established]},
      operation: "sending budget"
    ],
    sending_budget_trusted: [
      prefix: "sending_budget:user",
      scope: :user,
      tiers: {__MODULE__, :sending_tiers, [:trusted]},
      operation: "sending budget"
    ],
    # The idea of `booking_recipient` for these invitations: one address
    # receives only so many, whoever sends them. Keyed on the address.
    first_contact_recipient_new: [
      prefix: "first_contact_recipient",
      scope: :email,
      tiers: {__MODULE__, :recipient_tiers, [:new]},
      operation: "first-contact email"
    ],
    first_contact_recipient_established: [
      prefix: "first_contact_recipient",
      scope: :email,
      tiers: {__MODULE__, :recipient_tiers, [:established]},
      operation: "first-contact email"
    ],
    first_contact_recipient_trusted: [
      prefix: "first_contact_recipient",
      scope: :email,
      tiers: {__MODULE__, :recipient_tiers, [:trusted]},
      operation: "first-contact email"
    ],
    dashboard_add_guests: [
      prefix: "dashboard_add_guests",
      scope: :user,
      limit: 10,
      window_ms: 10 * @minute,
      operation: "guest invitation"
    ],
    dashboard_quick_add_meeting: [
      prefix: "dashboard_quick_add_meeting",
      scope: :user,
      limit: 10,
      window_ms: 10 * @minute,
      operation: "quick add meeting"
    ],
    # Each check is a Stripe API call made on the host's behalf.
    connect_status_check: [
      prefix: "connect_status_check",
      scope: :user,
      limit: 10,
      window_ms: 10 * @minute,
      operation: "Stripe account status check",
      action: dgettext_noop("errors", "Stripe account checks")
    ],
    # SMTP tests open an arbitrary public relay and send a message.
    # Charge the verified owner before connecting, including failures.
    custom_sender_test: [
      prefix: "custom_sender_test:user",
      scope: :user,
      limit: 5,
      window_ms: 10 * @minute,
      operation: "SMTP test send",
      log: false
    ],
    payment_initiation: [
      prefix: "payment_initiation:user",
      scope: :user,
      limit: Keyword.get(@payment_limits, :max_attempts, 5),
      window_ms: Keyword.get(@payment_limits, :window_ms, 10 * @minute),
      operation: "payment initiation",
      log: false
    ],
    # Keyed on the schedule being edited.
    availability_add_break: [
      prefix: "availability:add_break",
      scope: :key,
      limit: 8,
      window_ms: @minute,
      operation: "availability break",
      log: false
    ],
    availability_quick_break: [
      prefix: "availability:quick_break",
      scope: :key,
      limit: 8,
      window_ms: @minute,
      operation: "availability quick break",
      log: false
    ],
    availability_update_hours: [
      prefix: "availability:update_hours",
      scope: :key,
      limit: 10,
      window_ms: 10_000,
      operation: "availability hours update",
      log: false
    ]
  }

  @impl Area
  def limits, do: @limits
end
