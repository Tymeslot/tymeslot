defmodule Tymeslot.EmailSending.PurgeTest do
  @moduledoc """
  The operator purge removes every stored custom sender credential, tells
  each affected owner, and leaves bookings on the platform sender.
  """

  # async: false: `:shared_test_process` and the feature config are global.
  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :integration
  @moduletag sync: [:app_env, :mailbox]

  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.Test.OAuthProviderStub, only: [stub_provider: 1]

  alias Ecto.Changeset
  alias Plug.Conn
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{Sender, SendingIdentitySchema}
  alias Tymeslot.EmailSendingTestHelpers
  alias Tymeslot.Workers.EmailWorker

  setup :verify_on_exit!

  setup do
    with_config(:tymeslot, custom_sender_enabled: true)

    enabled = identity(enabled: true)
    disabled = identity()
    never_tested = identity(tested_revision: nil, tested_at: nil)

    %{identities: [enabled, disabled, never_tested]}
  end

  test "purge disables every identity and removes every credential", %{identities: identities} do
    assert {:ok, %{purged: 3, notified: 3}} = EmailSending.purge_all_credentials()

    for before <- identities do
      purged = Repo.get!(SendingIdentitySchema, before.id)

      assert %{enabled: false, username_encrypted: nil, password_encrypted: nil} = purged
      assert %{tested_revision: nil, tested_at: nil} = purged
      assert purged.revision == before.revision + 1
      # The owner keeps what they need to set up again.
      assert {purged.host, purged.from_address, purged.from_name} ==
               {before.host, before.from_address, before.from_name}
    end
  end

  test "purge emails each affected owner", %{identities: identities} do
    EmailSending.purge_all_credentials()

    jobs = all_enqueued(worker: EmailWorker, args: %{"action" => "send_custom_sender_changed"})

    assert Enum.map(jobs, & &1.args["change"]) == ["purged", "purged", "purged"]

    assert jobs |> Enum.map(& &1.args["user_id"]) |> Enum.sort() ==
             identities |> Enum.map(& &1.user_id) |> Enum.sort()
  end

  test "the owner receives the purge notice when its job runs", %{identities: [identity | _]} do
    stub_with(Tymeslot.EmailServiceMock, Tymeslot.Emails.EmailService)
    Application.put_env(:swoosh, :shared_test_process, self())
    on_exit(fn -> Application.delete_env(:swoosh, :shared_test_process) end)

    EmailSending.purge_all_credentials()

    job =
      [worker: EmailWorker, args: %{"user_id" => identity.user_id}]
      |> all_enqueued()
      |> hd()

    assert :ok = perform_job(EmailWorker, job.args)
    assert_received {:email, email}
    assert email.subject == "The credentials for your custom sender were removed"
    assert email.text_body =~ "the operator of this Tymeslot instance removed"
  end

  test "purge removes a connected account's tokens and tells its owner to withdraw access" do
    EmailSendingTestHelpers.offer_microsoft_sending()
    connected = EmailSendingTestHelpers.saved_microsoft_identity(insert(:user), enabled: false)

    assert {:ok, %{purged: 4}} = EmailSending.purge_all_credentials()

    purged = Repo.get!(SendingIdentitySchema, connected.id)
    assert %{access_token_encrypted: nil, refresh_token_encrypted: nil} = purged
    assert %{token_expires_at: nil, tested_revision: nil, tested_at: nil} = purged
    assert purged.provider_account_email == connected.provider_account_email

    assert [%{args: %{"change" => "purged_microsoft"}} = job] =
             all_enqueued(worker: EmailWorker, args: %{"user_id" => connected.user_id})

    stub_with(Tymeslot.EmailServiceMock, Tymeslot.Emails.EmailService)
    assert :ok = perform_job(EmailWorker, job.args)
    assert_received {:email, email}
    assert email.subject == "Your Microsoft account was disconnected from sending"

    assert email.text_body =~
             "remove Tymeslot from the apps that can access your Microsoft account"

    assert {:ok, %{purged: 0}} = EmailSending.purge_all_credentials()
  end

  describe "a connected Google account" do
    setup do
      EmailSendingTestHelpers.offer_google_sending()
      %{connected: EmailSendingTestHelpers.saved_google_identity(insert(:user))}
    end

    test "loses its access at Google before its tokens are deleted, shared or not",
         %{connected: connected} do
      test_pid = self()

      insert(:calendar_integration,
        user: insert(:user),
        provider: "google",
        provider_account_id: connected.provider_account_id
      )

      stub_provider(%{
        "/revoke" => fn conn ->
          send(test_pid, {:held, Repo.reload!(connected).refresh_token_encrypted != nil})
          Conn.send_resp(conn, 200, "")
        end
      })

      assert {:ok, %{purged: 4, revoked: 1, revoke_failed: 0}} =
               EmailSending.purge_all_credentials()

      assert_received {:provider_request, "POST", "/revoke", %{"token" => "stored-refresh-token"},
                       nil}

      assert_received {:held, true}
      assert %{refresh_token_encrypted: nil, enabled: false} = Repo.reload!(connected)
    end

    test "is reported to its owner, with what else has to be reconnected",
         %{connected: connected} do
      stub_provider(%{"/revoke" => %{}})
      EmailSending.purge_all_credentials()

      assert [%{args: %{"change" => "purged_google"}} = job] =
               all_enqueued(worker: EmailWorker, args: %{"user_id" => connected.user_id})

      stub_with(Tymeslot.EmailServiceMock, Tymeslot.Emails.EmailService)
      assert :ok = perform_job(EmailWorker, job.args)
      assert_received {:email, email}
      assert email.subject == "Your Google account was disconnected from sending"
      assert email.text_body =~ "calendars or Google Meet, reconnect those too"
    end

    test "is purged even when Google does not withdraw the access", %{connected: connected} do
      stub_provider(%{"/revoke" => &Conn.send_resp(&1, 503, "")})

      assert {:ok, %{purged: 4, revoked: 0, revoke_failed: 1}} =
               EmailSending.purge_all_credentials()

      assert Repo.reload!(connected).refresh_token_encrypted == nil
    end

    test "counts a token no key can read as access not withdrawn", %{connected: connected} do
      connected |> Changeset.change(provider_account_id: "another-account") |> Repo.update!()

      assert {:ok, %{purged: 4, revoked: 0, revoke_failed: 1}} =
               EmailSending.purge_all_credentials()

      refute_received {:provider_request, _method, _path, _params, _authorization}
    end

    test "keeps its access at Google in a rehearsal, whose tokens are the real ones" do
      assert {:ok, %{purged: 4, revoked: 0, revoke_failed: 0}} =
               EmailSending.purge_all_credentials(notify: false)

      refute_received {:provider_request, _method, _path, _params, _authorization}
    end
  end

  test "a purged identity resolves to the platform sender", %{identities: [enabled | _]} do
    owner = %{organizer_user_id: enabled.user_id}
    assert {:ok, %Sender{kind: :custom_sender}} = EmailSending.resolve_booking_sender(owner)

    EmailSending.purge_all_credentials()

    assert {:ok, %Sender{kind: :platform}} = EmailSending.resolve_booking_sender(owner)
  end

  # Refused because the purged identity is disabled; the revision bump,
  # pinned by the first test, is the second line of defence.
  test "a send already holding the purged identity is refused, as it is now disabled",
       %{identities: [enabled | _]} do
    in_flight = Sender.from_settings(enabled)
    assert {:ok, %{password: "smtp-secret"}} = EmailSending.delivery_credentials(in_flight)

    EmailSending.purge_all_credentials()

    assert {:error, :settings_changed} = EmailSending.delivery_credentials(in_flight)
  end

  test "notify: false sends nothing", %{identities: identities} do
    assert {:ok, %{purged: 3, notified: 0}} = EmailSending.purge_all_credentials(notify: false)

    assert all_enqueued(worker: EmailWorker) == []

    assert SendingIdentitySchema
           |> Repo.all()
           |> Enum.map(& &1.username_encrypted)
           |> Enum.all?(&is_nil/1)

    assert Repo.aggregate(SendingIdentitySchema, :count) == length(identities)
  end

  test "running it again purges and emails only what was saved since" do
    EmailSending.purge_all_credentials()
    saved_since = identity(enabled: true)

    assert {:ok, %{purged: 1, notified: 1}} = EmailSending.purge_all_credentials()

    assert [_notice] =
             all_enqueued(worker: EmailWorker, args: %{"user_id" => saved_since.user_id})

    assert length(all_enqueued(worker: EmailWorker)) == 4
    assert {:ok, %{purged: 0, notified: 0}} = EmailSending.purge_all_credentials()
  end

  test "the revision bump stops past the highest revision a sender may carry" do
    at_ceiling = identity(revision: 2_147_483_646, tested_revision: 2_147_483_646)
    beyond = identity(revision: 2_147_483_647, tested_revision: 2_147_483_647)

    EmailSending.purge_all_credentials(notify: false)

    assert Repo.get!(SendingIdentitySchema, at_ceiling.id).revision == 2_147_483_647
    assert Repo.get!(SendingIdentitySchema, beyond.id).revision == 2_147_483_647
  end

  test "works through more identities than one batch holds" do
    for _identity <- 1..498, do: identity()

    assert {:ok, %{purged: 501, notified: 501}} = EmailSending.purge_all_credentials()
    assert length(all_enqueued(worker: EmailWorker)) == 501

    assert Repo.aggregate(
             from(s in SendingIdentitySchema, where: not is_nil(s.username_encrypted)),
             :count
           ) == 0
  end

  defp identity(overrides \\ []) do
    EmailSendingTestHelpers.saved_smtp_settings(
      insert(:user),
      %{
        "host" => "smtp.example.com",
        "username" => "smtp-login",
        "password" => "smtp-secret",
        "from_address" => "bookings@example.com",
        "from_name" => "Booking brand"
      },
      overrides
    )
  end
end
