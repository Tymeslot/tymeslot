defmodule Tymeslot.Workers.ChatWorkerDeliveryLogTest do
  @moduledoc """
  A Slack or Telegram message that went out but whose delivery log could not
  be written. The job fails and runs again, and must not send it twice.
  """
  # The trigger is a schema change, rolled back with the test.
  use Tymeslot.DataCase, async: false

  @moduletag :automation
  @moduletag :workers
  @moduletag sync: :migrations

  import Mox
  import Tymeslot.Factory
  import Tymeslot.WorkerTestHelpers

  alias Tymeslot.Workers.SlackWorker
  alias Tymeslot.Workers.TelegramWorker

  setup :verify_on_exit!

  setup do
    user = insert(:user)
    %{user: user, meeting: insert(:meeting, organizer_user_id: user.id)}
  end

  for {worker, factory, table} <- [
        {SlackWorker, :slack_integration, "slack_deliveries"},
        {TelegramWorker, :telegram_integration, "telegram_deliveries"}
      ] do
    @worker worker
    @factory factory
    @table table

    test "#{inspect(worker)} sends the message once", %{user: user, meeting: meeting} do
      integration = insert(@factory, user: user)

      job =
        persisted_job(@worker, %{
          "integration_id" => integration.id,
          "event_type" => "meeting.created",
          "meeting_id" => meeting.id
        })

      # The Mox expectation fails the test on a second send.
      expect(Tymeslot.HTTPClientMock, :post, 1, fn _url, _body, _headers, _opts ->
        {:ok, %{status: 200, body: ~s({"ok":true})}}
      end)

      fail_delivery_log_inserts(@table)
      assert_raise Postgrex.Error, fn -> @worker.perform(job) end

      Repo.query!("DROP TRIGGER test_reject_delivery_log ON #{@table}")
      assert :ok = @worker.perform(%{job | attempt: 2})
    end
  end

  defp fail_delivery_log_inserts(table) do
    Repo.query!("""
    CREATE FUNCTION test_reject_delivery_log() RETURNS trigger AS $$
    BEGIN RAISE EXCEPTION 'delivery log unavailable'; END;
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER test_reject_delivery_log BEFORE INSERT ON #{table}
    FOR EACH ROW EXECUTE FUNCTION test_reject_delivery_log()
    """)
  end
end
