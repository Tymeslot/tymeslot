defmodule Tymeslot.Integrations.Calendar.CalendarIntegrationSchemaDelegatedMailboxesTest do
  @moduledoc """
  The other mailboxes an Exchange login can open: how the changeset reads,
  checks and stores the list.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :database
  @moduletag :schema
  @moduletag :calendar

  import Ecto.Changeset
  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationSchema
  alias Tymeslot.Repo

  describe "changeset/2" do
    defp exchange_attrs(overrides) do
      user = insert(:user)

      Map.merge(
        %{
          name: "Work Exchange",
          provider: "exchange",
          base_url: "https://mail.example.com/EWS/Exchange.asmx",
          username: "alice",
          password: "secret",
          provider_account_email: "alice@example.com",
          user_id: user.id
        },
        overrides
      )
    end

    defp delegated_changeset(overrides) do
      CalendarIntegrationSchema.changeset(%CalendarIntegrationSchema{}, exchange_attrs(overrides))
    end

    test "defaults to an empty list" do
      assert %CalendarIntegrationSchema{}.delegated_mailboxes == []
      assert get_field(delegated_changeset(%{}), :delegated_mailboxes) == []
    end

    test "trims, lower-cases and de-duplicates, keeping the order given" do
      changeset =
        delegated_changeset(%{
          delegated_mailboxes: [" Alex@Example.com ", "sam@example.com", "ALEX@example.com", "  "]
        })

      assert changeset.valid?
      assert get_field(changeset, :delegated_mailboxes) == ["alex@example.com", "sam@example.com"]
    end

    test "persists the list and reads it back" do
      changeset = delegated_changeset(%{delegated_mailboxes: ["Alex@Example.com"]})

      assert {:ok, integration} = Repo.insert(changeset)

      assert Repo.get!(CalendarIntegrationSchema, integration.id).delegated_mailboxes == [
               "alex@example.com"
             ]
    end

    test "rejects an entry that is not a mailbox address" do
      changeset =
        delegated_changeset(%{delegated_mailboxes: ["alex@example.com", "not-an-address"]})

      refute changeset.valid?

      assert {"%{address} is not a valid mailbox address", opts} =
               changeset.errors[:delegated_mailboxes]

      assert opts[:address] == "not-an-address"
    end

    test "accepts twenty entries and rejects twenty-one" do
      twenty = for n <- 1..20, do: "person#{n}@example.com"

      assert delegated_changeset(%{delegated_mailboxes: twenty}).valid?

      changeset = delegated_changeset(%{delegated_mailboxes: twenty ++ ["person21@example.com"]})

      refute changeset.valid?

      assert {"can list at most %{count} mailboxes", opts} =
               changeset.errors[:delegated_mailboxes]

      assert opts[:count] == 20
    end

    test "rejects the account's own address whatever its case" do
      changeset =
        delegated_changeset(%{
          provider_account_email: "Alice@Example.com",
          delegated_mailboxes: ["ALICE@example.com"]
        })

      refute changeset.valid?
      assert {"is your own mailbox", _opts} = changeset.errors[:delegated_mailboxes]
    end

    test "rejects entries on a provider other than Exchange" do
      changeset =
        delegated_changeset(%{
          provider: "caldav",
          base_url: "https://caldav.example.com",
          delegated_mailboxes: ["alex@example.com"]
        })

      refute changeset.valid?

      assert {"can only be set on an Exchange integration", _opts} =
               changeset.errors[:delegated_mailboxes]
    end

    test "leaves a provider other than Exchange valid with no entries" do
      changeset =
        delegated_changeset(%{
          provider: "caldav",
          base_url: "https://caldav.example.com",
          delegated_mailboxes: []
        })

      assert changeset.valid?
    end
  end
end
