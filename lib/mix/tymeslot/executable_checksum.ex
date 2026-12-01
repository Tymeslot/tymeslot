defmodule Mix.Tymeslot.ExecutableChecksum do
  @moduledoc """
  Checks a downloaded build executable against a committed SHA-256.

  Shared by the tasks that verify the asset toolchain (`tymeslot.tailwind.verify`
  and `tymeslot.esbuild.verify`). Each task keeps its own table of checksums,
  keyed by version and then by target, and works out the installed path and
  target from its tool's Hex package.

  A file that fails the check is deleted before the task raises, so the
  install task's `--if-missing` downloads it afresh on the next run instead
  of keeping a file that failed.
  """

  @typedoc "SHA-256 hex digests keyed by version, then by target."
  @type checksums :: %{String.t() => %{String.t() => String.t()}}

  @chunk_bytes 1_048_576

  @doc """
  Returns the SHA-256 recorded in `checksums` for `version` and `target`.

  Raises naming `tool` and `owner`, the task module holding the table, when
  none is recorded.
  """
  @spec expected!(checksums(), String.t(), String.t(), String.t(), module()) :: String.t()
  def expected!(checksums, tool, version, target, owner) do
    get_in(checksums, [version, target]) ||
      Mix.raise("""
      No SHA-256 is recorded for #{tool} #{version} (#{target}).
      Add the release's checksums to @checksums in #{inspect(owner)}.
      """)
  end

  @doc """
  Compares the file at `path` with `expected`, deleting it and raising on a
  mismatch. `tool` names the executable in the messages.
  """
  @spec verify_file!(Path.t(), String.t(), String.t()) :: :ok
  def verify_file!(path, expected, tool) do
    unless File.regular?(path) do
      Mix.raise("#{tool} is not installed at #{path}; run `mix assets.setup` first")
    end

    case sha256(path) do
      ^expected ->
        :ok

      actual ->
        File.rm!(path)

        Mix.raise("""
        The #{tool} executable at #{path} failed its checksum check and was deleted.
          expected: #{expected}
          actual:   #{actual}
        """)
    end
  end

  defp sha256(path) do
    path
    |> File.stream!(@chunk_bytes)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end
end
