defmodule Tymeslot.Integrations.Calendar.Exchange.SyncErrors do
  @moduledoc """
  What an Exchange integration's card says when its sync fails.

  Each failure is worded as a msgid, stored untranslated as the integration's
  `sync_error` (with its bindings, for a notice naming a mailbox), so the
  card translates it in the owner's locale.

  The guarded refusal gets its own sentence per half, because the two say
  very different things to the owner: one means the diary would have been
  emptied, the other that the grid would have gone blank.
  """

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Calendar.CalDAV.Errors, as: CalDAVErrors
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Shared.StoredReason

  @busy_only EventRole.busy_only()

  @doc """
  The msgid stored as the integration's `sync_error` for a failed sync,
  untranslated, with the bindings it names for a mailbox notice.
  """
  @spec message(term()) :: String.t()
  def message({:empty_feed_with_populated_cache, @busy_only}) do
    dgettext_noop(
      "integrations_calendar",
      "Exchange reported no busy time at all, but the cache still holds some. Keeping it in place and retrying rather than treating your diary as free."
    )
  end

  def message({:empty_feed_with_populated_cache, _role}) do
    dgettext_noop(
      "integrations_calendar",
      "Exchange returned no calendar events, but the cache still holds some. Keeping them in place and retrying rather than emptying your calendar view."
    )
  end

  def message({:soap_fault, _message}) do
    dgettext_noop(
      "integrations_calendar",
      "The Exchange server rejected the request."
    )
  end

  def message(:items_unlisted) do
    dgettext_noop(
      "integrations_calendar",
      "One or more days in your Exchange calendar hold more events than the server will list, so the calendar view may be missing some of them. Your availability is not affected."
    )
  end

  def message(:no_response_code) do
    dgettext_noop(
      "integrations_calendar",
      "The Exchange server answered the free/busy request with nothing Tymeslot could read. Retrying rather than treating your diary as free."
    )
  end

  # The mailbox is named, its address stored beside the msgid
  # (`StoredReason.with_bindings/2`), so a host with several can tell which
  # to fix. When several fail in one cycle, the one named is the first
  # `SyncCycle` reports, in the order the mailboxes are read, so each cycle
  # names the same one until it is fixed or removed.
  def message({:delegated_mailbox_unreachable, address, why})
      when is_binary(address),
      do: StoredReason.with_bindings(named_mailbox_notice(why), address: address)

  # A calendar whose owner's address is not on record cannot be named.
  def message({:delegated_mailbox_unreachable, _no_address, :permission}) do
    dgettext_noop(
      "integrations_calendar",
      "Tymeslot could not read the busy times of a mailbox you added: ask its owner to share their calendar with you, or remove it."
    )
  end

  def message({:delegated_mailbox_unreachable, _no_address, :not_found}) do
    dgettext_noop("integrations_calendar", "A mailbox you added does not exist on this server.")
  end

  def message({:delegated_mailbox_unreachable, _no_address, _reason}) do
    dgettext_noop(
      "integrations_calendar",
      "Tymeslot could not reach a mailbox you added. Its last known busy times are kept until the next sync reads it again."
    )
  end

  def message({:response_code, _code}), do: message(:no_response_code)
  def message({:free_busy_view_type, _view}), do: message(:no_response_code)

  # The address answers, but EWS is not there: CalDAV's sentence for a server
  # that takes no calendar requests at its address says just that.
  def message(:endpoint_not_found), do: CalDAVErrors.describe_error(:method_not_allowed)

  # Everything else is a transport failure `Exchange.Client` named in CalDAV's
  # own vocabulary, so it is worded by the module that owns that vocabulary
  # rather than given a second Exchange-flavoured sentence here.
  def message(reason), do: CalDAVErrors.describe_error(reason)

  @doc """
  Whether `sync_error` is the notice for days the server will not list in
  full. The sync that leaves it completed, so the connection counts as healthy
  and the notice is shown on its own (`Tymeslot.Workers.SyncHealth`).
  """
  @spec items_unlisted_notice?(String.t() | nil) :: boolean()
  def items_unlisted_notice?(sync_error), do: sync_error == message(:items_unlisted)

  defp named_mailbox_notice(:permission) do
    dgettext_noop(
      "integrations_calendar",
      "Tymeslot could not read the calendar of %{address}: ask its owner to share it with you, or remove it."
    )
  end

  defp named_mailbox_notice(:not_found) do
    dgettext_noop(
      "integrations_calendar",
      "The mailbox %{address} does not exist on this server."
    )
  end

  defp named_mailbox_notice(_reason) do
    dgettext_noop(
      "integrations_calendar",
      "Tymeslot could not reach the mailbox %{address}. Its last known busy times are kept until the next sync reads it again."
    )
  end
end
