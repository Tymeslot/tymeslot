defmodule Tymeslot.MeetingPayments.PaymentsAccessTest do
  @moduledoc """
  `MeetingPayments.payments_access/2`: which hosts keep a payments screen,
  and how much of it. A host who lost meeting payments still owes the
  refunds they took money for, so a Connect account or an outstanding
  refund keeps the screen open for settling up.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :payments

  import Tymeslot.Factory

  alias Tymeslot.MeetingPayments

  setup do
    %{user: insert(:user)}
  end

  test "a host allowed payments has the whole screen", %{user: user} do
    assert MeetingPayments.payments_access(user.id, true) == :full
  end

  test "a host without access who has a Connect account settles up", %{user: user} do
    insert(:connect_account, user: user, details_submitted: true, charges_enabled: true)

    assert MeetingPayments.payments_access(user.id, false) == :settle_only
  end

  test "a host without access or an account who owes a refund settles up", %{user: user} do
    insert(:paid_booking_payment, host_user_id: user.id, meeting: insert(:cancelled_meeting))

    assert MeetingPayments.payments_access(user.id, false) == :settle_only
  end

  test "a host without access and nothing to settle has no screen", %{user: user} do
    # A payment for a meeting still going ahead is owed to nobody, and a
    # placeholder row is a Connect that never reached Stripe.
    insert(:paid_booking_payment,
      host_user_id: user.id,
      meeting: insert(:meeting, status: :confirmed)
    )

    insert(:connect_account, user: user, provider_account_id: nil)

    assert MeetingPayments.payments_access(user.id, false) == :none
  end

  test "another host's outstanding refund settles nothing for this one", %{user: user} do
    insert(:paid_booking_payment,
      host_user_id: insert(:user).id,
      meeting: insert(:cancelled_meeting)
    )

    assert MeetingPayments.payments_access(user.id, false) == :none
  end
end
