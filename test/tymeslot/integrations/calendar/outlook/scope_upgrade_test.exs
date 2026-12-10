defmodule Tymeslot.Integrations.Calendar.Outlook.ScopeUpgradeTest do
  @moduledoc """
  Whether an Outlook integration is offered the upgrade that grants access to
  the calendars other people share with its account.
  """

  use ExUnit.Case, async: true

  @moduletag :integrations
  @moduletag :calendar

  import Tymeslot.Factory

  alias Tymeslot.Integrations.Calendar.Outlook.Provider

  describe "needs_scope_upgrade?/1" do
    test "an Outlook scope without shared calendars needs an upgrade" do
      integration =
        build(:calendar_integration,
          provider: "outlook",
          oauth_scope:
            "https://graph.microsoft.com/Calendars.ReadWrite https://graph.microsoft.com/User.Read offline_access openid profile email"
        )

      assert Provider.needs_scope_upgrade?(integration)
    end

    test "a full-URI shared calendars grant needs no upgrade" do
      integration =
        build(:calendar_integration,
          provider: "outlook",
          oauth_scope:
            "https://graph.microsoft.com/Calendars.ReadWrite https://graph.microsoft.com/Calendars.ReadWrite.Shared offline_access"
        )

      refute Provider.needs_scope_upgrade?(integration)
    end

    # Microsoft reports granted scopes without the resource prefix in some
    # flows, and does not promise their case.
    test "a bare shared calendars grant needs no upgrade" do
      integration =
        build(:calendar_integration,
          provider: "outlook",
          oauth_scope: "Calendars.ReadWrite calendars.readwrite.shared User.Read"
        )

      refute Provider.needs_scope_upgrade?(integration)
    end

    test "an unknown scope needs no upgrade" do
      integration = build(:calendar_integration, provider: "outlook", oauth_scope: nil)

      refute Provider.needs_scope_upgrade?(integration)
    end

    test "another provider never needs an Outlook upgrade" do
      integration =
        build(:calendar_integration, provider: "google", oauth_scope: "Calendars.ReadWrite")

      refute Provider.needs_scope_upgrade?(integration)
    end
  end
end
