defmodule Tymeslot.Workers.SyncCalDavCalendarWorker.MissingBookingNoticeTest do
  @moduledoc """
  A booking whose event is missing, and which the account refuses to look for,
  is kept and its host told. The notice is queued with the sync's record of
  what it read: a notice that cannot be queued leaves both to the next sync.
  """

  use Tymeslot.DataCase, async: true

  @moduletag :workers
  @moduletag :calendar
  @moduletag :integration

  import Tymeslot.CalDAVMissingBookingHelpers
  import Tymeslot.CalDAVSyncTestFixtures
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Workers.EmailWorker

  @booking booking_uid()

  setup do
    with_scoped_config(:tymeslot, :http_client_module, Tymeslot.Infrastructure.HTTPClient)
    with_scoped_config(:tymeslot, :req_test_plug, {Req.Test, :tymeslot_http})
    :ok
  end

  for {read, tier} <- ["a full listing": 2, "a delta": 1] do
    test "an event missing from #{read} is reported again when its notice cannot be queued" do
      integration = integration(unquote(tier))
      meeting = booking(integration, path1())
      serve(%{deltas: %{path1() => deleted()}, failing: %{unselected() => 403}})
      assert {:snooze, wait} = sync(integration)
      later(wait)

      JobRefusal.with_refused_inserts(JobRefusal.worker(EmailWorker), :refused, fn ->
        assert {:error, _reason} = sync(integration)
      end)

      assert_kept(meeting, path1())
      assert Repo.reload!(meeting).missing_event_notice == nil
      assert @booking in cached_uids(integration)
      assert tokens(integration)[path1()] == "old"

      assert :ok = sync(integration)

      assert_kept_and_host_told(meeting, path1())
      refute @booking in cached_uids(integration)
      assert tokens(integration)[path1()] == "new"
    end
  end
end
