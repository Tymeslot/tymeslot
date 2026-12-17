defmodule Tymeslot.MeetingPayments.ConnectAccountsTelemetryTest do
  use Tymeslot.DataCase, async: true

  @moduletag :database
  @moduletag :payments
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.StripeConnectTestHelpers

  alias Tymeslot.MeetingPayments.ConnectAccounts
  alias Tymeslot.StripeStub
  alias Tymeslot.Test.TelemetryCapture

  @connect_event [:tymeslot, :meeting_payments, :connect]

  setup :enable_meeting_payments

  test "starting onboarding is reported as started" do
    user = insert(:user)
    ref = TelemetryCapture.attach([@connect_event])

    assert {:ok, _started} = ConnectAccounts.start_onboarding(user, recent_auth(user))

    assert_received {@connect_event, ^ref, %{count: 1}, %{stage: :started, reason: :none}}
  end

  test "a refused start is reported with its reason" do
    user = insert(:user)
    ref = TelemetryCapture.attach([@connect_event])

    assert {:error, :reauthentication_required} = ConnectAccounts.start_onboarding(user, [])

    assert_received {@connect_event, ^ref, %{count: 1},
                     %{stage: :refused, reason: :reauthentication_required}}

    with_scoped_config(:tymeslot, meeting_payments_enabled: false)

    assert {:error, :feature_disabled} =
             ConnectAccounts.start_onboarding(user, recent_auth(user))

    assert_received {@connect_event, ^ref, %{count: 1},
                     %{stage: :refused, reason: :feature_disabled}}

    refute_received {@connect_event, ^ref, _measurements, _metadata}
  end

  test "a completed callback is reported as connected" do
    user = insert(:user)
    state = started_state(user)
    expect_exchange("code_tel", "acct_TEL")
    expect_retrieve("acct_TEL", %{"country" => "FR", "default_currency" => "eur"})
    ref = TelemetryCapture.attach([@connect_event])

    assert {:ok, _account} = ConnectAccounts.complete_oauth_callback(user, "code_tel", state)

    assert_received {@connect_event, ^ref, %{count: 1}, %{stage: :connected, reason: :none}}
    refute_received {@connect_event, ^ref, _measurements, _metadata}
  end

  test "a refused callback is reported with its reason" do
    user = insert(:user)
    state = started_state(user)
    expect_exchange("code_bad", {:error, :invalid_grant})
    ref = TelemetryCapture.attach([@connect_event])

    assert {:error, :invalid_grant} =
             ConnectAccounts.complete_oauth_callback(user, "code_bad", state)

    assert_received {@connect_event, ^ref, %{count: 1},
                     %{stage: :refused, reason: :invalid_grant}}

    assert {:error, :invalid_state} =
             ConnectAccounts.complete_oauth_callback(user, "code", state <> "x")

    assert_received {@connect_event, ^ref, %{count: 1},
                     %{stage: :refused, reason: :invalid_state}}
  end

  test "a failed account read is reported as oauth_failed" do
    user = insert(:user)
    state = started_state(user)
    expect_exchange("code_one", "acct_FR")
    StripeStub.stub(:retrieve_account, {:transport_error, :timeout})
    ref = TelemetryCapture.attach([@connect_event])

    assert {:error, :oauth_failed} =
             ConnectAccounts.complete_oauth_callback(user, "code_one", state)

    assert_received {@connect_event, ^ref, %{count: 1}, %{stage: :refused, reason: :oauth_failed}}
  end

  test "an authorisation Stripe sent the host back from with an error is reported as cancelled" do
    user = insert(:user)
    state = started_state(user)
    ref = TelemetryCapture.attach([@connect_event])

    assert :ok = ConnectAccounts.cancel_oauth(user, state)

    assert_received {@connect_event, ^ref, %{count: 1}, %{stage: :refused, reason: :cancelled}}

    assert :ok = ConnectAccounts.cancel_oauth(user, state)
    assert :ok = ConnectAccounts.cancel_oauth(user, "forged")
    refute_received {@connect_event, ^ref, _measurements, _metadata}
  end
end
