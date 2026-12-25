defmodule Tymeslot.Integrations.Calendar.CalDAV.Errors do
  @moduledoc """
  Interpretation of CalDAV failures: what to tell the account owner, and
  whether another attempt could possibly succeed.

  The error *vocabulary* itself is `t:Tymeslot.Integrations.Calendar.CalDAV.Base.error_reason/0`;
  this module is the behaviour layered over it. Keeping the two apart means the
  transport layer can name a failure without depending on how it is worded or
  on any retry policy.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Calendar.CalDAV.Base
  alias Tymeslot.Integrations.Shared.StoredReason

  @doc """
  Turns an `t:Base.error_reason/0` into a sentence safe to show the account owner.

  One clause per `Base.error_reason/0` member, written for the account owner rather
  than for an operator. Anything that surfaces a CalDAV failure to a user (the
  offline queue's `sync_last_error`, for instance) routes through here so an
  inspected atom can never leak into the product. Raw terms stay in the logs,
  which is where diagnostics belong.

  Every answer is one of a fixed set of msgids, never text built from the
  reason: the sentence is stored on the integration (`sync_error`) in
  English and translated where it is shown, by looking it up as a msgid, so
  an interpolated or passed-through string could never be translated, and a
  string reason is internal English rather than anything written for the
  owner. A calendar the sentence names is stored beside the msgid
  (`StoredReason.with_bindings/2`). String reasons and unrecognised terms therefore collapse to a
  generic sentence rather than being shown or inspected.

  The answer is the untranslated msgid (`dgettext_noop/2`), whatever the
  locale of the process asking: translating here would store the locale of
  the job that failed, not the owner's.
  """
  @spec describe_error(Base.error_reason() | term()) :: String.t()
  # The XML parsers' failures are the one family of string reasons with a
  # specific meaning for the owner.
  def describe_error("Failed to parse " <> _response), do: describe_error(:invalid_response)

  def describe_error(reason) when is_binary(reason), do: unknown_error_description()

  # The status stays in the logs `Http` writes; the sentence is fixed so that
  # it can be translated where it is shown.
  def describe_error({:free_busy_unreadable, _reason}),
    do:
      dgettext_noop(
        "integrations_calendar",
        "A calendar shared with you as busy times only could not be read. Your booking page offers no times until it can be read again, or you set it to “Off”."
      )

  # One calendar of several, by the name the owner knows it by.
  def describe_error({:calendar_refused, calendar}) do
    "integrations_calendar"
    |> dgettext_noop(
      "The calendar server refused access to the calendar “%{calendar}”. Ask its owner to share it with you again, or set it to “Off” in Tymeslot."
    )
    |> StoredReason.with_bindings(calendar: calendar)
  end

  # The same, for a calendar that blocks times: the booking page offers none
  # while it cannot be read (`Calendar.ReadRefusal`).
  def describe_error({:blocking_calendar_refused, calendar}) do
    "integrations_calendar"
    |> dgettext_noop(
      "The calendar server refused access to the calendar “%{calendar}”, so your booking page offers no times. Ask its owner to share it with you again or, to offer times without it, set it to “Show only” or “Off”."
    )
    |> StoredReason.with_bindings(calendar: calendar)
  end

  # The same, for a calendar the meeting types named here book into: it cannot
  # be deselected while they name it (`Calendar.Blocking`), and the connection
  # stays flagged until a sync has run.
  def describe_error({:meeting_type_calendar_refused, calendar, meeting_types}) do
    "integrations_calendar"
    |> dgettext_noop(
      "The calendar server refused access to the calendar “%{calendar}”, used for bookings by “%{meeting_types}”. Ask its owner to share it with you again, or choose another calendar for those bookings, then refresh your calendars."
    )
    |> StoredReason.with_bindings(calendar: calendar, meeting_types: listed(meeting_types))
  end

  def describe_error({:unexpected_status, _status}),
    do: dgettext_noop("integrations_calendar", "The calendar server refused the request.")

  def describe_error(:unauthorized),
    do:
      dgettext_noop(
        "integrations_calendar",
        "The calendar server rejected the stored credentials. Please reconnect the calendar."
      )

  def describe_error(:forbidden),
    do:
      dgettext_noop(
        "integrations_calendar",
        "The calendar server refused access to this calendar."
      )

  def describe_error(:not_found),
    do:
      dgettext_noop(
        "integrations_calendar",
        "The event no longer exists on the calendar server."
      )

  def describe_error(:method_not_allowed),
    do:
      dgettext_noop(
        "integrations_calendar",
        "The calendar server answered this address but does not accept calendar requests there. Please check the server URL."
      )

  def describe_error(:precondition_failed),
    do:
      dgettext_noop(
        "integrations_calendar",
        "The event changed on the calendar server since Tymeslot last synced it."
      )

  def describe_error(:rate_limited),
    do:
      dgettext_noop(
        "integrations_calendar",
        "The calendar server is rate-limiting Tymeslot. Tymeslot will retry automatically."
      )

  def describe_error({:rate_limited, seconds}) when is_integer(seconds),
    do: describe_error(:rate_limited)

  def describe_error(:network_error),
    do:
      dgettext_noop(
        "integrations_calendar",
        "Tymeslot could not reach the calendar server. Tymeslot will retry automatically."
      )

  def describe_error(:invalid_response),
    do:
      dgettext_noop(
        "integrations_calendar",
        "The calendar server returned a response Tymeslot could not understand."
      )

  def describe_error(:unreadable_calendar_data), do: describe_error(:invalid_response)

  def describe_error(:response_too_large),
    do:
      dgettext_noop(
        "integrations_calendar",
        "The calendar server returned more data than Tymeslot can process at once."
      )

  def describe_error(:server_error),
    do:
      dgettext_noop(
        "integrations_calendar",
        "The calendar server reported an error. Tymeslot will retry automatically."
      )

  def describe_error(:service_unavailable), do: describe_error(:server_error)

  def describe_error(:server_unresponsive),
    do:
      dgettext_noop(
        "integrations_calendar",
        "The calendar server did not respond. Tymeslot will retry automatically."
      )

  def describe_error(:timeout),
    do:
      dgettext_noop(
        "integrations_calendar",
        "The calendar server took too long to respond. Tymeslot will retry automatically."
      )

  def describe_error(_other), do: unknown_error_description()

  defp listed(names) do
    case Enum.split(names, 3) do
      {names, []} -> Enum.join(names, ", ")
      {names, _more} -> Enum.join(names ++ ["…"], ", ")
    end
  end

  defp unknown_error_description do
    dgettext_noop(
      "integrations_calendar",
      "Tymeslot could not complete the request against the calendar server."
    )
  end

  @doc """
  Whether `sync_error` is the notice a sync leaves when the server refused
  one calendar and let the others be read. Such a sync completed, so the
  connection counts as healthy and the notice is shown on its own
  (`Tymeslot.Workers.SyncHealth`).
  """
  @spec refused_calendar_notice?(String.t() | nil) :: boolean()
  def refused_calendar_notice?(sync_error) when is_binary(sync_error) do
    StoredReason.msgid(sync_error) in Enum.map(
      [:calendar_refused, :blocking_calendar_refused],
      &StoredReason.msgid(describe_error({&1, ""}))
    )
  end

  def refused_calendar_notice?(_sync_error), do: false

  @doc """
  Tells whether a failure would fail identically on an identical retry.

  A 4xx the request cannot talk its way out of qualifies: the server understood
  the request and refused it, so replaying it costs another round trip for a
  guaranteed identical answer. So does a 3xx, since the redirect is not
  followed. Retryable conditions (timeouts, 5xx, rate
  limits) and the failures with their own handling (`:unauthorized` flags the
  integration for reconnection, `:not_found` removes the calendar path) are
  deliberately not terminal here — each has a caller that already knows what to
  do with it.

  `:method_not_allowed` needs its own clause rather than riding on the
  `{:unexpected_status, 405}` one it replaced. Without it a 405 would fall to
  the catch-all and become retryable, reinstating exactly the retry storm and
  permanent-failure admin alert `SyncCalDavCalendarWorker` discards to avoid.
  """
  @spec terminal_error?(Base.error_reason() | term()) :: boolean()
  def terminal_error?(:method_not_allowed), do: true
  # The body outgrew its byte budget: the server answered, and a retry minutes
  # later downloads the same oversized answer again.
  def terminal_error?(:response_too_large), do: true
  # A redirect is never followed (every CalDAV request is SSRF-guarded with
  # `redirect: false`), so a retry gets the same 3xx back. In practice it is a
  # provider in maintenance sending all traffic to its status page, which the
  # next scheduled sync picks up once the redirect is lifted.
  def terminal_error?({:unexpected_status, status}) when status in 300..499, do: true
  def terminal_error?(_other), do: false

  @doc """
  Tells whether the server answered and its answer says it cannot serve a
  request of this shape, however often it is asked.

  Distinct from `terminal_error?/1`, which asks whether *this* request is worth
  another attempt. This asks something narrower and longer-lived: whether the
  feature the request depends on works at all on this server. A CalDAV server
  may advertise an extension in its property list and then refuse every request
  that uses it — Infomaniak advertises `sync-collection` and answers 500 to it —
  and a caller with a working alternative should stop asking rather than retry
  a capability that is not there.

  A 5xx counts here even though it is retryable in general: it is retryable as
  *this* request, and the caller is expected to act on a repeated one by
  choosing a different request, not by giving up. Transport failures do not
  count, and nor does `:service_unavailable` (a 502, 503 or 504). A timeout, a
  refused connection or a server down for maintenance is the server not
  answering, which says nothing about which features it supports, and demoting
  on one would abandon a working capability over a blip of packet loss or an
  hour of planned downtime.
  """
  @spec unsupported_request?(Base.error_reason() | term()) :: boolean()
  def unsupported_request?(:method_not_allowed), do: true
  def unsupported_request?(:server_error), do: true
  def unsupported_request?(:invalid_response), do: true
  def unsupported_request?({:unexpected_status, status}) when status in 400..599, do: true
  def unsupported_request?(_other), do: false
end
