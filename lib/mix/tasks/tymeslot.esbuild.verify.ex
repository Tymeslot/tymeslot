defmodule Mix.Tasks.Tymeslot.Esbuild.Verify do
  @moduledoc """
  Checks the downloaded esbuild executable against a committed SHA-256.

  `mix esbuild.install` fetches the `@esbuild/<target>` package from the npm
  registry and checks it against the integrity hash and signature the
  registry serves alongside it, so it trusts the registry to say what the
  package should contain. This task pins the executable itself: it compares
  the installed file with the checksum recorded below for the configured
  version and target. On a mismatch it deletes the file and raises, so the
  build stops and `esbuild.install --if-missing` downloads it afresh on the
  next run.

  Runs as part of `mix assets.setup`, straight after `esbuild.install`.

  ## Bumping esbuild

  Change `version:` under `config :esbuild` and replace the entry in
  `@checksums` with the SHA-256 of each target's executable: `bin/esbuild`
  inside the `@esbuild/<target>` tarball (`package/esbuild.exe` for Windows).
  For each target, download the tarball the registry names, confirm its
  SHA-512 against the registry's `dist.integrity`, then hash the executable:

      npm view @esbuild/linux-x64@X.Y.Z dist.tarball dist.integrity
      curl -fsSLO https://registry.npmjs.org/@esbuild/linux-x64/-/linux-x64-X.Y.Z.tgz
      openssl dgst -sha512 -binary linux-x64-X.Y.Z.tgz | base64
      tar -xzOf linux-x64-X.Y.Z.tgz package/bin/esbuild | sha256sum

  When `config :esbuild, path:` points at an executable installed by other
  means, the task skips the check: that file is not one `esbuild.install`
  downloaded.
  """
  @shortdoc "Checks the esbuild executable's SHA-256"

  use Mix.Task

  alias Mix.Tymeslot.ExecutableChecksum

  @checksums %{
    "0.17.11" => %{
      "darwin-arm64" => "06473a7b519091f75d6c88eae9f726b032f2babeb5a0f9dbaa2e05a023dd4e68",
      "darwin-x64" => "f7d1d0ba61a5473d97192e56ac36f7f5d1fab97b1f04d8146fb20506dbcc4c41",
      "linux-arm64" => "8753841a6068b48dbb2cf532d5f2ccb7ee4521261b7114dc6cf18ecf9499eec1",
      "linux-x64" => "1ad6f4ccf8bd5498fe0c45d5b5359f7c4057592ac252e638686f8b45a90f8281",
      "win32-x64" => "13c35b8dcd9bd67c4e238748a110a313fc7364c7dca940992c15160b6dba74bc"
    }
  }

  @impl Mix.Task
  def run(_args) do
    if Application.get_env(:esbuild, :path) do
      Mix.shell().info("esbuild :path is configured; skipping the checksum check")
    else
      path = Esbuild.bin_path()
      expected = expected_checksum!(Esbuild.configured_version(), target_of!(path))
      verify_file!(path, expected)
    end
  end

  @doc false
  @spec expected_checksum!(String.t(), String.t()) :: String.t()
  def expected_checksum!(version, target),
    do: ExecutableChecksum.expected!(@checksums, "esbuild", version, target, __MODULE__)

  @doc false
  @spec verify_file!(Path.t(), String.t()) :: :ok
  def verify_file!(path, expected), do: ExecutableChecksum.verify_file!(path, expected, "esbuild")

  # The package keeps its target detection private but names the executable
  # after it, `esbuild-<target>`, which is also the npm package's suffix.
  @doc false
  @spec target_of!(Path.t()) :: String.t()
  def target_of!(path) do
    case Path.basename(path) do
      "esbuild-" <> target -> target
      name -> Mix.raise("Cannot tell the esbuild target from the executable name #{name}")
    end
  end
end
