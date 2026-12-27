defmodule Tymeslot.Integrations.Telemetry do
  @moduledoc """
  Telemetry instrumentation for integration operations.

  This module provides:
  - Telemetry event definitions for integration operations
  - Structured logging with correlation IDs
  - The lifecycle events of calendar and video integrations: connected,
    disconnected, reconnected, paused by the health check, flagged for
    reconnection, and the outcome of every calendar sync cycle
  - Calendar provider push notifications

  Every lifecycle event carries the integration `kind` and its `provider`
  and nothing that names a person or an integration. A provider that is not
  one of the known providers is tagged `:other`, so a stray value never
  becomes a series of its own. `connected/2` is the exception to the atom
  convention: it carries the provider as its stored name, as the calendar
  event always has.
  """

  require Logger

  alias Tymeslot.Integrations.Calendar.ProviderConfig, as: CalendarProviderConfig
  alias Tymeslot.Integrations.Shared.IntegrationTypes
  alias Tymeslot.Integrations.Video.ProviderConfig, as: VideoProviderConfig

  @typedoc "Which kind of integration an event is about."
  @type kind :: IntegrationTypes.kind()

  @typedoc "A known provider of the event's kind, or `:other`."
  @type provider :: atom()

  @typedoc "What made the daily sweep pause an integration."
  @type pause_trigger :: :sustained_hard_failures | :prolonged_unhealthy | :both

  @typedoc """
  Why an integration needs reconnecting: a `t:Tymeslot.Integrations.Shared.ReauthHandling.cause/0`,
  a failure a sync worker or a booking write met (`:calendar_gone`,
  `:calendar_refused`, `:calendar_disabled`, `:no_calendar`, `:no_mailbox`,
  `:missing_scope`, `:write_unauthorized`), or `:other` for a flag raised without one.
  """
  @type reauth_cause ::
          :credentials_undecryptable
          | :expired_grant
          | :rejected_credentials
          | :refused_api_key
          | :rejected_subscription_url
          | :calendar_gone
          | :calendar_refused
          | :calendar_disabled
          | :no_calendar
          | :no_mailbox
          | :missing_scope
          | :write_unauthorized
          | :other

  @typedoc """
  How one calendar sync cycle ended. `:completed_with_notice` is a cycle that
  finished with something for the owner to read; the others are the verdicts
  of `Tymeslot.Workers.CalendarSyncJob`.
  """
  @type sync_outcome ::
          :ok
          | :completed_with_notice
          | :snoozed
          | :error
          | :discarded
          | :integration_gone
          | :needs_reencryption
          | :provider_mismatch
          | :account_changed
          | :other

  @kinds [:calendar, :video]
  @pause_triggers [:sustained_hard_failures, :prolonged_unhealthy, :both]
  @reauth_causes [
    :credentials_undecryptable,
    :expired_grant,
    :rejected_credentials,
    :refused_api_key,
    :rejected_subscription_url,
    :calendar_gone,
    :calendar_refused,
    :calendar_disabled,
    :no_calendar,
    :no_mailbox,
    :missing_scope,
    :write_unauthorized
  ]
  @sync_outcomes [
    :ok,
    :completed_with_notice,
    :snoozed,
    :error,
    :discarded,
    :integration_gone,
    :needs_reencryption,
    :provider_mismatch,
    :account_changed,
    :other
  ]
  @push_providers [:google, :outlook]
  @push_types [:notification, :lifecycle]
  @push_results [:accepted, :rejected]

  @doc "Every `t:reauth_cause/0`."
  @spec reauth_causes() :: [reauth_cause()]
  def reauth_causes, do: @reauth_causes ++ [:other]

  @doc """
  List of all telemetry events emitted by the integrations system.
  """
  @spec events() :: [[atom()]]
  def events do
    [
      # Health checks
      [:tymeslot, :integration, :health_check]
    ]
  end

  @doc """
  Emits `[:tymeslot, kind, :connected]` for a newly connected integration.
  `provider` is the stored provider name of the integration.
  """
  @spec connected(kind(), String.t()) :: :ok
  def connected(kind, provider) when kind in @kinds and is_binary(provider) do
    :telemetry.execute([:tymeslot, kind, :connected], %{count: 1}, %{
      provider: kind |> provider_tag(provider) |> Atom.to_string()
    })
  end

  @doc """
  Emits `[:tymeslot, :integration, :disconnected]` for an integration its
  owner or its provider removed.
  """
  @spec disconnected(kind(), String.t()) :: :ok
  def disconnected(kind, provider) when kind in @kinds,
    do: lifecycle(:disconnected, kind, provider)

  @doc """
  Emits `[:tymeslot, :integration, :reconnected]` for an integration whose
  credentials were proven again.
  """
  @spec reconnected(kind(), String.t()) :: :ok
  def reconnected(kind, provider) when kind in @kinds,
    do: lifecycle(:reconnected, kind, provider)

  @doc """
  Emits `[:tymeslot, :integration, :auto_paused]` for an integration the
  health check paused, with the `trigger` that made it pausable.
  """
  @spec auto_paused(kind(), String.t(), pause_trigger()) :: :ok
  def auto_paused(kind, provider, trigger) when kind in @kinds and trigger in @pause_triggers,
    do: lifecycle(:auto_paused, kind, provider, %{trigger: trigger})

  @doc """
  Emits `[:tymeslot, :integration, :reauth_required]` for an integration newly
  flagged for reconnection. A `cause` outside the known set is `:other`.
  """
  @spec reauth_required(kind(), String.t(), reauth_cause()) :: :ok
  def reauth_required(kind, provider, cause) when kind in @kinds do
    cause = if cause in @reauth_causes, do: cause, else: :other
    lifecycle(:reauth_required, kind, provider, %{cause: cause})
  end

  @doc """
  Emits `[:tymeslot, :integration, :encryption_key_missing]` for credentials
  that cannot be read because their encryption key is not in the keyring.
  """
  @spec encryption_key_missing(kind(), String.t()) :: :ok
  def encryption_key_missing(kind, provider) when kind in @kinds,
    do: lifecycle(:encryption_key_missing, kind, provider)

  defp lifecycle(action, kind, provider, extra \\ %{}) do
    :telemetry.execute(
      [:tymeslot, :integration, action],
      %{count: 1},
      Map.merge(%{kind: kind, provider: provider_tag(kind, provider)}, extra)
    )
  end

  @doc """
  Times a calendar sync cycle as the span `[:tymeslot, :calendar, :sync]`.

  `fun` returns `{result, provider, outcome}`: what to hand back, the stored
  provider name of the integration (`nil` when the cycle never found one) and
  how the cycle ended. The stop event carries `provider` (`:none` for `nil`)
  and `outcome`, which is `:other` for a verdict outside the known set, so a
  telemetry slip never fails the job being timed.
  """
  @spec calendar_sync((-> {result, String.t() | nil, sync_outcome()})) :: result
        when result: term()
  def calendar_sync(fun) when is_function(fun, 0) do
    :telemetry.span([:tymeslot, :calendar, :sync], %{}, fn ->
      {result, provider, outcome} = fun.()
      outcome = if outcome in @sync_outcomes, do: outcome, else: :other
      {result, %{provider: sync_provider(provider), outcome: outcome}}
    end)
  end

  defp sync_provider(nil), do: :none
  defp sync_provider(provider), do: provider_tag(:calendar, provider)

  @doc """
  Emits `[:tymeslot, :calendar, :push_received]` for a calendar provider push
  notification: whether it was `:accepted` and led to work, or `:rejected`.
  """
  @spec push_received(:google | :outlook, :notification | :lifecycle, :accepted | :rejected) ::
          :ok
  def push_received(provider, type, result)
      when provider in @push_providers and type in @push_types and result in @push_results do
    :telemetry.execute([:tymeslot, :calendar, :push_received], %{count: 1}, %{
      provider: provider,
      type: type,
      result: result
    })
  end

  # The known provider a stored name or atom stands for, `:other` for anything
  # else.
  defp provider_tag(:calendar, provider), do: known(CalendarProviderConfig.parse_known(provider))
  defp provider_tag(:video, provider), do: known(VideoProviderConfig.parse_known(provider))

  defp known({:ok, provider}), do: provider
  defp known({:error, :unknown}), do: :other

  @doc """
  Attaches default handlers for logging telemetry events.
  """
  @spec attach_default_handlers() :: :ok | {:error, :already_exists}
  def attach_default_handlers do
    :telemetry.attach_many(
      "tymeslot-integration-logger",
      events(),
      &__MODULE__.handle_event/4,
      nil
    )
  end

  @doc """
  Public handler for telemetry events.
  Used by the telemetry system via module-qualified function reference.
  """
  @spec handle_event([atom()], map(), map(), any()) :: :ok
  def handle_event(event, measurements, metadata, _config) do
    # Debug only: a failed probe is already logged once, as a warning with its
    # integration and provider, by `HealthCheck.ErrorAnalysis`.
    Logger.debug(fn -> format_log_message(event, measurements, metadata) end, metadata)
    :ok
  end

  defp format_log_message(event, measurements, metadata) do
    event_name = Enum.join(event, ".")
    base_message = format_event_message(event, measurements, metadata, event_name)

    context = format_metadata(metadata)

    if map_size(context) > 0 do
      "#{base_message} | #{inspect(context)}"
    else
      base_message
    end
  end

  defp format_event_message(
         [:tymeslot, :integration, :health_check],
         measurements,
         metadata,
         _event_name
       ) do
    status = if metadata.success, do: "passed", else: "failed"
    "Health check: #{metadata.provider} - #{status} (#{measurements.duration}ms)"
  end

  defp format_event_message(_event, _measurements, _metadata, event_name) do
    "Event: #{event_name}"
  end

  defp format_metadata(metadata) do
    Enum.into(
      Enum.filter(Map.drop(metadata, [:correlation_id, :operation, :provider]), fn {_key, v} ->
        v != nil
      end),
      %{}
    )
  end
end
