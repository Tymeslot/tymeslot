defmodule Tymeslot.Integrations.Calendar.Exchange.AvailabilityIntegrationTest do
  @moduledoc """
  Exercises the whole path an Exchange mailbox's busy time travels to reach a
  booking page: `ClientManager.clients/1` resolving the integration to the
  whole-mailbox client `build_client_configs/1` produces,
  `Exchange.Provider.list_events/2` answering it from the local event cache,
  and the slot engine dropping the slots that interval covers.

  The HTTP client is stubbed to `flunk/1` for the whole module, so the two
  halves of the design are pinned by the same tests: the cache is read, and
  the network is not. A regression that puts the live `FindItem`/`GetItem`
  read back behind the callback fails here on the flunk rather than on a
  subtle difference in the events returned.
  """

  use Tymeslot.DataCase, async: true

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.ConfigTestHelpers

  @moduletag :integration
  @moduletag :integrations
  @moduletag :calendar

  alias Ecto.Changeset
  alias Tymeslot.Availability.Offer
  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.EventRole
  alias Tymeslot.Integrations.Calendar.Exchange.Provider
  alias Tymeslot.Integrations.Calendar.Runtime.ClientManager
  alias Tymeslot.Security.Encryption

  setup do
    # The test environment routes every calendar fetch to `CalendarMock`; the
    # booking page has to reach the real provider read for any of this to mean
    # anything.
    with_scoped_config(:tymeslot, :calendar_module, nil)

    test_pid = self()

    # `Tymeslot.DataCase` installs a benign transport-error stub. Replacing it
    # is the point of this module: an Exchange availability read that reaches
    # the network must fail the test, not degrade quietly.
    stub(Tymeslot.HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
      send(test_pid, :live_http_call)
      flunk("the availability path made a live EWS call; it must read the cache")
    end)

    %{user: user, profile: profile} = create_bookable_profile()

    integration =
      insert(:calendar_integration,
        user: user,
        provider: "exchange",
        base_url: "https://mail.example.com/EWS/Exchange.asmx",
        username_encrypted: Encryption.encrypt("user@example.com"),
        password_encrypted: Encryption.encrypt("secret"),
        provider_account_email: "user@example.com",
        calendar_list: [],
        is_active: true
      )

    %{user: user, profile: profile, integration: integration}
  end

  describe "ClientManager.clients/1 for an Exchange mailbox" do
    test "yields one whole-mailbox client carrying the integration id", %{
      user: user,
      integration: integration
    } do
      # `ProviderRegistry.create_client/3` round-trips the config
      # `build_client_configs/1` returns through `new/1`, so this asserts the
      # shape that actually reaches `list_events/2`. Losing the integration id
      # on that hop is what would leave the cache read with nothing to look up.
      assert [%{provider_type: :exchange, client: client, provider_module: Provider}] =
               ClientManager.clients(user.id)

      assert client.calendar_integration_id == integration.id
    end
  end

  describe "list_events/2" do
    test "refuses a client that names no integration rather than reporting a free diary" do
      assert {:error, :no_calendar_integration_id} =
               Provider.list_events(%{base_url: "https://mail.example.com/EWS/Exchange.asmx"},
                 start_time: DateTime.utc_now(),
                 end_time: DateTime.add(DateTime.utc_now(), 7, :day)
               )

      refute_received :live_http_call
    end
  end

  describe "a cached busy interval on the booking page" do
    test "removes every slot the schedule would otherwise offer, touching no network", %{
      profile: profile,
      integration: integration
    } do
      busy_date = next_bookable_weekday(10)
      free_date = next_bookable_weekday(20)

      cache_row(integration, EventRole.busy_only(), busy_date, "exchange-busy-1")

      # Anchor: the schedule has to offer something before "offers nothing" on
      # the busy day says anything at all.
      assert {:ok, free_slots} = slots_for(free_date, profile)

      assert free_slots != [],
             "the schedule offered nothing even before the busy interval was applied"

      assert {:ok, busy_slots} = slots_for(busy_date, profile)

      assert busy_slots == [],
             "the mailbox was busy all day yet slots were still offered: #{inspect(busy_slots)}"

      refute_received :live_http_call
    end

    test "an item row the provider knows to be incomplete never blocks a slot", %{
      profile: profile,
      integration: integration
    } do
      # A `display_only` row is a `FindItem`/`GetItem` result. On some servers a
      # recurring series comes back as a single master dated to its first
      # occurrence, so blocking on those dates frees up every later occurrence
      # and blocks a day the mailbox may well be free. The availability read
      # must not see them at all.
      item_date = next_bookable_weekday(30)

      cache_row(integration, EventRole.display_only(), item_date, "exchange-item-1")

      assert {:ok, slots} = slots_for(item_date, profile)

      assert slots != [],
             "an incomplete item row reached availability and closed the day"

      refute_received :live_http_call
    end
  end

  describe "the owner's blocking choice for the mailbox" do
    # Exchange answers busy time for the mailbox from its main calendar, so
    # that calendar's choice decides, whether or not it is shown; the other
    # folders' choices decide nothing.
    for {label, main, expect_busy?} <- [
          {"blocks with only another folder shown, as before the choice existed",
           %{selected: false}, true},
          {"blocks while the main calendar is hidden but set to block",
           %{selected: false, blocks_availability: true}, true},
          {"does not block once the main calendar is set not to",
           %{selected: true, blocks_availability: false}, false}
        ] do
      test "#{label}", %{profile: profile, integration: integration} do
        set_folders(integration, unquote(Macro.escape(main)))
        busy_date = next_bookable_weekday(10)
        cache_row(integration, EventRole.busy_only(), busy_date, "exchange-busy-choice")

        assert {:ok, slots} = slots_for(busy_date, profile)
        assert slots == [] == unquote(expect_busy?)
        refute_received :live_http_call
      end
    end
  end

  describe "another person's mailbox" do
    # Busy time read from a delegated mailbox is cached under its calendar,
    # apart from the login's own, so each blocks only while its own calendar
    # is set to: the host's choice for their main calendar decides nothing
    # about Alex's, and Alex's nothing about theirs.
    for {label, main, alex, own_busy?, alex_busy?} <- [
          {"blocks while the host's main calendar does not",
           %{selected: true, blocks_availability: false},
           %{selected: true, blocks_availability: true}, false, true},
          {"does not block while set to show only, though the host's main calendar does",
           %{selected: true, blocks_availability: true},
           %{selected: true, blocks_availability: false}, true, false},
          {"does not block once switched off, whatever is still cached for it",
           %{selected: true, blocks_availability: true},
           %{selected: false, blocks_availability: true}, true, false},
          {"blocks beside the host's own when both block",
           %{selected: false, blocks_availability: true},
           %{selected: true, blocks_availability: true}, true, true}
        ] do
      test "#{label}", %{profile: profile, integration: integration} do
        set_calendars(integration, [
          struct!(
            %CalendarEntry{id: "main", name: "Calendar", primary: true},
            unquote(Macro.escape(main))
          ),
          struct!(
            %CalendarEntry{id: "alex-cal", name: "Calendar", owner_address: "alex@example.com"},
            unquote(Macro.escape(alex))
          )
        ])

        own_date = next_bookable_weekday(10)
        alex_date = next_bookable_weekday(20)
        cache_row(integration, EventRole.busy_only(), own_date, "exchange-own", "mailbox")
        cache_row(integration, EventRole.busy_only(), alex_date, "exchange-alex", "alex-cal")

        assert {:ok, own_slots} = slots_for(own_date, profile)
        assert {:ok, alex_slots} = slots_for(alex_date, profile)

        assert own_slots == [] == unquote(own_busy?)
        assert alex_slots == [] == unquote(alex_busy?)
        refute_received :live_http_call
      end
    end
  end

  # --- Helpers ---

  defp set_calendars(integration, calendar_list) do
    integration
    |> Changeset.change(calendar_list: calendar_list)
    |> Repo.update!()
  end

  defp set_folders(integration, main) do
    integration
    |> Changeset.change(
      calendar_list: [
        struct!(%CalendarEntry{id: "main", name: "Calendar", primary: true}, main),
        %CalendarEntry{id: "team", name: "Team", selected: true, blocks_availability: false}
      ]
    )
    |> Repo.update!()
  end

  # The whole business day the bookable profile offers (11:00–17:00 Etc/UTC),
  # so a row covering it leaves no slot behind for a rounding difference to
  # rescue.
  defp cache_row(integration, role, date, uid, calendar_id \\ "calendar") do
    insert(:provider_calendar_event,
      calendar_integration: integration,
      provider: "exchange",
      provider_calendar_id: calendar_id,
      role: role,
      uid: uid,
      summary: "Busy",
      all_day: false,
      start_at: DateTime.new!(date, ~T[11:00:00.000000], "Etc/UTC"),
      end_at: DateTime.new!(date, ~T[17:00:00.000000], "Etc/UTC")
    )
  end

  defp slots_for(date, profile) do
    Offer.slots_for_date(%{profile: profile, user_timezone: "Etc/UTC"}, Date.to_iso8601(date), 30)
  end
end
