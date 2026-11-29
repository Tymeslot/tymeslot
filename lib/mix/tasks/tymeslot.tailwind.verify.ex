defmodule Mix.Tasks.Tymeslot.Tailwind.Verify do
  @moduledoc """
  Checks the downloaded Tailwind executable against a committed SHA-256.

  `mix tailwind.install` fetches the executable from GitHub releases without
  verifying it, and every asset build then runs it. This task compares the
  installed file with the checksum recorded below for the configured version
  and target. On a mismatch it deletes the file and raises, so the build stops
  and `tailwind.install --if-missing` downloads it afresh on the next run
  instead of skipping a file that failed the check.

  Runs as part of `mix assets.setup`, straight after `tailwind.install`.

  ## Bumping Tailwind

  Change `version:` under `config :tailwind` and replace the entry in
  `@checksums` with the new release's hashes. Take them from the release's
  `sha256sums.txt` and confirm them against the digests GitHub lists for the
  same assets:

      gh api repos/tailwindlabs/tailwindcss/releases/tags/vX.Y.Z \\
        --jq '.assets[] | "\\(.digest) \\(.name)"'

  When `config :tailwind, path:` points at an executable installed by other
  means, the task skips the check: that file is not one `tailwind.install`
  downloaded.
  """
  @shortdoc "Checks the Tailwind executable's SHA-256"

  use Mix.Task

  @checksums %{
    "4.3.5" => %{
      "linux-arm64" => "ffcd0d21dbd7c605dc12743ff0c0b47debc963c86b399674084c1c8f2c96ecad",
      "linux-arm64-musl" => "564dad3028c029b0c69042c66a7a79873ed7289b73fcb7b37973fbf79cb9a32f",
      "linux-x64" => "e47695cee3f0d90623a91f3939b08bdee610eb5ad99340adff9d4145b284d6cc",
      "linux-x64-musl" => "bb050edd13f15006d872a9bb1772b908618a8df6806d30bf095cba26a09e640b",
      "macos-arm64" => "f3f4f5d1727e2b693b8f1c9a1492b5dd87008c86ea286bee1589cb458e6235fc",
      "macos-x64" => "a63702686a3ed048b3135d84a73be49ea9d47f880c9b20e54b3ef60934ad8cdf",
      "windows-x64.exe" => "2803583268c53f4713e89943e211081fddb186c0a4a7d07b5c342c6ae853ec95"
    }
  }

  @chunk_bytes 1_048_576

  @impl Mix.Task
  def run(_args) do
    if Application.get_env(:tailwind, :path) do
      Mix.shell().info("Tailwind :path is configured; skipping the checksum check")
    else
      version = Tailwind.configured_version()
      expected = expected_checksum!(version, Tailwind.configured_target())
      verify_file!(Tailwind.bin_path(version), expected)
    end
  end

  @doc false
  @spec expected_checksum!(String.t(), String.t()) :: String.t()
  def expected_checksum!(version, target) do
    get_in(@checksums, [version, target]) ||
      Mix.raise("""
      No SHA-256 is recorded for Tailwind #{version} (#{target}).
      Add the release's checksums to @checksums in #{inspect(__MODULE__)}.
      """)
  end

  @doc false
  @spec verify_file!(Path.t(), String.t()) :: :ok
  def verify_file!(path, expected) do
    unless File.regular?(path) do
      Mix.raise("Tailwind is not installed at #{path}; run `mix tailwind.install` first")
    end

    case sha256(path) do
      ^expected ->
        :ok

      actual ->
        File.rm!(path)

        Mix.raise("""
        The Tailwind executable at #{path} failed its checksum check and was deleted.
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
