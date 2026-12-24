defmodule Tymeslot.Profiles.AvatarsLoggingTest do
  # Lowers the global Logger level to read an info line.
  use Tymeslot.DataCase, async: false

  @moduletag :profiles
  @moduletag :tmp_dir
  @moduletag sync: :logger

  alias Tymeslot.Profiles.Avatars
  alias Tymeslot.Test.LogCapture

  # A 1x1 transparent PNG.
  @pixel_png "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAC0lEQVQImWNgAAIAAAUAASImCksAAAAASUVORK5CYII="

  test "a deleted avatar file is logged against the profile it belonged to", %{tmp_dir: dir} do
    profile = insert(:profile, user: insert(:user))
    source = Path.join(dir, "avatar.png")

    upload_dir = Application.get_env(:tymeslot, :upload_directory, "uploads")
    on_exit(fn -> File.rm_rf(Path.join(upload_dir, "avatars/#{profile.id}")) end)

    upload = fn profile ->
      File.write!(source, Base.decode64!(@pixel_png))
      {:ok, updated} = Avatars.update_avatar(profile, %{path: source, client_name: "a.png"})
      updated
    end

    first = upload.(profile)
    LogCapture.attach(logger_level: :info, scope: :test)

    # Replacing the avatar deletes the old file, and removing it the new one.
    second = upload.(first)
    %{meta: replaced} = LogCapture.await_log("Upload deleted")

    {:ok, _removed} = Avatars.delete_avatar(second)
    %{meta: removed} = LogCapture.await_log("Upload deleted")

    assert replaced.context == %{
             profile_id: profile.id,
             operation: "avatar_update",
             file_type: "old_avatar"
           }

    assert removed.context == %{profile_id: profile.id, operation: "avatar_delete"}
  end
end
