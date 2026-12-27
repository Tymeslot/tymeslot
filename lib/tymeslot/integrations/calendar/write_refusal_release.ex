defmodule Tymeslot.Integrations.Calendar.WriteRefusalRelease do
  @moduledoc """
  Ends a refused booking write (`Tymeslot.Integrations.Calendar.WriteRefusal`)
  once no booking goes to the calendar that refused it any more, so that the
  integration is not left flagged for a calendar nothing uses.

  That happens when the last meeting type booking there is moved to another
  integration, deleted or archived. A move between the calendars of one
  integration is `WriteRefusal.ended_by_move?/3`'s, which asks for less: the
  owner has given its bookings another calendar there.

  A calendar is still booked into while an unarchived meeting type names it,
  or while it is its integration's default and takes the bookings that name no
  calendar: those of a meeting type naming only the integration, or, on the
  integration the owner's bookings go to by default, all that name neither.
  """

  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.Blocking
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationLockQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarSelectionQueries
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.Runtime.BookingIntegrationResolver
  alias Tymeslot.Integrations.Calendar.WriteRefusalQueries
  alias Tymeslot.MeetingTypes.BookingCalendar
  alias Tymeslot.Repo
  alias Tymeslot.Utils.UriUtils

  require Logger

  @doc """
  Ends the refused write of the user's integration `integration_id` when
  nothing books into the calendar that refused it. The meeting type
  `leaving_id` is taken not to book there any more, for a caller about to
  write that.

  Call it inside that write's transaction and before it, with the owner's and
  the integration's rows locked in the order `Blocking` documents. This takes
  both locks again, for a caller that has not.
  """
  @spec release_if_unused(pos_integer(), pos_integer(), pos_integer() | nil) ::
          {:ok, :released | :kept} | {:error, Ecto.Changeset.t()}
  def release_if_unused(user_id, integration_id, leaving_id \\ nil) do
    with true <- CalendarIntegrationLockQueries.lock_owner(user_id),
         {:ok, %{user_id: ^user_id, writes_refused_at: %DateTime{}} = stored} <-
           CalendarSelectionQueries.lock_stored(integration_id),
         false <- booked_into?(stored, stored.writes_refused_calendar_id, leaving_id),
         {:ok, _lifted} <- WriteRefusalQueries.lift(stored) do
      {:ok, :released}
    else
      {:error, %Ecto.Changeset{}} = error -> error
      _gone_or_still_refused -> {:ok, :kept}
    end
  end

  @doc """
  `release_if_unused/3` for every integration with a refused write, each in
  its own transaction, returning how many it ended. For a caller that archives
  meeting types in bulk.
  """
  @spec release_all_unused() :: non_neg_integer()
  def release_all_unused do
    Enum.count(WriteRefusalQueries.list_standing(), fn {user_id, integration_id} ->
      case Repo.transaction(fn -> release_if_unused(user_id, integration_id) end) do
        {:ok, {:ok, :released}} ->
          true

        {:ok, {:ok, :kept}} ->
          false

        {:ok, {:error, reason}} ->
          Logger.warning("Could not end the refused write of an unused calendar",
            calendar_integration_id: integration_id,
            error: LogFormat.reason(reason)
          )

          false
      end
    end)
  end

  # A refusal recorded without its calendar may be any calendar's there.
  defp booked_into?(integration, refused, leaving_id) do
    booked = booked_calendars(integration, leaving_id)

    if is_nil(refused),
      do: booked != [],
      else: Enum.any?(booked, &UriUtils.uri_safe_match?(&1, refused))
  end

  defp booked_calendars(%CalendarIntegrationSchema{} = integration, leaving_id) do
    named = BookingCalendar.targets_without(integration.user_id, integration.id, leaving_id)

    default =
      if nil in named or takes_default_bookings?(integration),
        do: [
          Defaults.booking_calendar_id(integration) | Blocking.default_booking_ids(integration)
        ],
        else: []

    Enum.reject(named, &is_nil/1) ++ default
  end

  defp takes_default_bookings?(%{id: id, user_id: user_id}),
    do: match?(%{id: ^id}, BookingIntegrationResolver.resolve_past_write_refusal(user_id))
end
