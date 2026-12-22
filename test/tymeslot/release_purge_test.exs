defmodule Tymeslot.ReleasePurgeTest do
  @moduledoc "The release helper an operator runs to purge custom sender credentials."

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails

  import ExUnit.CaptureIO

  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.EmailSendingTestHelpers
  alias Tymeslot.Release
  alias Tymeslot.Workers.EmailWorker

  setup do
    identity =
      EmailSendingTestHelpers.saved_smtp_settings(
        insert(:user),
        %{
          "host" => "smtp.example.com",
          "username" => "smtp-login",
          "password" => "smtp-secret",
          "from_address" => "bookings@example.com",
          "from_name" => "Booking brand"
        },
        enabled: true
      )

    %{identity: identity}
  end

  test "purges, prints the counts for the operator's terminal and returns them",
       %{identity: identity} do
    {result, output} = with_io(&Release.purge_custom_sender_credentials/0)

    assert result == {:ok, %{purged: 1, notified: 1, revoked: 0, revoke_failed: 0}}

    assert output ==
             "custom sender identities purged: 1, owners notified: 1, " <>
               "Google access withdrawn: 0, not withdrawn: 0\n"

    assert %{username_encrypted: nil} = Repo.get!(SendingIdentitySchema, identity.id)
    assert [_notice] = all_enqueued(worker: EmailWorker)
  end

  test "passes notify: false through, for a rehearsal on a copy" do
    {result, output} =
      with_io(fn -> Release.purge_custom_sender_credentials(notify: false) end)

    assert result == {:ok, %{purged: 1, notified: 0, revoked: 0, revoke_failed: 0}}
    assert output =~ "owners notified: 0"
    assert all_enqueued(worker: EmailWorker) == []
  end

  test "outside the running node, the guard it runs behind refuses with the rpc hint" do
    assert_raise RuntimeError, ~r/use `bin\/tymeslot rpc`, not `eval`/, fn ->
      Release.ensure_running!([{:kernel, ~c"", ~c""}])
    end
  end
end
