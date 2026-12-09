defmodule Tymeslot.Integrations.Calendar.Outlook.SharedCalendarDiscoveryTest do
  @moduledoc """
  Discovery of the calendars other people share with or delegate to a
  Microsoft 365 account.

  Graph lists them from `/me/calendars` alongside the account's own, each
  with the `owner` it belongs to. A calendar is labelled with its owner only
  when that owner is someone else: the account's own calendars keep both
  owner fields `nil`, which is what every reader takes to mean "yours".
  """

  use Tymeslot.DataCase, async: true

  @moduletag :calendar
  @moduletag :integrations

  import Mox

  alias Tymeslot.Integrations.Calendar.Outlook.Provider

  setup :verify_on_exit!

  @account_email "host@example.com"

  test "an own calendar under an alias of the account's address is not labelled" do
    integration = outlook_integration(@account_email)

    stub_calendars([
      %{
        "id" => "own-default",
        "name" => "Calendar",
        "canEdit" => true,
        "canShare" => true,
        "isDefaultCalendar" => true,
        "owner" => %{"name" => "Host", "address" => "host@corp.example.com"}
      },
      %{
        "id" => "own-projects",
        "name" => "Projects",
        "canEdit" => true,
        "canShare" => true,
        "isDefaultCalendar" => false,
        "owner" => %{"name" => "Host", "address" => "host@corp.example.com"}
      }
    ])

    assert {:ok, calendars} = Provider.discover_calendars(integration)

    for calendar <- calendars do
      assert %{owner_name: nil, owner_address: nil} = calendar
    end
  end

  test "labels shared and delegated calendars with their owner, and the account's own with none" do
    integration = outlook_integration(@account_email)

    stub_calendars([
      %{
        "id" => "own-default",
        "name" => "Calendar",
        "canEdit" => true,
        "canShare" => true,
        "isDefaultCalendar" => true,
        "owner" => %{"name" => "Host", "address" => @account_email}
      },
      %{
        "id" => "alex-delegated",
        "name" => "Calendar",
        "canEdit" => true,
        "canShare" => false,
        "isDefaultCalendar" => false,
        "owner" => %{"name" => "Alex Smith", "address" => "alex@example.com"}
      },
      %{
        "id" => "jo-read-only",
        "name" => "Calendar",
        "canEdit" => false,
        "canShare" => false,
        "isDefaultCalendar" => false,
        "owner" => %{"name" => "Jo Bloggs", "address" => "jo@example.com"}
      }
    ])

    assert {:ok, calendars} = Provider.discover_calendars(integration)
    by_id = Map.new(calendars, &{&1.id, &1})

    assert %{owner_name: nil, owner_address: nil, read_only: false} = by_id["own-default"]

    assert %{owner_name: "Alex Smith", owner_address: "alex@example.com", read_only: false} =
             by_id["alex-delegated"]

    assert %{owner_name: "Jo Bloggs", owner_address: "jo@example.com", read_only: true} =
             by_id["jo-read-only"]
  end

  test "the account's own calendar is never labelled when its email is unknown" do
    integration = outlook_integration(nil)

    stub_calendars([
      %{
        "id" => "own-default",
        "name" => "Calendar",
        "canEdit" => true,
        "isDefaultCalendar" => true,
        "owner" => %{"name" => "Host", "address" => @account_email}
      },
      %{
        "id" => "own-second",
        "name" => "Birthdays",
        "canEdit" => true,
        "canShare" => true,
        "isDefaultCalendar" => false,
        "owner" => %{"name" => "Host", "address" => @account_email}
      },
      %{
        "id" => "alex-delegated",
        "name" => "Calendar",
        "canEdit" => true,
        "canShare" => false,
        "isDefaultCalendar" => false,
        "owner" => %{"name" => "Alex Smith", "address" => "alex@example.com"}
      }
    ])

    assert {:ok, calendars} = Provider.discover_calendars(integration)
    by_id = Map.new(calendars, &{&1.id, &1})

    assert %{owner_name: nil, owner_address: nil} = by_id["own-default"]
    assert %{owner_name: nil, owner_address: nil} = by_id["own-second"]

    assert %{owner_name: "Alex Smith", owner_address: "alex@example.com"} =
             by_id["alex-delegated"]
  end

  test "an owner address differing only in case is the account's own" do
    integration = outlook_integration("Host@Example.com")

    # Neither `canShare` nor `isDefaultCalendar` marks it as the account's
    # own, so only the address comparison can.
    stub_calendars([
      %{
        "id" => "own-second",
        "name" => "Team rota",
        "canEdit" => true,
        "canShare" => false,
        "isDefaultCalendar" => false,
        "owner" => %{"name" => "Host", "address" => "host@EXAMPLE.com"}
      }
    ])

    assert {:ok, [calendar]} = Provider.discover_calendars(integration)
    assert %{owner_name: nil, owner_address: nil} = calendar
  end

  test "a calendar without an owner address that the account cannot share is labelled by name" do
    integration = outlook_integration(@account_email)

    stub_calendars([
      %{
        "id" => "nameless-share",
        "name" => "Calendar",
        "canEdit" => false,
        "canShare" => false,
        "isDefaultCalendar" => false,
        "owner" => %{"name" => "Alex Smith"}
      }
    ])

    assert {:ok, [calendar]} = Provider.discover_calendars(integration)
    assert %{owner_name: "Alex Smith", owner_address: nil} = calendar
  end

  defp outlook_integration(email) do
    insert(:calendar_integration,
      user: insert(:user),
      provider: "outlook",
      provider_account_email: email
    )
  end

  defp stub_calendars(calendars) do
    expect(OutlookCalendarAPIMock, :list_calendars, fn _integration -> {:ok, calendars} end)
  end
end
