defmodule Tymeslot.EmailSending.Google.RevocationTest do
  @moduledoc """
  When an owner removes the Google account they send from, its access is
  withdrawn at Google too, unless that would also end a connection that is
  staying.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :emails
  @moduletag :integration
  @moduletag :security

  import Tymeslot.EmailSendingTestHelpers
  import Tymeslot.Test.OAuthProviderStub, only: [authorise_params: 1, stub_provider: 1]

  alias Plug.Conn
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{AccountConnection, SendingIdentitySchema}
  alias Tymeslot.Security.Encryption

  @smtp %{
    "host" => "smtp.example.com",
    "username" => "smtp-login",
    "password" => "smtp-secret",
    "from_address" => "bookings@example.com",
    "from_name" => "Bookings"
  }

  setup :offer_google_sending
  setup :offer_microsoft_sending

  setup do
    test_pid = self()

    stub_provider(%{
      "/revoke" => fn conn ->
        send(test_pid, {:revoked, URI.decode_query(conn.assigns.raw_body)["token"]})
        Conn.send_resp(conn, 200, "")
      end,
      "/token" => %{
        "access_token" => "granted-access-token",
        "refresh_token" => "granted-refresh-token",
        "expires_in" => 3600,
        "scope" => "openid https://www.googleapis.com/auth/gmail.send",
        "id_token" => id_token(%{"sub" => "google-sub-1", "email" => "holly@gmail.com"})
      },
      "/gmail/v1/users/me/messages/send" => %{"id" => "message-1"}
    })

    %{owner: custom_sender_owner()}
  end

  test "deleting the account withdraws its access", %{owner: owner} do
    connected = saved_google_identity(owner)

    assert :ok = EmailSending.delete_settings(owner, version(connected))
    assert_receive {:revoked, "stored-refresh-token"}, 5_000
  end

  test "a delete that changes nothing withdraws nothing", %{owner: owner} do
    connected = saved_google_identity(owner)

    assert {:error, :stale} =
             EmailSending.delete_settings(owner, {connected.id, connected.revision + 1})

    assert no_revocation?()
  end

  test "the owner's calendar on the same Google account keeps its access", %{owner: owner} do
    connected = saved_google_identity(owner)

    insert(:calendar_integration,
      user: owner,
      provider: "google",
      provider_account_id: connected.provider_account_id,
      refresh_token_encrypted: Encryption.encrypt("calendar-refresh")
    )

    assert :ok = EmailSending.delete_settings(owner, version(connected))
    assert no_revocation?()
  end

  test "another user sending through the same Google account keeps theirs", %{owner: owner} do
    connected = saved_google_identity(owner)
    saved_google_identity(insert(:user), provider_account_id: connected.provider_account_id)

    assert :ok = EmailSending.delete_settings(owner, version(connected))
    assert no_revocation?()
  end

  test "connecting another Google account withdraws the access of the one it replaces",
       %{owner: owner} do
    saved_google_identity(owner, provider_account_id: "google-sub-2")

    assert {:ok, _settings} = connect(owner)
    assert_receive {:revoked, "stored-refresh-token"}, 5_000

    assert Repo.get_by!(SendingIdentitySchema, user_id: owner.id).provider_account_id ==
             "google-sub-1"
  end

  # A revoke would end the access just given.
  test "connecting the same Google account again withdraws nothing", %{owner: owner} do
    saved_google_identity(owner, provider_account_id: "google-sub-1")

    assert {:ok, _settings} = connect(owner)
    assert no_revocation?()
  end

  test "an SMTP or Microsoft identity has nothing to withdraw", %{owner: owner} do
    smtp = saved_smtp_settings(owner, @smtp)
    other = custom_sender_owner()
    microsoft = saved_microsoft_identity(other)

    assert :ok = EmailSending.delete_settings(owner, version(smtp))
    assert :ok = EmailSending.delete_settings(other, version(microsoft))
    assert no_revocation?()
  end

  defp connect(owner) do
    {:ok, url} = AccountConnection.start(:google, owner, recent_auth(owner))
    AccountConnection.complete(:google, "code", authorise_params(url)["state"], owner)
  end

  defp version(identity), do: {identity.id, identity.revision}

  # Google is called from a supervised task the test process started, so a
  # revocation that was going to happen has a task running until it has.
  defp no_revocation? do
    for pid <- Task.Supervisor.children(Tymeslot.TaskSupervisor), mine?(pid) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end

    refute_received {:revoked, _token}
    true
  end

  defp mine?(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> self() in Keyword.get(dictionary, :"$callers", [])
      nil -> false
    end
  end
end
