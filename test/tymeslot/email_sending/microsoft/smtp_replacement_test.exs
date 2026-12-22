defmodule Tymeslot.EmailSending.Microsoft.SmtpReplacementTest do
  @moduledoc """
  An owner with a connected Microsoft account moves to their own SMTP server:
  the settings are tested against a real relay dialogue and then take the
  account's place, or fail the test and leave it as it was.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :emails
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailSendingTestHelpers

  alias Tymeslot.AppEnv
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{Sender, SendingIdentitySchema}
  alias Tymeslot.Test.FakeSmtpRelay

  @smtp %{
    "host" => "smtp.example.com",
    "port" => "587",
    "security" => "starttls",
    "username" => "smtp-login",
    "password" => "smtp-secret",
    "from_address" => "bookings@example.com",
    "from_name" => "Bookings"
  }

  # Points the owner's server at the local relay.
  defmodule Destination do
    @moduledoc false
    @behaviour Tymeslot.EmailSending.Destination

    @impl Tymeslot.EmailSending.Destination
    def resolve(_host, _port) do
      {:ok,
       %{address: {127, 0, 0, 1}, port: AppEnv.get_env(:tymeslot, :smtp_replacement_test_port)}}
    end
  end

  setup_all do
    %{certificates: FakeSmtpRelay.certificates(~c"smtp.example.com")}
  end

  setup :offer_microsoft_sending

  setup %{certificates: certificates} do
    with_scoped_config(:tymeslot,
      custom_sender_destination_module: Destination,
      custom_sender_cacertfile: certificates.cacertfile
    )

    owner = custom_sender_owner()
    %{owner: owner, connected: owner |> saved_microsoft_identity() |> Repo.reload!()}
  end

  test "tested SMTP settings replace the account and drop its tokens",
       %{owner: owner, connected: connected, certificates: certificates} do
    use_relay(starttls: certificates, auth_users: %{"smtp-login" => "smtp-secret"})

    assert {:ok, %{method: :smtp, enabled: true}} = save(owner, connected)
    assert_receive {:smtp_relay, {:message, _test_message}}, 2_000

    stored = Repo.reload!(connected)
    assert stored.revision == connected.revision + 1
    assert %{access_token_encrypted: nil, refresh_token_encrypted: nil} = stored
    assert %{provider_account_id: nil, oauth_scope: nil, token_expires_at: nil} = stored
    assert stored.provider_account_email == nil

    assert SendingIdentitySchema.decrypt_credential(stored, :password) == {:ok, "smtp-secret"}

    assert {:ok, %Sender{method: :smtp, from_address: "bookings@example.com"}} =
             EmailSending.resolve_booking_sender(%{organizer_user_id: owner.id})
  end

  test "SMTP settings that fail their test leave the account connected",
       %{owner: owner, connected: connected, certificates: certificates} do
    use_relay(starttls: certificates, auth: :reject)

    assert {:error, :authentication_failed} = save(owner, connected)
    assert Repo.reload!(connected) == connected
  end

  defp save(owner, connected) do
    EmailSending.test_and_save_settings(
      owner,
      @smtp,
      {connected.id, connected.revision},
      recent_auth(owner)
    )
  end

  defp use_relay(options) do
    relay = FakeSmtpRelay.start(options)
    with_scoped_config(:tymeslot, smtp_replacement_test_port: relay.port)
  end
end
