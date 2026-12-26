defmodule TymeslotWeb.Themes.Shared.PaymentReturnTest do
  use Tymeslot.DataCase, async: true

  @moduletag :payments
  @moduletag :themes

  import Tymeslot.Factory

  alias TymeslotWeb.Themes.Shared.PaymentReturn

  describe "booking_path/2" do
    test "names a private type once" do
      user = insert(:user)
      profile = insert(:profile, user: user, username: "payment-return")
      private = insert(:meeting_type, user: user, name: "Coaching", is_private: true)
      meeting = insert(:meeting, organizer_user_id: user.id, meeting_type_id: private.id)

      assert PaymentReturn.booking_path(profile, meeting) == "/payment-return/coaching"
    end
  end

  describe "progress/1" do
    test "a booking still waiting on its payment or on the organiser's approval is waiting" do
      assert PaymentReturn.progress(:loading) == :waiting
      assert PaymentReturn.progress(:awaiting_approval) == :waiting
    end

    test "a confirmed booking is confirmed" do
      assert PaymentReturn.progress(:confirmed) == :confirmed
    end

    test "a booking that will not go ahead has ended" do
      for outcome <- [:failed, :declined, :expired, :cancelled] do
        assert PaymentReturn.progress(outcome) == :ended, "#{outcome} should be :ended"
      end
    end
  end
end
