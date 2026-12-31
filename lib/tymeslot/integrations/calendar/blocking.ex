defmodule Tymeslot.Integrations.Calendar.Blocking do
  @moduledoc """
  Writes to whether a calendar blocks availability (its
  `CalendarEntry.blocks_availability`), and the rule that a booking calendar
  always does.

  A calendar bookings are written to must block, or the host's own events in it
  would be ignored when slots are offered. A booking calendar is the one
  `Defaults.booking_target/1` names for an integration (its stored default, else
  the provider's primary) and any calendar an unarchived meeting type names as
  its `target_calendar_id`. So `set/3` refuses to make one show only, and
  choosing a calendar as a booking target (`promote_booking_target/4`,
  `set_default_booking_calendar/2`) makes it block in the same write. Nothing
  demotes it again: a calendar stays blocking when a meeting type stops naming
  it, or is archived or deleted.

  ## Lock order

  Each write here holds its integration's row `FOR UPDATE`, the lock every
  selection write takes (`CalendarSelectionQueries.with_locked/2` and its
  variants, or `lock_stored/1` inside a meeting type's transaction, which must
  go on when the integration is gone). A meeting-type write that names a booking calendar
  runs `promote_booking_target/4` first, in its own transaction, so it locks:

    1. the user's row, `FOR KEY SHARE` (`CalendarIntegrationLockQueries.lock_owner/1`);
    2. the calendar integration's row, `FOR UPDATE`;
    3. the meeting type's row, by writing it.

  A meeting type moved from one integration to another writes to both, so
  both rows are locked at step 2, in ascending order
  (`CalendarIntegrationLockQueries.lock_owner_and_integrations/2`).

  Deleting an integration locks its row before it clears the meeting types
  that name it, and deleting an account locks the user's row before its
  cascade reaches either, so neither can hold a meeting type this waits for.
  None of these take the integration cache lock or touch cached events;
  `IntegrationCacheQueries` documents that order, which a cache write meets
  only at the integration row and waits there.

  Every write that changes which calendars block drops the owner's cached
  availability once it commits, never before: a read in between would cache
  the old answer again. A write nested in a caller's transaction (a default
  booking calendar stored while `PrimaryElection` hands the primary on)
  leaves that to the caller, which commits.
  """

  require Logger

  alias Tymeslot.Availability
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Integrations.Calendar.BookingEligibility
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationLockQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CalendarSelectionQueries
  alias Tymeslot.Integrations.Calendar.Defaults
  alias Tymeslot.Integrations.Calendar.Google.CopyHandover
  alias Tymeslot.Integrations.Calendar.IntegrationWrites
  alias Tymeslot.Integrations.Calendar.Outlook.UncachedCalendars
  alias Tymeslot.Integrations.Calendar.ProviderConfig
  alias Tymeslot.Integrations.Calendar.Runtime.CalendarPathResolver
  alias Tymeslot.Integrations.Calendar.Selection
  alias Tymeslot.Integrations.Calendar.SyncSchedule
  alias Tymeslot.Integrations.Calendar.WriteRefusal
  alias Tymeslot.Integrations.Calendar.WriteRefusalQueries
  alias Tymeslot.MeetingTypes.BookingCalendar
  alias Tymeslot.Utils.UriUtils
  alias Tymeslot.Workers.RenewWebhookChannelsWorker

  @type integration :: CalendarIntegrationSchema.t()

  @typedoc """
  What the owner lets a calendar do: nothing (`:off`, not selected), appear
  in Tymeslot without taking slots (`:show`), or appear and take slots
  (`:block`).
  """
  @type state :: :off | :show | :block

  @typedoc "Why a change to a calendar's use is refused."
  @type refusal ::
          :not_found | :booking_calendar | :free_busy_only | :cannot_block | :not_exchange_main

  @doc """
  Sets whether the calendar `calendar_id` of `integration` blocks
  availability, leaving whether it is shown as it is. See `change/3` for
  the refusals.
  """
  @spec set(integration(), String.t() | integer(), boolean()) ::
          {:ok, integration()} | {:error, refusal() | term()}
  def set(integration, calendar_id, blocks?) when is_boolean(blocks?),
    do: change(integration, calendar_id, {:blocks, blocks?})

  @doc """
  Sets whether the calendar `calendar_id` of `integration` is used, and
  whether it blocks availability, in one write. See `change/3` for the
  refusals.
  """
  @spec set_state(integration(), String.t() | integer(), state()) ::
          {:ok, integration()} | {:error, refusal() | term()}
  def set_state(integration, calendar_id, state) when state in [:off, :show, :block],
    do: change(integration, calendar_id, {:state, state})

  @doc """
  Sets whether an Exchange mailbox's main calendar is shown, leaving whether
  it blocks as it is: its busy time blocks whether or not it is shown. Any
  other calendar is refused (`:not_exchange_main`); its use is `set_state/3`.
  """
  @spec set_shown(integration(), String.t() | integer(), boolean()) ::
          {:ok, integration()} | {:error, refusal() | term()}
  def set_shown(integration, calendar_id, shown?) when is_boolean(shown?),
    do: change(integration, calendar_id, {:shown, shown?})

  # Every write to a calendar's use runs here, under the integration's row
  # lock and against the row as it stands, so no change can reach a state
  # the rules refuse:
  #
  #   * a booking calendar always shows and blocks (`booking_calendar?/2`);
  #   * a calendar shared as busy times only has nothing to show, so it is
  #     off or blocking;
  #   * an Exchange mailbox's main calendar is shown and blocks apart (its
  #     busy time stands for the mailbox), and only it can be shown that
  #     way; the mailbox's other folders cannot block;
  #   * a calendar of another person's mailbox an Exchange login lists
  #     stands for that mailbox, and is used like any other calendar: off,
  #     shown, or shown and blocking.
  defp change(%{id: id}, calendar_id, requested) do
    calendar_id = to_string(calendar_id)

    id
    |> CalendarSelectionQueries.with_locked_readable_or_not(fn fresh ->
      with %CalendarEntry{} = entry <-
             find(fresh.calendar_list, calendar_id) || {:error, :not_found},
           :ok <- check(fresh, entry, requested),
           {:ok, updated} <-
             Selection.persist_calendar_list(
               fresh,
               apply_change(fresh.calendar_list, entry.id, requested)
             ) do
        {:ok, {updated, needs_sync?(fresh, entry, requested)}}
      end
    end)
    |> request_needed_sync()
    |> invalidate_on_success()
  end

  defp needs_sync?(integration, entry, requested),
    do:
      starts_reading?(integration, entry, requested) or
        leaves_copies?(integration, entry, requested)

  # A meeting the booking calendar holds too may be cached under this calendar
  # alone, and would stop blocking with it (`Google.CopyHandover`).
  defp leaves_copies?(integration, entry, requested) do
    changed = changed(entry, requested)

    ((entry.selected and not changed.selected) or
       (Selection.blocking?(entry) and not Selection.blocking?(changed))) and
      CopyHandover.needed?(integration, [entry.id])
  end

  # Another person's mailbox is read only while a calendar of it blocks
  # (`Exchange.DelegatedAvailability`), so one that starts to block has no
  # busy time cached and would block nothing until the next scheduled sync.
  # One is asked for at once instead.
  defp starts_reading?(integration, entry, requested) do
    kind(integration, entry) == :exchange_delegated and not Selection.blocking?(entry) and
      Selection.blocking?(changed(entry, requested))
  end

  @doc """
  Whether changing `calendar_id` of `integration` as `change` describes would
  make a calendar of another person's mailbox start to block, so that the
  write asks for a sync of that mailbox, a call to its server. Read from
  `integration` as given rather than under the lock, for a caller that
  meters the request before making the change.
  """
  @spec reads_mailbox?(
          integration(),
          String.t() | integer(),
          {:state, state()} | {:blocks, boolean()}
        ) ::
          boolean()
  def reads_mailbox?(integration, calendar_id, change) do
    case find(integration.calendar_list, to_string(calendar_id)) do
      %CalendarEntry{} = entry -> starts_reading?(integration, entry, change)
      _unlisted -> false
    end
  end

  # The write has happened either way, so a request that cannot be queued is
  # logged rather than returned.
  defp request_needed_sync({:ok, {updated, false}}), do: {:ok, updated}

  defp request_needed_sync({:ok, {updated, true}}) do
    case SyncSchedule.request_sync(updated) do
      {:ok, _job} ->
        :ok

      {:error, reason} ->
        Logger.warning("Could not request the sync a change to a calendar's use needs",
          calendar_integration_id: updated.id,
          error: LogFormat.reason(reason)
        )
    end

    {:ok, updated}
  end

  defp request_needed_sync(error), do: error

  defp check(integration, entry, change) do
    kind = kind(integration, entry)
    booking? = booking_calendar?(integration, entry.id)

    case change do
      {:shown, _shown?} when kind != :exchange_main -> {:error, :not_exchange_main}
      {:shown, _shown?} -> :ok
      {:state, :off} when kind == :exchange_main -> :ok
      {:state, :block} when kind == :exchange_folder -> {:error, :cannot_block}
      {:blocks, true} when kind == :exchange_folder -> {:error, :cannot_block}
      {:state, :block} -> :ok
      {:blocks, true} -> :ok
      _stops_blocking when booking? -> {:error, :booking_calendar}
      {:state, :off} -> :ok
      _shown_without_blocking when entry.free_busy_only -> {:error, :free_busy_only}
      _shown_without_blocking -> :ok
    end
  end

  defp kind(integration, entry) do
    cond do
      not ProviderConfig.ews?(integration.provider) -> :other
      not CalendarEntry.own?(entry) -> :exchange_delegated
      entry.primary -> :exchange_main
      true -> :exchange_folder
    end
  end

  defp apply_change(calendar_list, calendar_id, change) do
    Enum.map(calendar_list, fn cal ->
      entry = CalendarEntry.normalize(cal)
      if entry.id == calendar_id, do: changed(entry, change), else: entry
    end)
  end

  defp changed(entry, {:state, :off}), do: %{entry | selected: false}

  defp changed(entry, {:state, state}),
    do: %{entry | selected: true, blocks_availability: state == :block}

  defp changed(entry, {:shown, shown?}), do: %{entry | selected: shown?}
  defp changed(entry, {:blocks, blocks?}), do: %{entry | blocks_availability: blocks?}

  @doc """
  Whether `entry` of `integration` blocks the booking page, for a surface
  that says so. An Exchange mailbox blocks through its main calendar alone,
  shown or not, and through the whole mailbox when it lists none (see
  `AvailabilityView`); another person's mailbox an Exchange login lists, and
  any other calendar, when it is used and set to block.
  """
  @spec blocks?(%{:provider => String.t() | atom(), optional(atom()) => any()}, CalendarEntry.t()) ::
          boolean()
  def blocks?(%{provider: provider} = integration, %CalendarEntry{} = entry) do
    cond do
      not ProviderConfig.ews?(provider) -> Selection.blocking?(entry)
      not CalendarEntry.own?(entry) -> Selection.blocking?(entry)
      mailbox_without_main?(integration) -> true
      true -> entry.primary and entry.blocks_availability
    end
  end

  @doc """
  Whether `integration` is an Exchange mailbox that lists no main calendar:
  its busy time is then read for the whole mailbox and blocks, with no
  calendar to choose otherwise on.
  """
  @spec mailbox_without_main?(map()) :: boolean()
  def mailbox_without_main?(%{provider: provider} = integration) do
    ProviderConfig.ews?(provider) and
      not Enum.any?(Map.get(integration, :calendar_list) || [], & &1.primary)
  end

  @doc """
  How many calendars of `integration` block the booking page (`blocks?/2`).
  An Exchange mailbox that lists no main calendar blocks as one, however many
  folders it lists, beside any other person's mailbox that blocks, so the
  count can exceed the calendars listed.
  """
  @spec blocking_count(%{:provider => String.t() | atom(), optional(atom()) => any()}) ::
          non_neg_integer()
  def blocking_count(integration) do
    blocking = Enum.filter(Map.get(integration, :calendar_list) || [], &blocks?(integration, &1))

    if mailbox_without_main?(integration),
      do: 1 + Enum.count(blocking, &(not CalendarEntry.own?(&1))),
      else: length(blocking)
  end

  @doc """
  The `t:state/0` an entry is in.
  """
  @spec state(CalendarEntry.t()) :: state()
  def state(%CalendarEntry{selected: false}), do: :off
  def state(%CalendarEntry{blocks_availability: false}), do: :show
  def state(%CalendarEntry{}), do: :block

  @doc """
  Whether `calendar_id` is a booking calendar of `integration`: the calendar
  bookings on it go to, or one an unarchived meeting type of its owner names.

  On an Exchange login only the main calendar and the calendars of other
  people's mailboxes are held to the rule: busy time is read for a mailbox
  through them, and another folder cannot block whatever it is set to.
  """
  @spec booking_calendar?(integration(), String.t()) :: boolean()
  def booking_calendar?(integration, calendar_id),
    do: booking_calendar?(integration, booking_calendar_ids(integration), calendar_id)

  defp booking_calendar?(integration, booking_ids, calendar_id) do
    held_to_rule?(integration, calendar_id) and
      Enum.any?(booking_ids, &UriUtils.uri_safe_match?(&1, calendar_id))
  end

  @doc """
  Whether new bookings on `integration` can still go to `calendar_id`, which
  a booking went to before: it is the integration's default as its booking
  client addresses it (`Defaults.booking_calendar_id/1`), or a booking
  calendar (`booking_calendar?/2`). `nil`, a booking that recorded no
  calendar, went to the default. True as well for the provider's name for the
  account's main calendar when the list does not say which one that is.
  """
  @spec takes_new_bookings?(integration(), String.t() | nil) :: boolean()
  def takes_new_bookings?(_integration, nil), do: true

  def takes_new_bookings?(integration, calendar_id) do
    listed_id = listed_id(integration, calendar_id)

    is_nil(listed_id) or calendar_id == Defaults.booking_calendar_id(integration) or
      booking_calendar?(integration, listed_id)
  end

  # Google and Outlook answer to these names for the account's main calendar.
  defp listed_id(integration, name) when name in ["primary", "default"],
    do: Defaults.primary_id(integration.calendar_list || [])

  defp listed_id(_integration, calendar_id), do: calendar_id

  @doc """
  Writes a whole new `calendar_list`, from a reconnect or a fresh discovery,
  with the credentials, default booking calendar and any other `attrs` that
  go with it, to the row as stored and under its lock
  (`CalendarSelectionQueries.with_locked_stored/2`), replacing the selection
  rather than merging it. A CalDAV-family integration's `calendar_paths` are
  derived from the list in the same write; any other keeps none.

  `build` may instead be a function of the locked row returning the
  `{calendar_list, attrs}` to write, for a caller whose choice depends on
  what the row holds: one read before a network call can be stale by the
  time it is written.

  A calendar of the list that is a booking calendar (`booking_calendar?/2`)
  is kept selected and blocking whatever the list says: one of the stored
  integration, as bookings still go to it, and the one bookings default to
  on the row as written, which the new list or `attrs` can move.
  """
  @spec replace_selection(integration(), [CalendarEntry.t()], map()) ::
          {:ok, integration()} | {:error, Ecto.Changeset.t() | :not_found}
  def replace_selection(integration, calendar_list, attrs) when is_map(attrs),
    do: replace_selection(integration, fn _stored -> {calendar_list, attrs} end)

  @spec replace_selection(integration(), (integration() -> {[CalendarEntry.t()], map()})) ::
          {:ok, integration()} | {:error, Ecto.Changeset.t() | :not_found}
  def replace_selection(%{id: id}, build) when is_function(build, 1) do
    id
    |> CalendarSelectionQueries.with_locked_stored(fn stored ->
      {calendar_list, attrs} = build.(stored)
      held = hold(stored, calendar_list, booking_calendar_ids(stored))
      # Holding it cannot move the pick: a CalDAV-family row picks among
      # the calendars already selected, any other by id or primary flag.
      written = written(stored, held, attrs)
      held = hold(written, held, default_booking_ids(written))

      IntegrationWrites.update(
        stored,
        Map.merge(attrs, list_attrs(stored, held))
      )
    end)
    |> invalidate_on_success()
  end

  defp hold(integration, calendar_list, booking_ids) do
    Enum.map(calendar_list, fn entry ->
      if booking_calendar?(integration, booking_ids, entry.id),
        do: %{entry | selected: true, blocks_availability: true},
        else: entry
    end)
  end

  defp written(stored, calendar_list, attrs),
    do: struct(stored, Map.merge(attrs, list_attrs(stored, calendar_list)))

  defp list_attrs(integration, calendar_list) do
    if ProviderConfig.caldav_based?(integration.provider),
      do: Selection.calendar_list_attrs(calendar_list),
      else: %{calendar_list: calendar_list}
  end

  defp held_to_rule?(integration, calendar_id) do
    not ProviderConfig.ews?(integration.provider) or
      stands_for_mailbox?(find(integration.calendar_list, calendar_id))
  end

  defp stands_for_mailbox?(%CalendarEntry{primary: true}), do: true
  defp stands_for_mailbox?(%CalendarEntry{} = entry), do: not CalendarEntry.own?(entry)
  defp stands_for_mailbox?(_unlisted), do: false

  defp booking_calendar_ids(integration) do
    default_booking_ids(integration) ++
      BookingCalendar.ids(integration.user_id, integration.id)
  end

  @doc """
  The calendar a booking on `integration` goes to when nothing names one, as
  a list of none or one id: for a CalDAV-family integration the path the
  booking client resolves (its stored booking calendar, else the first
  selected writable path), for any other its stored booking calendar, else
  the provider's primary.
  """
  @spec default_booking_ids(integration()) :: [String.t()]
  def default_booking_ids(integration) do
    if ProviderConfig.caldav_based?(integration.provider) do
      case CalendarPathResolver.resolve(integration) do
        nil -> []
        path -> [path]
      end
    else
      case Defaults.booking_target(integration) do
        {_writable, %CalendarEntry{id: id}} -> [id]
        :none -> []
      end
    end
  end

  @doc """
  Per integration id, the ids of its booking calendars (see
  `booking_calendar?/2`), for a page listing the user's `integrations`
  together. One query, whatever the number of integrations.
  """
  @spec booking_calendar_ids_by_integration(pos_integer(), [integration()]) ::
          %{pos_integer() => [String.t()]}
  def booking_calendar_ids_by_integration(user_id, integrations) do
    targets = BookingCalendar.ids_by_integration(user_id)

    Map.new(integrations, fn integration ->
      {integration.id,
       Enum.uniq(default_booking_ids(integration) ++ Map.get(targets, integration.id, []))}
    end)
  end

  @doc """
  Makes `calendar_id` of the user's integration `integration_id` block, as a
  meeting type is about to name it as its booking calendar, or to come back
  from the archive naming it. One the host has deselected is selected again,
  since a deselected calendar never blocks. Call it inside
  the transaction that writes the meeting type, before that write (see the
  lock order in the moduledoc).

  `{:ok, :promoted}` when it changed the calendar, `{:ok, :unchanged}` when
  it already blocked, or when the integration or the calendar is gone (the
  meeting type's own validation answers for those), and `{:error, :not_found}`
  when the user is gone, their account deleted while this waited.

  `moved_from` is the calendar of this integration the meeting type books into
  until then: its id, `:default` for the integration's default, or `nil` when
  it books into none. Moving it off the calendar that refused a booking ends
  that refusal (`WriteRefusal.ended_by_move?/3`); a new meeting type moves
  nothing off it.
  """
  @spec promote_booking_target(
          pos_integer(),
          pos_integer(),
          String.t(),
          String.t() | :default | nil
        ) :: {:ok, :promoted | :unchanged} | {:error, term()}
  def promote_booking_target(user_id, integration_id, calendar_id, moved_from) do
    with true <- CalendarIntegrationLockQueries.lock_owner(user_id),
         {:ok, %{user_id: ^user_id} = stored} <-
           CalendarSelectionQueries.lock_stored(integration_id) do
      with {:ok, stored} <- lift_when_moved(stored, moved_from, calendar_id),
           do: promote(stored, calendar_id)
    else
      false -> {:error, :not_found}
      _gone_or_another_users -> {:ok, :unchanged}
    end
  end

  defp lift_when_moved(%{writes_refused_at: nil} = stored, _moved_from, _calendar_id),
    do: {:ok, stored}

  defp lift_when_moved(stored, nil, _calendar_id), do: {:ok, stored}

  defp lift_when_moved(stored, :default, calendar_id) do
    from = List.first(default_booking_ids(stored)) || ""
    lift_when_moved(stored, from, calendar_id)
  end

  defp lift_when_moved(stored, from, calendar_id) do
    if WriteRefusal.ended_by_move?(stored, {from, calendar_id}, booking_calendar_ids(stored)),
      do: WriteRefusalQueries.lift(stored),
      else: {:ok, stored}
  end

  # The sync a calendar of another person's mailbox needs once it blocks is
  # requested in the caller's transaction, so it is queued only if the
  # meeting type is written.
  defp promote(fresh, calendar_id) do
    with %CalendarEntry{} = entry <- find(fresh.calendar_list, calendar_id),
         change = booking_change(fresh, entry),
         true <- changed(entry, change) != entry do
      with {:ok, updated} <-
             Selection.persist_calendar_list(
               fresh,
               apply_change(fresh.calendar_list, entry.id, change)
             ),
           {:ok, _updated} <-
             request_needed_sync({:ok, {updated, starts_reading?(fresh, entry, change)}}),
           do: {:ok, :promoted}
    else
      _blocking_or_unlisted -> {:ok, :unchanged}
    end
  end

  # What makes `entry` block. A folder of an Exchange login's own mailbox
  # blocks, or cannot, whether or not it is shown, so that is left alone.
  defp booking_change(integration, entry) do
    if kind(integration, entry) in [:exchange_main, :exchange_folder],
      do: {:blocks, true},
      else: {:state, :block}
  end

  @doc """
  Stores `calendar_id` as the integration's default booking calendar, making
  it block in the same write. Read and written under the integration's row
  lock, so a selection changed meanwhile is kept.
  """
  @spec set_default_booking_calendar(integration(), String.t()) ::
          {:ok, integration()} | {:error, Ecto.Changeset.t() | :not_found | term()}
  def set_default_booking_calendar(integration, calendar_id),
    do: store_default(integration, calendar_id, &{:ok, &1})

  # `prepare` judges the row as read under the lock, so a selection changed
  # since the caller read it decides the outcome, and answers the row to write
  # the default to.
  defp store_default(%{id: id}, calendar_id, prepare) do
    id
    |> CalendarSelectionQueries.with_locked(fn fresh ->
      with {:ok, fresh} <- prepare.(fresh), do: write_default(fresh, calendar_id)
    end)
    |> request_needed_sync()
    |> request_new_channel()
    |> invalidate_on_success()
  end

  # A Google push channel watches the calendar bookings went to before, so
  # another has to be registered (`CalendarIntegrationSchema.changeset/2`). The
  # choice stands whether or not that can be queued: the daily renewal run
  # finds the channel expired too. An integration out of use, paused by the
  # system or waiting for its owner to reconnect it, is left to that run or
  # the reconnect.
  defp request_new_channel(
         {:ok,
          %{
            provider: "google",
            is_active: true,
            needs_reauth: false,
            paused_by_system_at: nil,
            google_channel_id: channel_id,
            google_channel_expires_at: %DateTime{} = expires_at
          } = updated} = ok
       )
       when is_binary(channel_id) do
    if not DateTime.after?(expires_at, DateTime.utc_now()) do
      with {:error, reason} <- RenewWebhookChannelsWorker.enqueue_google_renewal(updated.id) do
        Logger.warning("Could not request a push channel for the new booking calendar",
          calendar_integration_id: updated.id,
          error: LogFormat.reason(reason)
        )
      end
    end

    ok
  end

  defp request_new_channel(result), do: result

  defp write_default(fresh, calendar_id) do
    {attrs, starts_reading?} =
      case find(fresh.calendar_list, calendar_id) do
        %CalendarEntry{blocks_availability: false} = entry ->
          {Selection.calendar_list_attrs(put(fresh.calendar_list, calendar_id, true)),
           starts_reading?(fresh, entry, {:blocks, true})}

        _blocking_or_unlisted ->
          {%{}, false}
      end

    with {:ok, updated} <-
           IntegrationWrites.update(
             fresh,
             Map.put(attrs, :default_booking_calendar_id, calendar_id)
           ),
         do: {:ok, {updated, starts_reading?}}
  end

  @doc """
  Makes `calendar_id` the calendar bookings on `integration` go to when no
  meeting type names one (`set_default_booking_calendar/2`), as the owner
  chooses it. A calendar that cannot take bookings (`takes_bookings?/2`), or
  one the integration does not list, is refused with
  `{:error, :not_bookable}`.

  The calendar it replaces keeps blocking, as every booking calendar does once
  chosen, and meetings already booked stay in the calendar they were written
  to. Moving the default off the calendar that refused a booking ends that
  refusal (`WriteRefusal.ended_by_move?/3`), so the integration takes bookings
  again.
  """
  @spec choose_default_booking_calendar(integration(), String.t()) ::
          {:ok, integration()} | {:error, :not_bookable | Ecto.Changeset.t() | term()}
  def choose_default_booking_calendar(integration, calendar_id) do
    case find(integration.calendar_list, calendar_id) do
      nil ->
        {:error, :not_bookable}

      listed ->
        entry = CalendarEntry.normalize(listed)

        store_default(integration, entry.id, fn fresh ->
          with :ok <- bookable(fresh, entry.id), do: lift_when_moved(fresh, :default, entry.id)
        end)
    end
  end

  defp bookable(fresh, calendar_id) do
    case find(fresh.calendar_list, calendar_id) do
      nil ->
        {:error, :not_bookable}

      listed ->
        if takes_bookings?(fresh, CalendarEntry.normalize(listed)),
          do: :ok,
          else: {:error, :not_bookable}
    end
  end

  @doc """
  Whether `entry` of `integration` can be chosen as the calendar its bookings
  go to: one it uses, that it can write to and that is held to the booking
  rule, so that the owner's own events in it keep blocking. A mailbox folder
  of an Exchange login other than its main calendar is not: it cannot block.
  """
  @spec takes_bookings?(integration(), CalendarEntry.t()) :: boolean()
  def takes_bookings?(integration, %CalendarEntry{} = entry) do
    BookingEligibility.bookable?(integration) and entry.selected and not entry.read_only and
      not entry.free_busy_only and kind(integration, entry) != :exchange_folder
  end

  defp find(calendar_list, calendar_id) do
    Enum.find(calendar_list || [], fn cal ->
      UriUtils.uri_safe_match?(CalendarEntry.normalize(cal).id, calendar_id)
    end)
  end

  defp put(calendar_list, calendar_id, blocks?) do
    Enum.map(calendar_list || [], fn cal ->
      entry = CalendarEntry.normalize(cal)

      if UriUtils.uri_safe_match?(entry.id, calendar_id),
        do: %{entry | blocks_availability: blocks?},
        else: entry
    end)
  end

  defp invalidate_on_success({:ok, %{user_id: user_id} = integration} = ok) do
    unless CalendarIntegrationLockQueries.in_transaction?() do
      UncachedCalendars.forget_unused(integration)
      Availability.changed(user_id)
    end

    ok
  end

  defp invalidate_on_success(error), do: error
end
