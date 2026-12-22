defmodule Tymeslot.MeetingPayments.Providers.Stripe.OnboardingRevocationTest do
  @moduledoc """
  The revocation a code exchange schedules, so that access Stripe granted to a
  connection that was never saved, or was dropped since, does not outlive it.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :database
  @moduletag :payments
  @moduletag :integration

  import Tymeslot.StripeConnectTestHelpers

  alias Tymeslot.MeetingPayments.ConnectAccountQueries
  alias Tymeslot.MeetingPayments.ConnectAccountRetirement
  alias Tymeslot.MeetingPayments.Providers.Stripe.Onboarding
  alias Tymeslot.MeetingPayments.Workers.DeauthorizeConnectAccount
  alias Tymeslot.StripeStub

  setup :enable_meeting_payments

  defp revocation_jobs(stripe_account_id) do
    all_enqueued(
      worker: DeauthorizeConnectAccount,
      args: %{stripe_account_id: stripe_account_id}
    )
  end

  test "a connection leaves an hour-long revocation that does nothing on the live row" do
    user = insert(:user)
    state = started_state(user)
    expect_exchange("code_fr", "acct_FR")
    expect_retrieve("acct_FR", %{"country" => "FR", "default_currency" => "eur"})

    assert {:ok, _account} = Onboarding.complete_oauth_callback(user, "code_fr", state)

    assert [job] = revocation_jobs("acct_FR")
    assert DateTime.diff(job.scheduled_at, DateTime.utc_now(), :second) in 3500..3601

    # No deauthorisation stub: the job fails on any OAuth request.
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :payments, with_scheduled: true)
    assert ConnectAccountQueries.live_for_user(user.id).provider_account_id == "acct_FR"
  end

  test "a save that fails after the exchange still leaves the revocation" do
    user = insert(:user)
    state = started_state(user)
    expect_exchange("code_x", "acct_RACE")

    StripeStub.expect(:retrieve_account, 1, fn request ->
      assert request.headers["stripe-account"] == "acct_RACE"
      insert(:connect_account, provider_account_id: "acct_RACE")
      snapshot("acct_RACE", %{"country" => "FR", "default_currency" => "eur"})
    end)

    assert {:error, :account_already_linked} =
             Onboarding.complete_oauth_callback(user, "code_x", state)

    assert [_job] = revocation_jobs("acct_RACE")
  end

  test "disconnecting straight after connecting moves the one job to 35 minutes" do
    user = insert(:user)
    connect_account(user, "acct_FR")

    assert {:ok, _result} = ConnectAccountRetirement.disconnect(user)

    assert [job] = revocation_jobs("acct_FR")
    assert DateTime.diff(job.scheduled_at, DateTime.utc_now(), :second) in 2000..2161
  end

  test "an unsupported currency moves the one job to now" do
    user = insert(:user)
    state = started_state(user)
    expect_exchange("code_jp", "acct_JP")
    expect_retrieve("acct_JP", %{"country" => "JP", "default_currency" => "jpy"})

    assert {:error, :unsupported_currency} =
             Onboarding.complete_oauth_callback(user, "code_jp", state)

    assert [job] = revocation_jobs("acct_JP")
    assert DateTime.diff(job.scheduled_at, DateTime.utc_now(), :second) <= 5
  end

  test "an account linked to another host enqueues nothing" do
    user = insert(:user)
    insert(:connect_account, provider_account_id: "acct_X")
    state = started_state(user)
    expect_exchange("code_x", "acct_X")

    assert {:error, :account_already_linked} =
             Onboarding.complete_oauth_callback(user, "code_x", state)

    assert revocation_jobs("acct_X") == []
  end

  test "the connection is stamped before the code is exchanged" do
    user = insert(:user)
    state = started_state(user)
    test_pid = self()

    # Waits out the second so that a stamp taken after the exchange is
    # later than `started`. A stamp taken before it may fall in the
    # previous second, so the assertion is "not later", not equality.
    expect_exchange("code_fr", fn ->
      started = DateTime.utc_now(:second)
      send(test_pid, {:exchange_started, started})
      wait_until_after(started)
      "acct_FR"
    end)

    expect_retrieve("acct_FR", %{"country" => "FR", "default_currency" => "eur"})

    assert {:ok, account} = Onboarding.complete_oauth_callback(user, "code_fr", state)

    assert_received {:exchange_started, started}
    assert DateTime.compare(account.oauth_connected_at, started) != :gt
  end

  defp wait_until_after(second) do
    if DateTime.compare(DateTime.utc_now(:second), second) == :gt,
      do: :ok,
      else: wait_until_after(second)
  end
end
