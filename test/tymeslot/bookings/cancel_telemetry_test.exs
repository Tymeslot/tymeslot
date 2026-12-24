defmodule Tymeslot.Bookings.CancelTelemetryTest do
  @moduledoc """
  Cancellations counted as telemetry: who cancelled, and that a cancellation
  is counted once it has committed, never when it was refused, rolled back or
  already made.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :bookings

  import Mox
  import Tymeslot.MeetingTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Test.TelemetryCapture
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    :ok
  end

  describe "telemetry" do
    test "counts a cancellation once it has committed" do
      ref = TelemetryCapture.attach([[:tymeslot, :booking, :cancelled]])
      %{user: user} = create_user_with_profile()
      meeting = insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600})

      assert {:ok, _cancelled} = Cancel.execute(Repo.get_by!(MeetingSchema, uid: meeting.uid))

      assert_received {[:tymeslot, :booking, :cancelled], ^ref, %{count: 1}, %{by: :booker}}
      refute_received {[:tymeslot, :booking, :cancelled], ^ref, _measurements, _metadata}
    end

    test "counts a cancellation by the host as cancelled by the host" do
      ref = TelemetryCapture.attach([[:tymeslot, :booking, :cancelled]])
      %{user: user} = create_user_with_profile()
      meeting = insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600})

      assert {:ok, _cancelled} =
               Cancel.execute(Repo.get_by!(MeetingSchema, uid: meeting.uid), caller: :organizer)

      assert_received {[:tymeslot, :booking, :cancelled], ^ref, %{count: 1}, %{by: :host}}
    end

    test "counts the deletion of a calendar event as cancelled by the external calendar" do
      ref = TelemetryCapture.attach([[:tymeslot, :booking, :cancelled]])
      %{user: user} = create_user_with_profile()
      meeting = insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600})

      assert {:ok, %{status: :cancelled}} =
               Cancel.execute_external(Repo.get_by!(MeetingSchema, uid: meeting.uid))

      assert_received {[:tymeslot, :booking, :cancelled], ^ref, %{count: 1},
                       %{by: :external_calendar}}
    end

    test "counts a cancellation settled in the same transaction once it commits" do
      ref = TelemetryCapture.attach([[:tymeslot, :booking, :cancelled]])
      %{user: user} = create_user_with_profile()
      meeting = insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600})
      loaded = Repo.get_by!(MeetingSchema, uid: meeting.uid)

      assert {:ok, %{status: :cancelled}, :settled} =
               Cancel.execute_settling(loaded, fn _cancelled -> {:ok, :settled} end,
                 caller: :organizer
               )

      assert_received {[:tymeslot, :booking, :cancelled], ^ref, %{count: 1}, %{by: :host}}
      refute_received {[:tymeslot, :booking, :cancelled], ^ref, _measurements, _metadata}
    end

    test "counts nothing when the settlement rolls the cancellation back" do
      ref = TelemetryCapture.attach([[:tymeslot, :booking, :cancelled]])
      %{user: user} = create_user_with_profile()
      meeting = insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600})
      loaded = Repo.get_by!(MeetingSchema, uid: meeting.uid)

      assert {:error, :refund_failed} =
               Cancel.execute_settling(loaded, fn _cancelled -> {:error, :refund_failed} end,
                 caller: :organizer
               )

      assert Repo.get!(MeetingSchema, meeting.id).status == :confirmed
      refute_received {[:tymeslot, :booking, :cancelled], ^ref, _measurements, _metadata}
    end

    test "leaves a cancellation inside a caller's transaction for that caller to count" do
      ref = TelemetryCapture.attach([[:tymeslot, :booking, :cancelled]])
      %{user: user} = create_user_with_profile()
      meeting = insert_meeting_for_user(user, %{start_offset: 3600, duration: 3600})

      assert {:ok, {:ok, %{status: :cancelled}}} =
               Repo.transaction(fn ->
                 Cancel.execute(Repo.get_by!(MeetingSchema, uid: meeting.uid))
               end)

      refute_received {[:tymeslot, :booking, :cancelled], ^ref, _measurements, _metadata}
    end

    test "does not count a booking cancelled before it was paid for" do
      ref = TelemetryCapture.attach([[:tymeslot, :booking, :cancelled]])
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          status: :awaiting_payment,
          start_offset: 3600,
          duration: 3600
        })

      assert {:ok, %{status: :cancelled}} =
               Cancel.execute(Repo.get_by!(MeetingSchema, uid: meeting.uid), caller: :organizer)

      refute_received {[:tymeslot, :booking, :cancelled], ^ref, _measurements, _metadata}
    end

    test "counts a booking paid for since the caller read it" do
      ref = TelemetryCapture.attach([[:tymeslot, :booking, :cancelled]])
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{
          status: :awaiting_payment,
          start_offset: 3600,
          duration: 3600
        })

      unpaid_copy = Repo.get_by!(MeetingSchema, uid: meeting.uid)
      unpaid_copy |> Changeset.change(status: :confirmed) |> Repo.update!()

      assert {:ok, %{status: :cancelled}} = Cancel.execute(unpaid_copy, caller: :organizer)

      assert_received {[:tymeslot, :booking, :cancelled], ^ref, %{count: 1}, %{by: :host}}
    end

    test "does not count a meeting that was already cancelled" do
      ref = TelemetryCapture.attach([[:tymeslot, :booking, :cancelled]])
      %{user: user} = create_user_with_profile()

      meeting =
        insert_meeting_for_user(user, %{status: :cancelled, start_offset: 3600, duration: 3600})

      assert {:error, :already_cancelled} =
               Cancel.execute(Repo.get_by!(MeetingSchema, uid: meeting.uid))

      refute_received {[:tymeslot, :booking, :cancelled], ^ref, _measurements, _metadata}
    end
  end
end
