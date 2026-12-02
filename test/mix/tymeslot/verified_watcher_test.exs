defmodule Mix.Tymeslot.VerifiedWatcherTest do
  use ExUnit.Case, async: true

  @moduletag :security
  @moduletag :tmp_dir

  alias Mix.Tasks.Tymeslot.Tailwind.Verify
  alias Mix.Tymeslot.VerifiedWatcher

  @expected Base.encode16(:crypto.hash(:sha256, "tailwind"), case: :lower)

  describe "ensure_verified/3" do
    setup %{tmp_dir: dir} do
      key = {VerifiedWatcher, Path.join(dir, "tailwind-bin")}
      on_exit(fn -> :persistent_term.erase(key) end)
    end

    test "installs a missing executable, then checks it", %{tmp_dir: dir} do
      path = Path.join(dir, "tailwind-bin")

      assert VerifiedWatcher.ensure_verified(path, installer(path, "tailwind"), verifier(path)) ==
               :ok

      assert_received :installed
      assert File.read!(path) == "tailwind"
    end

    test "checks an installed executable without downloading it again", %{tmp_dir: dir} do
      path = Path.join(dir, "tailwind-bin")
      File.write!(path, "tailwind")

      assert VerifiedWatcher.ensure_verified(path, installer(path, "tailwind"), verifier(path)) ==
               :ok

      refute_received :installed
    end

    test "refuses and deletes an installed executable that fails the check", %{tmp_dir: dir} do
      path = Path.join(dir, "tailwind-bin")
      File.write!(path, "tampered")

      assert {:error, message} =
               VerifiedWatcher.ensure_verified(path, installer(path, "tailwind"), verifier(path))

      assert message =~ "failed its checksum check"
      refute_received :installed
      refute File.exists?(path)
    end

    test "refuses and deletes a download that fails the check", %{tmp_dir: dir} do
      path = Path.join(dir, "tailwind-bin")

      assert {:error, message} =
               VerifiedWatcher.ensure_verified(path, installer(path, "tampered"), verifier(path))

      assert message =~ "failed its checksum check"
      refute File.exists?(path)
    end

    test "downloads once when several watchers start together", %{tmp_dir: dir} do
      path = Path.join(dir, "tailwind-bin")
      test = self()

      # The first install waits for :go, so a second watcher reaching the
      # install while it is in flight would show up as a second :installing.
      install = fn ->
        send(test, {:installing, self()})

        receive do
          :go -> File.write!(path, "tailwind")
        end
      end

      first = Task.async(fn -> VerifiedWatcher.ensure_verified(path, install, verifier(path)) end)
      assert_receive {:installing, installer_pid}

      second =
        Task.async(fn -> VerifiedWatcher.ensure_verified(path, install, verifier(path)) end)

      refute_receive {:installing, _}, 200

      send(installer_pid, :go)

      assert Task.await(first) == :ok
      assert Task.await(second) == :ok
      refute_received {:installing, _}
    end
  end

  describe "ensure_verified/3 memoisation" do
    setup %{tmp_dir: dir} do
      path = Path.join(dir, "tailwind-bin")
      File.write!(path, "tailwind")
      on_exit(fn -> :persistent_term.erase({VerifiedWatcher, path}) end)
      %{path: path}
    end

    test "checks an unchanged executable once across calls", %{path: path} do
      assert VerifiedWatcher.ensure_verified(path, installer(path, "tailwind"), counting_verify()) ==
               :ok

      assert VerifiedWatcher.ensure_verified(path, installer(path, "tailwind"), counting_verify()) ==
               :ok

      assert_received :verified
      refute_received :verified
      refute_received :installed
    end

    test "checks again once the executable has changed", %{path: path} do
      assert VerifiedWatcher.ensure_verified(path, installer(path, "tailwind"), counting_verify()) ==
               :ok

      assert_received :verified

      File.write!(path, "a different, longer executable")

      assert VerifiedWatcher.ensure_verified(path, installer(path, "tailwind"), counting_verify()) ==
               :ok

      assert_received :verified
    end

    test "does not record an executable that failed its check", %{path: path} do
      failing = fn -> raise Mix.Error, "failed its checksum check" end

      assert {:error, _message} =
               VerifiedWatcher.ensure_verified(path, installer(path, "tailwind"), failing)

      assert VerifiedWatcher.ensure_verified(path, installer(path, "tailwind"), counting_verify()) ==
               :ok

      assert_received :verified
    end
  end

  defp counting_verify do
    test = self()
    fn -> send(test, :verified) end
  end

  defp installer(path, contents) do
    test = self()

    fn ->
      send(test, :installed)
      File.write!(path, contents)
    end
  end

  defp verifier(path), do: fn -> Verify.verify_file!(path, @expected) end
end
