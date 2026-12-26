defmodule Tymeslot.Integrations.Calendar.Exchange.Provider do
  @moduledoc """
  Microsoft Exchange calendar provider, speaking EWS.

  Reads busy time and calendar items, and writes confirmed bookings back
  through `Exchange.Writes` (`CreateItem`, `UpdateItem`, `DeleteItem`).

  Targets **on-premises** Exchange Server (2016, 2019, SE). Exchange Online is
  served by the `:outlook` provider over Microsoft Graph instead, and its EWS
  endpoint is being retired by Microsoft, so this provider must never be
  offered as a route to a Microsoft 365 mailbox.

  ## Why this is its own family

  EWS is neither CalDAV nor OAuth: it is SOAP over HTTPS with credentials, so
  it builds on neither `CaldavCommon` nor `OAuthBase` and implements the
  `Provider` behaviour directly, as `Ics.Provider` does.

  ## Two live reads, with different jobs

  A sync window costs two independent EWS reads, and neither subsumes the
  other. **Neither is a `Provider` callback and neither is named like one**:
  both are called by `Tymeslot.Integrations.Calendar.Exchange.SyncCycle`, and
  otherwise only by diagnostics, and the names say so on purpose (see the
  next section).

    * `read_busy_intervals/2` asks `GetUserAvailability` when the mailbox is
      busy. It is the source of truth for availability, and its intervals are
      cached as `busy_only` rows. `list_busy_intervals/2` is the same read
      answered as one list.
    * `list_calendar_items/2` asks `FindItem` over a `CalendarView` for the
      ids in range, then a batched `GetItem` for their fields. It answers
      *what* each event is: identity, subject, location, change key, which is
      what the dashboard grid renders, and its items are cached as
      `display_only` rows. The sync asks through `list_readable_items/3`, which
      goes on past a day the server will not list. `item_client_configs/1`
      builds the one client per selected folder that read fans out over.

  The split exists because the item path cannot be relied on to see a
  recurring series. Exchange and current grommunio versions expand it into
  occurrences, but an older grommunio was observed answering a `CalendarView`
  with a single `RecurringMaster` dated to the first occurrence, and with
  nothing at all for a window covering later ones, so an organiser booked
  every morning reads as free from the second day on. `GetUserAvailability` expands the series
  server-side. It answers no item identity in return — no id, no subject, no
  change key — which is why it cannot simply replace the item path.

  Availability must therefore never be served from the items, and the two
  lists must never be merged: they are different populations, and the item one
  is known to be short.

  `list_calendar_items/2` costs one `FindItem` for each two years of the range,
  more where a view is too full to be answered (`ItemDiscovery.list_item_ids/5`),
  and one `GetItem` for each batch of the
  ids found. `FindItem` is used purely to enumerate: it cannot return an
  item's iCalendar `UID` — the property is silently dropped rather than
  faulted — and a cached event needs a stable uid.

  ## `list_events/2` reads the cache, never the network

  The `Provider` callback is neither of those reads, and that is the whole
  point of naming them apart. The availability path
  (`Runtime.EventQueries.fetch_events_from_providers/3` →
  `EventsRead.fetch_events_with_fallback/3` → `ProviderAdapter.get_events/3` →
  `list_events/2`) runs on every booking page load, fans out over every client
  the organiser has, and fails closed if any one of them fails. Answering it
  from EWS would put a credentialed SOAP round trip on that page and hand an
  on-premises server's downtime the power to close the organiser's diary. It
  would also serve availability from the item path, which the section above
  says must never happen. `Ics.Provider` documents the same trap and solves it
  the same way.

  So `list_events/2` reads the local event cache the sync worker last wrote,
  under the availability path's own role filter: `display_only` rows are
  excluded, so an Exchange integration serves its `busy_only` intervals, plus
  the events the dashboard wrote that no sync has covered yet
  (`Exchange.StandInQueries`), and never its known-incomplete item rows. An
  interval carries the id of the item it comes from where that is certain
  (`Exchange.IntervalItemQueries`), so a booking is recognised as its own.

  A client naming no integration is an error rather than an empty list. This
  is the one place this provider deliberately departs from `Ics.Provider`,
  which answers `{:ok, []}`: here `{:ok, []}` would report the mailbox as free
  for the whole window under a success, which is the worst answer this
  provider can give and the same reasoning that makes
  `{:error, :no_mailbox_address}` an error in `list_busy_intervals/2`.

  ## Availability is whole-mailbox

  `GetUserAvailability` addresses a *mailbox*, not a folder, so selecting a
  subset of calendars does not narrow the busy time it reports. This is a real
  behavioural difference from every other provider and belongs in the
  connection UI's copy, not only here. It is also why the operation needs an
  address where the folder-scoped calls need only a login; see `mailbox/1`.
  The login's own mailbox is always read; another person's is read too when
  its calendar is selected and set to block (`Exchange.DelegatedAvailability`).

  ## Writing back is a third operation set

  The three write callbacks issue `CreateItem`, `UpdateItem` and `DeleteItem`
  through `Exchange.Writes`, which owns the request shapes and the error
  vocabulary. An Exchange calendar is therefore a booking target like any
  other: `build_booking_client_config/1` resolves one, and
  `ProviderConfig.read_only?/1` no longer names this provider.

  A written item is addressed afterwards by the **item id the server assigned**,
  never by a uid Tymeslot chose: EWS ignores a `t:UID` sent on create. So
  `create_event/2` answers a `CreatedEvent` carrying that id as its
  `provider_event_id` and no `uid`, which
  `Meetings.CalendarEventSync` persists as the meeting's `provider_event_id`
  and hands back to `update_event/3` and `delete_event/3`.

  Writing does not change where availability comes from. A booking written
  here is read back by `GetUserAvailability` on the next sync like any other
  item in the mailbox. Until then a time it left stays blocked, so a write that
  moves or removes one asks for that sync (`CalendarEventCache.free_old_time/1`).
  """

  @behaviour Tymeslot.Integrations.Calendar.Provider

  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Integrations.Calendar.AvailabilityView
  alias Tymeslot.Integrations.Calendar.CalendarEventQueries
  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Integrations.Calendar.CreatedEvent
  alias Tymeslot.Integrations.Calendar.DelegatedMailboxes
  alias Tymeslot.Integrations.Calendar.Exchange.BookedEvent
  alias Tymeslot.Integrations.Calendar.Exchange.BookingFolder
  alias Tymeslot.Integrations.Calendar.Exchange.BusyIntervals
  alias Tymeslot.Integrations.Calendar.Exchange.Client
  alias Tymeslot.Integrations.Calendar.Exchange.ClientConfig
  alias Tymeslot.Integrations.Calendar.Exchange.DelegatedAvailability
  alias Tymeslot.Integrations.Calendar.Exchange.EventLookup
  alias Tymeslot.Integrations.Calendar.Exchange.EventNormaliser
  alias Tymeslot.Integrations.Calendar.Exchange.FolderDiscovery
  alias Tymeslot.Integrations.Calendar.Exchange.FreeBusy
  alias Tymeslot.Integrations.Calendar.Exchange.IntervalItemQueries
  alias Tymeslot.Integrations.Calendar.Exchange.IntervalNormaliser
  alias Tymeslot.Integrations.Calendar.Exchange.ItemDiscovery
  alias Tymeslot.Integrations.Calendar.Exchange.KeyedCreate
  alias Tymeslot.Integrations.Calendar.Exchange.MailboxNames
  alias Tymeslot.Integrations.Calendar.Exchange.Requests
  alias Tymeslot.Integrations.Calendar.Exchange.RequestWindows
  alias Tymeslot.Integrations.Calendar.Exchange.Soap
  alias Tymeslot.Integrations.Calendar.Exchange.Writes
  alias Tymeslot.Integrations.Calendar.ProviderCalendarEventSchema
  alias Tymeslot.Integrations.Calendar.Shared.ErrorHandler
  alias Tymeslot.Integrations.Calendar.Shared.ProviderCommon
  alias Tymeslot.Integrations.Shared.ProviderConfigHelper

  # EWS is credentialed HTTP against a user-nominated host, which is exactly
  # what the CalDAV connection-test bucket meters. A bucket of its own would
  # split one user's budget across two pools without protecting anything more.
  @connection_test_bucket :caldav

  @impl Tymeslot.Integrations.Calendar.Provider
  def provider_type, do: :exchange

  @impl Tymeslot.Integrations.Calendar.Provider
  def display_name, do: "Microsoft Exchange"

  @impl Tymeslot.Integrations.Calendar.Provider
  def connection_test_bucket, do: @connection_test_bucket

  @impl Tymeslot.Integrations.Calendar.Provider
  def config_schema do
    %{
      base_url: %{
        type: :string,
        required: true,
        description: "EWS endpoint URL (e.g. https://mail.example.com/EWS/Exchange.asmx)"
      },
      username: %{
        type: :string,
        required: true,
        description: "Exchange username, usually your email address"
      },
      password: %{type: :string, required: true, description: "Exchange password"},
      verify_ssl: %{
        type: :boolean,
        required: false,
        default: true,
        description: "Verify the server's TLS certificate"
      },
      request_timeout: %{
        type: :integer,
        required: false,
        default: 30_000,
        description: "Request timeout in milliseconds"
      }
    }
  end

  @impl Tymeslot.Integrations.Calendar.Provider
  def validate_config(config) do
    with :ok <-
           ProviderConfigHelper.validate_required_fields(config, [:base_url, :username, :password]) do
      # The shared validator rather than a bespoke one: the endpoint is a URL
      # the account owner typed, so it gets the same HTTPS and private-address
      # posture every other credentialed provider's server URL gets, including
      # the operator's `ALLOW_PRIVATE_IPS_FOR_CALENDAR` opt-out that an
      # on-premises deployment on a private network needs.
      ProviderCommon.validate_url(Map.get(config, :base_url))
    end
  end

  # `ClientConfig.new/1` rather than a conversion of its own: one construction
  # site is what keeps the password out of anything that inspects a client.
  @impl Tymeslot.Integrations.Calendar.Provider
  def new(config), do: {:ok, ClientConfig.new(config)}

  @impl Tymeslot.Integrations.Calendar.Provider
  def perform_connection_test(config) do
    case find_folder(config) do
      {:ok, _messages} ->
        {:ok, dgettext("integrations_calendar", "Exchange connection successful")}

      {:error, :endpoint_not_found} ->
        {:error,
         dgettext(
           "integrations_calendar",
           "EWS endpoint not found. It usually ends in /EWS/Exchange.asmx."
         )}

      # Nothing was sent, so there is no failure to put into words: the
      # scheduled health check leaves the calendar's health as it was.
      {:error, :circuit_open} = refused ->
        refused

      # Everything else goes through the shared vocabulary rather than growing
      # a per-provider sentence for each reason: a rejected credential and an
      # unreachable host mean the same thing here as they do on every other
      # calendar, and only the endpoint's shape is Exchange's own.
      {:error, reason} ->
        {:error, ErrorHandler.sanitize_error_message(reason, :exchange)}
    end
  end

  # The login's own mailbox is enumerated with a deep `FindFolder` from its
  # root, and each delegated mailbox with a `GetFolder` on its default
  # calendar alone: a delegate usually holds rights on that one folder, and the
  # mailbox root refuses them a `FindFolder`. A delegated mailbox that cannot
  # be opened fails the whole discovery, naming its address, because an answer
  # without its calendars would be persisted as their removal.
  @impl Tymeslot.Integrations.Calendar.Provider
  def discover_calendars(client) do
    config = ClientConfig.new(client)

    with {:ok, doc} <- Client.call(config, Requests.find_folder()),
         {:ok, own} <- FolderDiscovery.parse_calendars(doc),
         {:ok, entries} <-
           Enum.reduce_while(
             config.delegated_mailboxes,
             {:ok, own},
             &add_delegated(config, &1, &2)
           ) do
      {delegated, own} = Enum.split_with(entries, &is_binary(&1.owner_address))
      {:ok, own ++ MailboxNames.name_owners(config, delegated)}
    end
  end

  # An address that is in fact the login's own answers a folder already
  # listed, which is kept once. The calendars added are named after their
  # owners once every folder is read (`MailboxNames.name_owners/2`).
  defp add_delegated(config, address, {:ok, entries}) do
    with {:ok, doc} <- Client.call(config, Requests.get_calendar_folder(address)),
         {:ok, entry} <- FolderDiscovery.parse_calendar_folder(doc, address) do
      if Enum.any?(entries, &(&1.id == entry.id)),
        do: {:cont, {:ok, entries}},
        else: {:cont, {:ok, entries ++ [entry]}}
    else
      {:error, reason} -> {:halt, {:error, DelegatedMailboxes.unreachable(address, reason)}}
    end
  end

  @impl Tymeslot.Integrations.Calendar.Provider
  def discover_calendars_for_integration(integration) do
    integration
    |> ClientConfig.new()
    |> discover_calendars()
  end

  @doc """
  Builds the single client the availability fan-out reads through.

  One client, not one per selected folder, because this provider's
  `list_events/2` reads the event cache and the cache is keyed by integration:
  a client per folder would issue the same query once per folder and return
  the same rows every time. It is also the honest shape for what the rows
  describe — `GetUserAvailability` answers for a *mailbox*, so the busy time
  cached under this integration is whole-mailbox however many folders the
  owner selected.

  The per-folder fan-out the item read needs lives in `item_client_configs/1`.
  """
  @impl Tymeslot.Integrations.Calendar.Provider
  def build_client_configs(integration) do
    [%{ClientConfig.new(integration) | calendar_integration_id: integration_id(integration)}]
  end

  @doc """
  Builds one client per selected calendar folder, for the item read.

  Called only by `Tymeslot.Integrations.Calendar.Exchange.SyncCycle`, which pairs it
  with `list_calendar_items/2`. A selected calendar the discovery named no
  folder id for is dropped rather than carried: a client with no folder id
  does not read nothing, it reads the mailbox's default calendar, so the
  window would be synced twice under two different calendar ids and every
  meeting in it duplicated on the grid.

  Falls back to the mailbox's default calendar when nothing is selected.
  """
  @spec item_client_configs(CalendarIntegrationSchema.t() | map()) :: [ClientConfig.t()]
  def item_client_configs(integration) do
    config = %{
      ClientConfig.new(integration)
      | calendar_integration_id: integration_id(integration)
    }

    case selected_calendar_ids(integration) do
      [] -> [%{config | calendar_id: :calendar}]
      ids -> Enum.map(ids, &%{config | calendar_id: &1})
    end
  end

  @doc """
  Builds the client a booking is written through.

  Never `nil`, unlike the CalDAV family's, because this provider always has a
  folder to write to: a mailbox has a default calendar whether or not its owner
  selected anything, and `Exchange.BookingFolder` falls back to it. There is no
  configuration state in which an Exchange integration exists but cannot
  receive a booking.
  """
  @impl Tymeslot.Integrations.Calendar.Provider
  def build_booking_client_config(integration) do
    %{
      ClientConfig.new(integration)
      | calendar_integration_id: integration_id(integration),
        booking_folder_id: BookingFolder.resolve(integration)
    }
  end

  @doc """
  Lists the integration's cached events for the requested range.

  The availability read, and a **cache** read: it touches no network at all
  (see the moduledoc for why, and `list_calendar_items/2` /
  `list_busy_intervals/2` for the live reads the sync worker uses). Rows are
  filtered exactly as the rest of the availability path filters them —
  `display_only` excluded, and only the rows of calendars that block
  (`AvailabilityView.rules/1`) — and mapped into the plain-map shape
  `EventsRead` consumes.

  `{:error, :no_calendar_integration_id}` when the client names no
  integration, because an empty success here reads as a mailbox with a free
  diary.
  """
  @impl Tymeslot.Integrations.Calendar.Provider
  def list_events(client, opts) do
    from = Keyword.fetch!(opts, :start_time)
    to = Keyword.fetch!(opts, :end_time)

    case integration_id(client) do
      nil ->
        {:error, :no_calendar_integration_id}

      id ->
        events =
          [id]
          |> CalendarEventQueries.list_blocking_for_range(from, to, blocking_rules(id, client))
          |> IntervalItemQueries.put_item_ids(id)
          |> Enum.map(fn row ->
            row
            |> ProviderCalendarEventSchema.to_read_path_map()
            |> Map.put(:provider_event_id, row.provider_event_id)
          end)

        {:ok, events}
    end
  end

  # `list_events/2` above answers from the local event cache, whose rows were
  # normalised on the way in, so it hands back finished maps rather than EWS
  # XML. `normalise_events/2` below still parses raw `CalendarItem` elements,
  # because the sync worker feeds it a live `list_raw_events/2` read.
  @impl Tymeslot.Integrations.Calendar.Provider
  def list_events_representation, do: :normalised

  @impl Tymeslot.Integrations.Calendar.Provider
  def convert_events(events), do: events

  @doc """
  Lists the raw calendar items falling in the requested range.

  A **live** EWS read, called only by
  `Tymeslot.Integrations.Calendar.Exchange.SyncCycle`. Answers the `t:CalendarItem`
  elements of a batched `GetItem`, which `normalise_events/2` turns into
  `CalendarEvent` structs cached as `display_only` rows. This is the dashboard
  grid's read; availability comes from `list_busy_intervals/2`, and the two
  must not be conflated (see the moduledoc).

  Deliberately not called `list_events/2`: that name belongs to the callback
  the availability path reaches for, and answering that path from here is the
  bug this split exists to prevent.

  A range holding no items skips the batch entirely: `GetItem` requires at
  least one `t:ItemId`, so an empty batch would be answered with a schema
  fault rather than an empty list.
  """
  @spec list_calendar_items(map() | CalendarIntegrationSchema.t(), keyword()) ::
          {:ok, [term()]} | {:error, term()}
  def list_calendar_items(client, opts) do
    config = ClientConfig.new(client)
    folder = Keyword.get(opts, :calendar_id) || config.calendar_id || :calendar
    from = Keyword.fetch!(opts, :start_time)
    to = Keyword.fetch!(opts, :end_time)

    with {:ok, ids} <- ItemDiscovery.list_item_ids(config, folder, from, to),
         do: ItemDiscovery.fetch_items(config, ids)
  end

  @doc """
  `list_calendar_items/2` for the sync, over `client`'s own folder, which keeps
  the rows it has of what the server will not list: the items it could read, and
  the stretches of the range that hold more of them than the server lists at
  once (`ItemDiscovery.list_readable_ids/4`).
  """
  @spec list_readable_items(map() | CalendarIntegrationSchema.t(), DateTime.t(), DateTime.t()) ::
          {:ok, [term()], [RequestWindows.window()]} | {:error, term()}
  def list_readable_items(client, from, to) do
    config = ClientConfig.new(client)
    folder = config.calendar_id || :calendar

    with {:ok, ids, unlisted} <- ItemDiscovery.list_readable_ids(config, folder, from, to),
         {:ok, items} <- ItemDiscovery.fetch_items(config, ids),
         do: {:ok, items, unlisted}
  end

  @doc """
  Lists the mailbox's busy intervals over the requested range.

  A **live** EWS read, whose answer is the source of truth for availability
  and the only read that sees every occurrence of a recurring series. It
  answers plain maps carrying bounds and a busy type, never `CalendarEvent`
  structs: `GetUserAvailability` returns no item identity at all, so the
  intervals cannot be correlated back to the meetings that produced them.
  `Exchange.BusyIntervals` reads a window in slices the server accepts.

  `{:error, :no_mailbox_address}` when the integration names no address the
  operation can be addressed to. Answering `{:ok, []}` there would report the
  mailbox as free for the whole window under a success, which is the worst
  answer this provider can give and the one failure it must never degrade
  into; the same reasoning is why an unreadable response is an error inside
  `Exchange.FreeBusy` rather than an empty list.

  Other people's mailboxes whose calendars block are read after the login's
  own and their intervals appended (`Exchange.DelegatedAvailability`); one
  that fails fails the read. The answer for diagnostics, which want the
  busy time availability is computed from or an error;
  `read_busy_intervals/2` is the sync's, mailbox by mailbox.
  """
  @spec list_busy_intervals(map() | CalendarIntegrationSchema.t(), keyword()) ::
          {:ok, [FreeBusy.interval() | DelegatedAvailability.interval()]} | {:error, term()}
  def list_busy_intervals(client, opts) do
    with {:ok, reads} <- read_busy_intervals(client, opts) do
      Enum.reduce_while(reads, {:ok, []}, fn
        {_calendar_id, {:ok, intervals}}, {:ok, acc} -> {:cont, {:ok, acc ++ intervals}}
        {_calendar_id, {:error, _reason} = error}, _acc -> {:halt, error}
      end)
    end
  end

  @doc """
  `list_busy_intervals/2` answered mailbox by mailbox, for
  `Tymeslot.Integrations.Calendar.Exchange.SyncCycle`, whose intervals it
  caches as the `busy_only` rows `list_events/2` then serves: the login's own
  first, under `IntervalNormaliser.mailbox_calendar_id/0`, then each
  delegated mailbox read (`Exchange.DelegatedAvailability.fetch/3`), each
  with its own outcome. The login's own read failing fails the whole read.
  """
  @spec read_busy_intervals(map() | CalendarIntegrationSchema.t(), keyword()) ::
          {:ok, [{String.t(), {:ok, [FreeBusy.interval()]}} | DelegatedAvailability.read()]}
          | {:error, term()}
  def read_busy_intervals(client, opts) do
    config = ClientConfig.new(client)
    from = Keyword.fetch!(opts, :start_time)
    to = Keyword.fetch!(opts, :end_time)

    with {:ok, address} <- mailbox(config),
         {:ok, own} <- BusyIntervals.fetch(config, address, from, to) do
      own_read = {IntervalNormaliser.mailbox_calendar_id(), {:ok, own}}
      {:ok, [own_read | DelegatedAvailability.fetch(config, from, to)]}
    end
  end

  @impl Tymeslot.Integrations.Calendar.Provider
  def normalise_events(raw_items, context) do
    EventNormaliser.normalise_events(raw_items, context)
  end

  @impl Tymeslot.Integrations.Calendar.Provider
  def check_connectivity(client) do
    case find_folder(client) do
      {:ok, _messages} -> {:ok, %{status: :ok}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Writes one booking into the mailbox and answers the id the server gave it.

  The item id lands in `provider_event_id`, which is the column the next
  update addresses the item by; Exchange has no iCalendar uid to answer with,
  so the `CreatedEvent` carries no `uid`. Its `calendar_id` is the folder
  written to: the one `event_data[:calendar_id]` names, or the booking folder.
  A booking's, which is written under a `:creation_key`, carries the UID the
  server gave the item as its `ical_uid` (`Exchange.BookedEvent`).
  """
  @impl Tymeslot.Integrations.Calendar.Provider
  def create_event(client, event_data) do
    config = ClientConfig.new(client)
    folder = target_folder(client, config, event_data[:calendar_id])

    with {:ok, item_id} <-
           KeyedCreate.create_item(config, Writes.from_event_data(event_data), folder) do
      {:ok,
       CreatedEvent.provider_minted(item_id,
         calendar_id: to_string(folder),
         ical_uid: if(event_data[:creation_key], do: BookedEvent.ical_uid(config, item_id))
       )}
    end
  end

  @doc """
  Rewrites an event already in the mailbox.

  It is addressed by its item id, never an iCalendar uid (see the moduledoc):
  the dashboard calendar passes the id as `event_data[:provider_event_id]`
  beside the uid, a booking as the identifier itself. `{:error, :not_found}`
  when the server no longer has it, which is the signal `CalendarEventSync`
  recreates on. A change to nothing EWS holds, such as the colour, is `:ok`
  without a request.
  """
  @impl Tymeslot.Integrations.Calendar.Provider
  def update_event(client, uid, event_data) do
    changes = Writes.changes_from_event_data(event_data)

    if changes == %{} do
      :ok
    else
      client
      |> ClientConfig.new()
      |> Writes.update_item(event_data[:provider_event_id] || uid, changes)
    end
  end

  @doc """
  Removes a booking from the mailbox.

  When no item is at `item_id`, `opts[:creation_key]` has the one its create
  marked looked for (`KeyedCreate.delete_item/4`), in the folder that create
  wrote to. EWS deletes an item outright, and this provider sends no
  cancellations (see `Exchange.Requests`).
  """
  @impl Tymeslot.Integrations.Calendar.Provider
  def delete_event(client, item_id, opts) do
    config = ClientConfig.new(client)
    folder = target_folder(client, config, opts[:calendar_id])

    KeyedCreate.delete_item(config, item_id, Writes.creation_mark(opts[:creation_key]), folder)
  end

  @doc """
  Fetches one event at its item id. A move changes the id, so `:not_found`
  leaves the search by UID to `find_moved_event/2` (`Exchange.EventLookup`).
  """
  @impl Tymeslot.Integrations.Calendar.Provider
  def fetch_event(client, event_ref), do: EventLookup.fetch_event(client, event_ref)

  @doc """
  Looks for an event by its iCalendar UID, which a move keeps, in the
  selected calendars and the mailbox's other calendar folders the login can
  write to (`Exchange.EventLookup`).
  """
  @impl Tymeslot.Integrations.Calendar.Provider
  def find_moved_event(client, event_ref), do: EventLookup.find_moved_event(client, event_ref)

  @doc """
  Builds the transport config an EWS call is issued with.

  Public for `Calendar.Diagnostics` alone, which reaches `Exchange.Writes` with
  it to plant and remove audit fixtures. Nothing more than the `ClientConfig`
  conversion every read in this module performs, named for what the diagnostic
  wants rather than leaving it to construct one of its own.
  """
  @spec transport_config(CalendarIntegrationSchema.t() | map()) :: ClientConfig.t()
  def transport_config(integration), do: ClientConfig.new(integration)

  # --- Private ---

  # The reachability probe both connection callbacks run. It reads the
  # response code rather than stopping at the HTTP status, because EWS states
  # a refusal in the body: a `FindFolder` the account may not read is answered
  # with a well-formed 200 whose message says `ErrorAccessDenied`. Reporting
  # that as a working connection tells the account owner the setup succeeded
  # and leaves discovery and every sync afterwards to fail without explanation.
  #
  # The messages themselves are discarded here; the folders they carry are
  # `discover_calendars/1`'s business, and it applies the same guard through
  # `FolderDiscovery.parse_calendars/1`.
  defp find_folder(client) do
    with {:ok, doc} <- Client.call(ClientConfig.new(client), Requests.find_folder()) do
      Soap.require_success(doc, "FindFolderResponseMessage")
    end
  end

  # `GetUserAvailability` names a mailbox, so it needs an address where every
  # other operation needs only a credential. The two are not the same thing:
  # an on-premises server accepts `DOMAIN\samaccountname` as a login, and that
  # is not addressable. `provider_account_email` is the canonical column for
  # the account's own address; the username stands in only when it is itself
  # an address, and nothing stands in when neither is.
  defp mailbox(config) do
    case resolve_mailbox(config) do
      nil -> {:error, :no_mailbox_address}
      address -> {:ok, address}
    end
  end

  defp resolve_mailbox(%{provider_account_email: email}) when is_binary(email) and email != "",
    do: email

  # No catch-all: a `ClientConfig` declares both fields, so these two clauses
  # cover it, and `address_or_nil/1` takes the nil username.
  defp resolve_mailbox(%{username: username}), do: address_or_nil(username)

  defp address_or_nil(username) when is_binary(username) do
    if String.contains?(username, "@"), do: username, else: nil
  end

  defp address_or_nil(_username), do: nil

  # The availability client carries the integration it caches under; the
  # diagnostic paths hand the persisted struct over directly. Anything else
  # names no integration, and `list_events/2` refuses rather than answering an
  # empty diary.
  defp integration_id(%CalendarIntegrationSchema{id: id}), do: id
  defp integration_id(config) when is_map(config), do: Map.get(config, :calendar_integration_id)
  defp integration_id(_client), do: nil

  # The client carries the integration's whole calendar list, since
  # `AvailabilityView.of/1` does not narrow an Exchange integration.
  defp blocking_rules(id, client) do
    AvailabilityView.rules([
      %{
        id: id,
        provider: Map.get(client, :provider),
        calendar_list: Map.get(client, :calendar_list)
      }
    ])
  end

  defp target_folder(client, config, calendar_id) do
    chosen_folder(calendar_id) || config.booking_folder_id || BookingFolder.resolve(client)
  end

  # The folder a create asked for by name. "primary" is the placeholder for an
  # account's own calendar and names no EWS folder; "calendar" is how the item
  # read files the mailbox's default one.
  defp chosen_folder(calendar_id) when calendar_id in [nil, "", "primary"], do: nil
  defp chosen_folder("calendar"), do: :calendar
  defp chosen_folder(calendar_id), do: calendar_id

  defp selected_calendar_ids(integration) do
    integration
    |> Map.get(:calendar_list, [])
    |> Enum.filter(& &1.selected)
    |> Enum.map(& &1.id)
    |> Enum.reject(&(&1 in [nil, ""]))
  end
end
