defmodule Mix.Tymeslot.VerifiedWatcherTest do
  # Mix.shell/1 is global, so this module cannot run beside others.
  use ExUnit.Case, async: false

  @moduletag :security
  @moduletag :tmp_dir
  @moduletag sync: [:file_system, :global_state]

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

  describe "run_verified/4" do
    # Both stand-ins read their behaviour from the calling process, which is
    # the test process, so no global state is shared between tests.
    defmodule StandInPackage do
      @moduledoc false

      @spec bin_path() :: Path.t()
      def bin_path, do: Process.get(:stand_in_bin_path)

      @spec install() :: :ok
      def install do
        send(self(), :installed)
        File.write!(bin_path(), "stand-in")
      end

      @spec run(atom(), [String.t()]) :: non_neg_integer()
      def run(profile, args) do
        send(self(), {:ran, profile, args})
        Process.get(:stand_in_exit_status)
      end
    end

    defmodule StandInVerifier do
      @moduledoc false

      @spec run([String.t()]) :: :ok
      def run([]) do
        case Process.get(:stand_in_check) do
          :pass -> :ok
          {:fail, reason} -> raise Mix.Error, reason
        end
      end
    end

    setup %{tmp_dir: dir} do
      path = Path.join(dir, "stand-in-bin")
      Process.put(:stand_in_bin_path, path)
      Process.put(:stand_in_exit_status, 7)

      previous_shell = Mix.shell()
      Mix.shell(Mix.Shell.Process)

      on_exit(fn ->
        Mix.shell(previous_shell)
        :persistent_term.erase({VerifiedWatcher, path})
      end)
    end

    test "runs the profile with its args after a passing check and returns the exit status" do
      Process.put(:stand_in_check, :pass)

      assert VerifiedWatcher.run_verified(
               StandInPackage,
               StandInVerifier,
               :default,
               ["--watch"]
             ) == 7

      assert_received :installed
      assert_received {:ran, :default, ["--watch"]}
      refute_received {:mix_shell, :error, _}
    end

    test "stops with :shutdown and names the profile and reason after a failed check" do
      Process.put(:stand_in_check, {:fail, "checksum mismatch for the stand-in"})

      assert catch_exit(
               VerifiedWatcher.run_verified(
                 StandInPackage,
                 StandInVerifier,
                 :marketing,
                 ["--watch"]
               )
             ) == :shutdown

      refute_received {:ran, _, _}
      assert_received {:mix_shell, :error, [message]}
      assert message =~ "Not starting the"
      assert message =~ "marketing watcher"
      assert message =~ "checksum mismatch for the stand-in"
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
