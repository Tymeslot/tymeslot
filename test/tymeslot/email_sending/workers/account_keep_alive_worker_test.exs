defmodule Tymeslot.EmailSending.Workers.AccountKeepAliveWorkerTest do
  @moduledoc """
  A connected account that sends nothing for weeks: its access is renewed
  before its provider ends it, and a grant that is already gone is
  reported to its owner.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :workers

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailSendingTestHelpers
  import Tymeslot.Test.ClockHelpers
  import Tymeslot.Test.OAuthProviderStub, only: [stub_provider: 1]

  alias Ecto.Changeset
  alias Oban.Cron.Expression
  alias Plug.Conn
  alias Req.Test, as: ReqTest
  alias Tymeslot.AppEnv
  alias Tymeslot.Application.ObanCron
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{Sender, SendingIdentityQueries, SendingIdentitySchema}
  alias Tymeslot.EmailSending.Workers.AccountKeepAliveWorker
  alias Tymeslot.Workers.EmailWorker

  @token_path "/common/oauth2/v2.0/token"
  @smtp %{
    "host" => "smtp.example.com",
    "username" => "smtp-login",
    "password" => "smtp-secret",
    "from_address" => "bookings@example.com",
    "from_name" => "Bookings"
  }

  defmodule RefusingChecker do
    @moduledoc false

    @spec check_access(pos_integer(), atom()) :: {:error, :insufficient_plan}
    def check_access(_user_id, _feature), do: {:error, :insufficient_plan}
  end

  setup :offer_microsoft_sending

  test "a quiet account's tokens are replaced, switched on or off, at the same revision" do
    stub_provider(%{
      @token_path => %{
        "access_token" => "fresh-access-token",
        "refresh_token" => "rotated-refresh-token",
        "expires_in" => 3600
      }
    })

    on = connected(token_expires_at: days_ago(31))
    off = connected(token_expires_at: days_ago(80), enabled: false)

    assert Enum.sort(sweep()) == Enum.sort([on.id, off.id])

    for job <- keep_alive_jobs(),
        do: assert(:ok = perform_job(AccountKeepAliveWorker, job.args))

    for identity <- [on, off] do
      stored = Repo.reload!(identity)
      assert {stored.revision, stored.enabled} == {identity.revision, identity.enabled}
      assert DateTime.after?(stored.token_expires_at, DateTime.utc_now())

      assert SendingIdentitySchema.decrypt_token(stored, :refresh_token) ==
               {:ok, "rotated-refresh-token"}
    end
  end

  test "an account whose token was refused early, its expiry forgotten, is swept too" do
    identity = connected(token_expires_at: nil)
    assert sweep() == [identity.id]
  end

  test "leaves alone what needs no refresh or cannot have one" do
    connected(token_expires_at: days_ago(40))
    {:ok, %{purged: 1}} = EmailSending.purge_all_credentials()

    connected(token_expires_at: days_ago(29))
    connected(token_expires_at: days_ago(91))
    connected(token_expires_at: days_ago(40), last_error: "reconnect_required")
    saved_smtp_settings(insert(:user), @smtp, enabled: true)

    assert sweep() == []
  end

  test "an account that failed for another reason is still swept" do
    identity = connected(token_expires_at: days_ago(40), last_error: "provider_unavailable")
    assert sweep() == [identity.id]
  end

  test "a second sweep adds no job beside one still waiting" do
    identity = connected(token_expires_at: days_ago(40))

    assert sweep() == [identity.id]
    assert sweep() == [identity.id]
  end

  test "accounts are kept while the method is switched off, but not without the OAuth client" do
    identity = connected(token_expires_at: days_ago(40))

    with_scoped_config(:tymeslot, outlook_oauth: [state_secret: "state-secret"])
    with_scoped_system_env(%{"OUTLOOK_CLIENT_ID" => nil, "OUTLOOK_CLIENT_SECRET" => nil})
    assert sweep() == []

    offer_microsoft_sending()
    with_scoped_config(:tymeslot, custom_sender_microsoft_enabled: false)
    assert sweep() == [identity.id]
  end

  describe "a Google account" do
    setup :offer_google_sending

    test "is swept for as long as Google keeps an unused token, with its own client" do
      stub_provider(%{
        "/token" => %{"access_token" => "fresh-access-token", "expires_in" => 3600}
      })

      identity =
        :user
        |> insert()
        |> saved_google_identity(token_expires_at: days_ago(150))
        |> Repo.reload!()

      :user |> insert() |> saved_google_identity(token_expires_at: days_ago(181))

      assert sweep() == [identity.id]
      assert :ok = keep_alive(identity)

      assert_received {:provider_request, "POST", "/token", %{"client_id" => "google-client"},
                       nil}

      # Google sends no new refresh token; the one stored stays.
      stored = Repo.reload!(identity)
      assert DateTime.after?(stored.token_expires_at, DateTime.utc_now())

      assert SendingIdentitySchema.decrypt_token(stored, :refresh_token) ==
               {:ok, "stored-refresh-token"}
    end

    test "is left out without Google's OAuth client, and Microsoft's are not" do
      :user |> insert() |> saved_google_identity(token_expires_at: days_ago(40))
      microsoft = connected(token_expires_at: days_ago(40))

      with_scoped_config(:tymeslot, google_oauth: [state_secret: "state-secret"])
      with_scoped_system_env(%{"GOOGLE_CLIENT_ID" => nil, "GOOGLE_CLIENT_SECRET" => nil})

      assert sweep() == [microsoft.id]
    end
  end

  test "a grant that is gone is reported to its owner, once" do
    stub_provider(%{@token_path => &refuse(&1, 400, "invalid_grant")})
    identity = connected(token_expires_at: days_ago(40))

    assert :ok = keep_alive(identity)
    assert Repo.reload!(identity).last_error == "reconnect_required"

    assert [%{args: %{"category" => "reconnect_required"}}] = failing_notices(identity)

    assert sweep() == []
  end

  # The platform sends their emails, so nothing is being lost.
  for {name, config} <- [
        {"the method is switched off", [custom_sender_microsoft_enabled: false]},
        {"the feature is switched off", [custom_sender_enabled: false]},
        {"the owner's plan does not include it",
         [feature_access_checker: __MODULE__.RefusingChecker]}
      ] do
    test "a dead grant is recorded but not written about while #{name}, until it is back" do
      stub_provider(%{@token_path => &refuse(&1, 400, "invalid_grant")})
      identity = connected(token_expires_at: days_ago(40))

      restore =
        Enum.map(unquote(config), fn {key, _off} -> {key, AppEnv.get_env(:tymeslot, key)} end)

      with_scoped_config(:tymeslot, unquote(config))

      assert :ok = keep_alive(identity)
      assert Repo.reload!(identity).last_error == "reconnect_required"
      refute_enqueued(worker: EmailWorker)
      assert sweep() == []

      with_scoped_config(:tymeslot, restore)
      freeze_clock(DateTime.add(DateTime.utc_now(), 1, :hour))
      sender = Sender.from_settings(identity)

      assert :ok = EmailSending.record_delivery_outcome(sender, {:error, :reconnect_required})
      assert [_notice] = failing_notices(identity)
    end
  end

  describe "a switched-off account whose grant is gone" do
    setup do
      stub_provider(%{@token_path => &refuse(&1, 400, "invalid_grant")})
      identity = connected(token_expires_at: days_ago(40), enabled: false)
      assert sweep() == [identity.id]
      assert :ok = keep_alive(identity)
      Repo.delete_all(Oban.Job)
      %{identity: identity}
    end

    test "leaves the sweep, unannounced and otherwise unchanged", %{identity: identity} do
      assert %{last_error: "reconnect_required", last_failed_at: %DateTime{} = failed_at} =
               stored = Repo.reload!(identity)

      assert stored == %{identity | last_error: "reconnect_required", last_failed_at: failed_at}
      refute stored.failing_notice_owed
      assert sweep() == []
    end

    test "cannot be switched on without connecting it again", %{identity: identity} do
      owner = Repo.preload(identity, :user).user

      assert {:error, :reconnect_required} =
               EmailSending.enable_settings(
                 owner,
                 {identity.id, identity.revision},
                 recent_auth(owner)
               )

      refute Repo.reload!(identity).enabled
    end

    # A consent or a sign-in requirement met at the provider brings the same
    # grant back.
    test "starts afresh once its provider honours it again", %{identity: identity} do
      stub_provider(%{
        @token_path => %{"access_token" => "fresh-access-token", "expires_in" => 3600}
      })

      owner = Repo.preload(identity, :user).user

      assert {:ok, %{enabled: true, last_error: nil}} =
               EmailSending.enable_settings(
                 owner,
                 {identity.id, identity.revision},
                 recent_auth(owner)
               )

      identity
      |> Repo.reload!()
      |> Changeset.change(token_expires_at: days_ago(40))
      |> Repo.update!()

      assert sweep() == [identity.id]
    end
  end

  test "an account switched on while its dead grant was found keeps its status" do
    identity = connected(token_expires_at: days_ago(40))
    stale = %{identity | enabled: false}

    assert :ok = SendingIdentityQueries.record_dead_grant_while_off(stale, DateTime.utc_now())
    assert Repo.reload!(identity) == identity
  end

  test "an outage is retried and nobody hears of it" do
    stub_provider(%{@token_path => &refuse(&1, 503, "temporarily_unavailable")})
    identity = connected(token_expires_at: days_ago(40))

    assert {:error, :provider_unavailable} = keep_alive(identity)
    assert Repo.reload!(identity) == identity
    refute_enqueued(worker: EmailWorker)
  end

  test "an account changed since the sweep is left to its new settings" do
    identity = connected(token_expires_at: days_ago(40))

    assert :ok =
             perform_job(AccountKeepAliveWorker, %{
               "identity_id" => identity.id,
               "revision" => identity.revision + 1
             })

    refute_received {:provider_request, _method, _path, _params, _authorization}
  end

  test "the sweep runs daily" do
    assert {schedule, AccountKeepAliveWorker} =
             List.keyfind(ObanCron.base_crontab(), AccountKeepAliveWorker, 1)

    assert {:ok, expression} = Expression.parse(schedule)
    assert {MapSet.size(expression.hours), MapSet.size(expression.minutes)} == {1, 1}
    assert MapSet.size(expression.weekdays) == 7
  end

  defp failing_notices(identity) do
    all_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_custom_sender_failing", "user_id" => identity.user_id}
    )
  end

  defp connected(overrides),
    do: :user |> insert() |> saved_microsoft_identity(overrides) |> Repo.reload!()

  # The identities the sweep has a job waiting for.
  defp sweep do
    assert :ok = perform_job(AccountKeepAliveWorker, %{})
    Enum.map(keep_alive_jobs(), & &1.args["identity_id"])
  end

  defp keep_alive_jobs, do: all_enqueued(worker: AccountKeepAliveWorker)

  defp keep_alive(identity) do
    perform_job(AccountKeepAliveWorker, %{
      "identity_id" => identity.id,
      "revision" => identity.revision
    })
  end

  defp days_ago(days), do: DateTime.add(DateTime.utc_now(), -days, :day)

  defp refuse(conn, status, code),
    do: conn |> Conn.put_status(status) |> ReqTest.json(%{"error" => code})
end
