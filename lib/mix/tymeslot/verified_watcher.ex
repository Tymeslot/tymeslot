defmodule Mix.Tymeslot.VerifiedWatcher do
  @moduledoc """
  Dev-server watcher entry point that checks the asset executable before
  running it.

  `Tailwind.install_and_run/2` and `Esbuild.install_and_run/2` download a
  missing executable and run it straight away, without the checksum check
  `mix assets.setup` applies. The endpoint's watchers call `install_and_run/3`
  instead, naming the package: it installs a missing executable, checks it
  with that package's verify task (`tymeslot.tailwind.verify` or
  `tymeslot.esbuild.verify`), and only then runs the profile.

  The watchers start together, so the install and the check run under a lock
  on the executable's path: one watcher downloads while the others wait, and
  none checks or runs a half-written file. A watcher whose check fails prints
  the reason and stops without restarting. The verify task has already
  deleted a file that failed, so the next watcher to reach the lock downloads
  it afresh.

  A check hashes the whole executable, which is slow, and every watcher of
  every profile shares one binary. After a check passes, the executable's
  size and modification time are kept in `:persistent_term`; a later call that
  finds the file unchanged skips the install and the check. A file that
  failed its check is never recorded, and a file replaced since the record
  differs in size or modification time, so it is checked again.
  """

  alias Mix.Tasks.Tymeslot.Esbuild.Verify, as: EsbuildVerify
  alias Mix.Tasks.Tymeslot.Tailwind.Verify, as: TailwindVerify

  @verifiers %{Esbuild => EsbuildVerify, Tailwind => TailwindVerify}

  @doc """
  Installs `package`'s executable if it is missing, checks it, then runs
  `profile` with `args`, as `package.install_and_run(profile, args)` would
  without the check.
  """
  @spec install_and_run(Esbuild | Tailwind, atom(), [String.t()]) :: non_neg_integer()
  def install_and_run(package, profile, args) do
    run_verified(package, Map.fetch!(@verifiers, package), profile, args)
  end

  # Takes the package and its verify task explicitly, so the check can be
  # exercised without the real executables. `package` provides `bin_path/0`,
  # `install/0` and `run/2`; `verifier` provides `run/1`.
  @doc false
  @spec run_verified(module(), module(), atom(), [String.t()]) :: non_neg_integer()
  def run_verified(package, verifier, profile, args) do
    case ensure_verified(package.bin_path(), &package.install/0, fn -> verifier.run([]) end) do
      :ok ->
        package.run(profile, args)

      {:error, message} ->
        Mix.shell().error("Not starting the #{inspect(package)} #{profile} watcher: #{message}")
        # A clean exit, so the endpoint does not restart the watcher in a loop.
        exit(:shutdown)
    end
  end

  @doc false
  @spec ensure_verified(Path.t(), (-> term()), (-> term())) :: :ok | {:error, String.t()}
  def ensure_verified(bin_path, install, verify) do
    # A matching identity was recorded only after this exact file passed its
    # check, so reading it without the lock is safe and spares the lock's
    # retry sleeps. Inside the lock it is read again: a watcher that waited
    # for another's check finds the record and skips its own.
    if verified?(bin_path) do
      :ok
    else
      verify_under_lock(bin_path, install, verify)
    end
  end

  defp verify_under_lock(bin_path, install, verify) do
    :global.trans(
      {{__MODULE__, bin_path}, self()},
      fn ->
        unless verified?(bin_path) do
          unless File.exists?(bin_path), do: install.()
          verify.()
          record_verified(bin_path)
        end

        :ok
      end,
      [node()]
    )
  rescue
    error in Mix.Error -> {:error, Exception.message(error)}
  end

  defp verified?(bin_path) do
    case file_identity(bin_path) do
      {:ok, identity} -> :persistent_term.get(key(bin_path), nil) == identity
      :error -> false
    end
  end

  defp record_verified(bin_path) do
    with {:ok, identity} <- file_identity(bin_path) do
      :persistent_term.put(key(bin_path), identity)
    end

    :ok
  end

  defp file_identity(bin_path) do
    case File.stat(bin_path, time: :posix) do
      {:ok, %File.Stat{size: size, mtime: mtime}} -> {:ok, {size, mtime}}
      {:error, _reason} -> :error
    end
  end

  defp key(bin_path), do: {__MODULE__, bin_path}
end
