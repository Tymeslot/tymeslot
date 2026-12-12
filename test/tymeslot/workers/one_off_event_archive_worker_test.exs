defmodule Tymeslot.Workers.OneOffEventArchiveWorkerTest do
  @moduledoc """
  The daily job archiving one-off events whose sessions are over.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :meeting_types
  @moduletag :workers

  import Tymeslot.Factory

  alias Oban.Cron.Expression
  alias Tymeslot.Infrastructure.ObanCron
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Repo
  alias Tymeslot.Workers.OneOffEventArchiveWorker

  test "archives an event whose session ended" do
    user = insert(:user)
    type = insert(:meeting_type, user: user, one_off: true, fixed_dates: true)
    ended = DateTime.add(DateTime.utc_now(), -2, :day)

    insert(:meeting,
      organizer_user_id: user.id,
      meeting_type_id: type.id,
      planned: true,
      start_time: ended,
      end_time: DateTime.add(ended, 3600)
    )

    assert :ok = perform_job(OneOffEventArchiveWorker, %{})

    assert Repo.get!(MeetingTypeSchema, type.id).is_archived
    assert Repo.aggregate(MeetingSchema, :count) == 1
  end

  # The cron service is off in test, so a typo in the schedule string or the
  # worker module would otherwise ship silently.
  test "is registered in the shared crontab with a parseable schedule" do
    assert {schedule, OneOffEventArchiveWorker} =
             List.keyfind(ObanCron.base_crontab(), OneOffEventArchiveWorker, 1)

    assert {:ok, _expression} = Expression.parse(schedule)
  end
end
