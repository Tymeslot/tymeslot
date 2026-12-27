defmodule Tymeslot.Workers.RepairMeetingTypeAddressesWorkerTest do
  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :workers
  @moduletag :meeting_types

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Repo
  alias Tymeslot.Workers.RepairMeetingTypeAddressesWorker

  defmodule FailingChecker do
    @moduledoc false
    @behaviour Tymeslot.Features.CheckerBehaviour

    @impl Tymeslot.Features.CheckerBehaviour
    def check_access(_user_id, _feature), do: raise("checker down")
  end

  setup do
    user = insert(:user)
    insert(:meeting_type, user: user, name: "Coaching", sort_order: 0)
    %{second: insert(:meeting_type, user: user, name: "Coaching!", sort_order: 1)}
  end

  test "gives a type that shares its address a link of its own", %{second: second} do
    assert :ok = perform_job(RepairMeetingTypeAddressesWorker, %{})
    refute Repo.reload!(second).slug in [nil, "coaching"]
  end

  @tag :capture_log
  test "is retried while a host could not be repaired", %{second: second} do
    with_scoped_config(:tymeslot, :feature_access_checker, FailingChecker)

    assert {:error, :hosts_not_repaired} = perform_job(RepairMeetingTypeAddressesWorker, %{})
    assert Repo.reload!(second).slug == nil
  end
end
