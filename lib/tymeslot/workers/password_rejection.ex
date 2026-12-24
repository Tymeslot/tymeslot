defmodule Tymeslot.Workers.PasswordRejection do
  # Two cycles of the 15-minute sweep can end closer together than that, since
  # each waits in the queue for its own time.
  @counted_apart_seconds 10 * 60

  @moduledoc """
  Decides when a password calendar's sync worker believes that its server
  rejected the stored credentials: the CalDAV family's and Exchange's.

  A 401 or 403 always discards the cycle, since retrying it seconds later
  re-sends the same credentials to the same server. Whether it also flags the
  integration's `needs_reauth` field depends on how long the rejection has
  lasted: only the cycle that makes it
  `ReauthHandling.password_rejection_threshold/0` consecutive rejected cycles
  (three by default) flags; see that function for why one 401 is not believed.
  Any cycle that ends otherwise, a timeout or server error included, breaks
  the streak `HealthCheck.record_credential_rejection/3` counts, so a server
  recovering from an outage is not believed on its first stray 401 either.
  Only a cycle its host's open circuit breaker refused leaves the streak as it
  is: it asked the server nothing.

  Flagging on that one answer would be unrecoverable without the owner: the
  sweep stops scheduling a flagged integration, so the successful sync that
  would clear the flag (`Tymeslot.Workers.SyncHealth.record_outcome/2`) never
  comes. Below the threshold the cycle still counts toward the failed-sync
  badge like any other failure, and the next scheduled sync tries again; a
  credential that really was revoked is flagged a few cycles later.

  Cycles are counted once per #{div(@counted_apart_seconds, 60)} minutes, a little less than the
  sweep leaves between two: an owner pressing Refresh again and again starts a
  cycle each time, and three of them would otherwise fit into the one blip the
  count is there to outlast.

  A booking calendar the server refuses while it reads others is held to a
  count of its own, with its own message and cause: a 403 on it alone may be
  as brief, and flagging is as final. The one refusal is no evidence of the
  other, so going from either to the other starts the count again.

  Only sync cycles are counted. A write of a booking is retried within
  minutes, so a few refused writes would fit into one short outage; what such
  a write does instead is `Calendar.Management.settle_refused_write/1`'s.
  """

  require Logger

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.HealthCheck
  alias Tymeslot.Integrations.Shared.ReauthHandling
  alias Tymeslot.Workers.ReauthOutcome

  @rejections [:unauthorized, :forbidden]
  @counted [:booking_calendar_refused | @rejections]

  @doc "Whether `reason` is a server rejecting the stored credentials."
  defguard is_rejection(reason) when reason in @rejections

  @doc """
  Settles a cycle the server rejected the credentials of, or refused the
  booking calendar in: counts it, and flags the integration for reconnection
  once the rejection has lasted.

  ## Options

    * `:message`: what the owner is told with the flag, an untranslated msgid
      (see `ReauthOutcome.flag_for_reconnection/4`);
    * `:confirmed`: the discard reason of the cycle that flags;
    * `:unconfirmed`: the discard reason of one that does not yet. No
      `sync_error` is recorded with it: the sentence for a rejection asks the
      owner to reconnect, which one 401 does not justify;
    * `:cause`: why the integration is flagged, `:calendar_refused` for a
      refused calendar, `:rejected_credentials` unless given.
  """
  @spec settle(CalendarIntegrationSchema.t(), keyword()) ::
          {:discard, String.t()} | {:error, String.t()}
  def settle(%CalendarIntegrationSchema{} = integration, opts) do
    cause = Keyword.get(opts, :cause, :rejected_credentials)
    threshold = ReauthHandling.password_rejection_threshold()

    rejected_cycles =
      HealthCheck.record_credential_rejection(:calendar, integration,
        cause: cause,
        apart_seconds: @counted_apart_seconds
      )

    if rejected_cycles >= threshold do
      Logger.warning("Calendar sync refused; flagging for reauth",
        calendar_integration_id: integration.id,
        provider: integration.provider,
        cause: cause,
        rejected_cycles: rejected_cycles
      )

      ReauthOutcome.flag_for_reconnection(
        integration,
        Keyword.fetch!(opts, :message),
        Keyword.fetch!(opts, :confirmed),
        cause
      )
    else
      Logger.warning("Calendar sync refused; not flagging for reauth yet",
        calendar_integration_id: integration.id,
        provider: integration.provider,
        cause: cause,
        rejected_cycles: rejected_cycles,
        threshold: threshold
      )

      {:discard, Keyword.fetch!(opts, :unconfirmed)}
    end
  end

  @doc """
  Ends the run of rejections the threshold counts, for a cycle whose `result`
  is anything but one `settle/2` counts or an open breaker: a 401 after it
  starts a new run rather than confirming the old one.
  """
  @spec break_streak(CalendarIntegrationSchema.t(), term()) :: :ok
  def break_streak(_integration, {:error, reason})
      when reason in @counted or reason == :circuit_open,
      do: :ok

  def break_streak(_integration, {:error, {:meeting_type_calendar_refused, _path}}), do: :ok

  def break_streak(integration, _result),
    do: HealthCheck.clear_credential_rejections(:calendar, integration.id)
end
