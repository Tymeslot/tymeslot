defmodule Mix.Tasks.Tymeslot.Esbuild.VerifyTest do
  use ExUnit.Case, async: true

  @moduletag :security
  @moduletag :tmp_dir

  alias Mix.Tasks.Tymeslot.Esbuild.Verify

  describe "verify_file!/2" do
    test "accepts a file whose SHA-256 matches", %{tmp_dir: dir} do
      path = write!(dir, "esbuild")
      expected = sha256("esbuild")

      assert Verify.verify_file!(path, expected) == :ok
      assert File.exists?(path)
    end

    test "deletes a file whose SHA-256 does not match, then raises naming both", %{tmp_dir: dir} do
      path = write!(dir, "tampered")
      expected = sha256("esbuild")
      actual = sha256("tampered")

      error =
        assert_raise Mix.Error, ~r/esbuild executable .* failed its checksum check/, fn ->
          Verify.verify_file!(path, expected)
        end

      assert error.message =~ "expected: #{expected}"
      assert error.message =~ "actual:   #{actual}"
      refute File.exists?(path)
    end

    test "raises when nothing is installed", %{tmp_dir: dir} do
      assert_raise Mix.Error, ~r/esbuild is not installed/, fn ->
        Verify.verify_file!(Path.join(dir, "missing"), "00")
      end
    end
  end

  describe "expected_checksum!/2" do
    test "has checksums for the configured version on the build and dev targets" do
      version = Esbuild.configured_version()

      for target <- ~w(linux-x64 linux-arm64 darwin-x64 darwin-arm64) do
        assert Verify.expected_checksum!(version, target) =~ ~r/\A[0-9a-f]{64}\z/
      end
    end

    test "raises for a version with no recorded checksums" do
      assert_raise Mix.Error, ~r/No SHA-256 is recorded for esbuild 0\.0\.0/, fn ->
        Verify.expected_checksum!("0.0.0", "linux-x64")
      end
    end
  end

  describe "target_of!/1" do
    test "reads the target from the installed executable's name" do
      assert Verify.target_of!("/app/_build/esbuild-linux-arm64") == "linux-arm64"
    end

    test "names the executable it cannot read a target from" do
      assert_raise Mix.Error, ~r/executable name esbuild\z/, fn ->
        Verify.target_of!("/usr/local/bin/esbuild")
      end
    end

    test "reads a recorded target from the path the esbuild package installs to" do
      target = Verify.target_of!(Esbuild.bin_path())

      assert Verify.expected_checksum!(Esbuild.configured_version(), target) =~
               ~r/\A[0-9a-f]{64}\z/
    end
  end

  defp sha256(data), do: Base.encode16(:crypto.hash(:sha256, data), case: :lower)

  defp write!(dir, contents) do
    path = Path.join(dir, "esbuild-bin")
    File.write!(path, contents)
    path
  end
end
