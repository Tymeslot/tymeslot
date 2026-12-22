defmodule Tymeslot.Notifications.Email.IntegrationReauthReminderTest do
  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :integrations

  import Mox
  import Tymeslot.Factory

  alias Ecto.Changeset
  alias Tymeslot.EmailServiceMock
  alias Tymeslot.Notifications.EmailHandlers

  setup :verify_on_exit!

  describe "handle_integration_reauth_reminder/1" do
    setup do
      user = insert(:user)

      integration =
        insert(:calendar_integration,
          user: user,
          provider: "google",
          is_active: true,
          needs_reauth: true,
          reauth_cause: :expired_grant,
          reauth_flagged_at: ~U[2026-12-01 09:00:00Z]
        )

      %{user: user, integration: integration}
    end

    test "reminds the owner of an integration still flagged", %{integration: integration} do
      integration_id = integration.id

      expect(EmailServiceMock, :send_integration_reauth_reminder, fn user, sent, :calendar ->
        assert user.id == integration.user_id
        assert %{id: ^integration_id} = sent
        {:ok, "sent"}
      end)

      assert :ok = remind(integration)
    end

    for {what, changes} <- [
          {"reconnected since", [needs_reauth: false, reauth_cause: nil]},
          {"reconnected and flagged again since", [reauth_flagged_at: ~U[2026-12-05 09:00:00Z]]},
          {"switched off since", [is_active: false]}
        ] do
      test "sends nothing about an integration #{what}", %{integration: integration} do
        integration
        |> Changeset.change(unquote(Macro.escape(changes)))
        |> Repo.update!()

        assert {:discard, reason} = remind(integration)
        assert EmailHandlers.expected_discard?(reason)
      end
    end

    test "sends nothing to an account pending deletion", %{user: user, integration: integration} do
      user
      |> Changeset.change(deletion_scheduled_at: DateTime.utc_now(:second))
      |> Repo.update!()

      assert {:discard, "Account pending deletion"} = remind(integration)
    end

    defp remind(integration) do
      EmailHandlers.execute_email_action("send_integration_reauth_reminder", %{
        "user_id" => integration.user_id,
        "integration_id" => integration.id,
        "integration_type" => "calendar",
        "flagged_at" => "2026-12-01T09:00:00Z"
      })
    end
  end
end
