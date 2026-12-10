defmodule Tymeslot.Notifications.Email.ReauthNoticeUnreadableCredentialsTest do
  @moduledoc """
  An integration whose stored credentials no longer decrypt, from the flag
  through the drained email queue to the "Reconnect required" email in its
  owner's inbox. The notice is sent from the row as stored, since it reads
  no credential, so a row that will never decrypt again still reaches its
  owner.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :integration
  @moduletag :integrations
  @moduletag :emails
  @moduletag :security

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Integrations.Calendar.CalendarIntegrationQueries
  alias Tymeslot.Integrations.Calendar.Management
  alias Tymeslot.Integrations.Video
  alias Tymeslot.Integrations.Video.VideoIntegrationQueries
  alias Tymeslot.Notifications.EmailHandlers

  setup do
    with_scoped_config(:tymeslot, :email_service_module, Tymeslot.Emails.EmailService)
    %{user: insert(:user)}
  end

  # Bytes no configured key opens. The leading version byte is fixed at 0:
  # one naming a key missing from the keyring (1, say) reads as the
  # operator's mistake, which is neither flagged nor emailed.
  defp unreadable, do: <<0>> <> :crypto.strong_rand_bytes(39)

  test "a calendar's owner is emailed once its unreadable credentials are flagged", %{user: user} do
    integration =
      insert(:calendar_integration,
        user: user,
        provider: "caldav",
        needs_reauth: false,
        username_encrypted: unreadable(),
        password_encrypted: unreadable()
      )

    assert {:error, :requires_reencryption, stored} =
             CalendarIntegrationQueries.get(integration.id)

    assert {:discard, _reason} = Management.handle_reauth_required(stored)

    assert %{success: 1, failure: 0, discard: 0} = Oban.drain_queue(queue: :emails)
    assert_reconnect_email(user.email, "CalDAV")
  end

  test "a video integration's owner is emailed once its unreadable credentials are flagged", %{
    user: user
  } do
    integration =
      insert(:video_integration,
        user: user,
        provider: "mirotalk",
        needs_reauth: false,
        api_key_encrypted: unreadable()
      )

    assert {:error, :requires_reencryption, stored} = VideoIntegrationQueries.get(integration.id)
    assert {:discard, _reason} = Video.handle_reauth_required(stored)

    assert %{success: 1, failure: 0, discard: 0} = Oban.drain_queue(queue: :emails)
    assert_reconnect_email(user.email, "MiroTalk P2P")
  end

  test "the notice is discarded for an unflagged row that does not decrypt", %{user: user} do
    # Read as stored, the row says there is nothing to reconnect, and the
    # notice neither flags it nor sends.
    integration =
      insert(:calendar_integration,
        user: user,
        provider: "caldav",
        needs_reauth: false,
        username_encrypted: unreadable(),
        password_encrypted: unreadable()
      )

    assert {:discard, "Integration no longer needs reauth"} =
             EmailHandlers.execute_email_action("send_integration_reauth_notification", %{
               "user_id" => user.id,
               "integration_id" => integration.id,
               "integration_type" => "calendar"
             })

    assert {:error, :requires_reencryption, %{needs_reauth: false}} =
             CalendarIntegrationQueries.get(integration.id)

    refute_received {:email, _email}
  end

  defp assert_reconnect_email(address, provider) do
    assert_received {:email, %Swoosh.Email{to: [{_name, ^address}], subject: subject} = email}
    assert subject == "Reconnect your #{provider} integration"
    assert email.text_body =~ "could not be decrypted"
    refute_received {:email, _another}
  end
end
