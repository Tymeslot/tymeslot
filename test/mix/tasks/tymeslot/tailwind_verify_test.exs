defmodule Mix.Tasks.Tymeslot.Tailwind.VerifyTest do
  use ExUnit.Case, async: true

  @moduletag :security
  @moduletag :tmp_dir

  alias Mix.Tasks.Tymeslot.Tailwind.Verify

  describe "verify_file!/2" do
    test "accepts a file whose SHA-256 matches", %{tmp_dir: dir} do
      path = write!(dir, "tailwind")
      expected = sha256("tailwind")

      assert Verify.verify_file!(path, expected) == :ok
      assert File.exists?(path)
    end

    test "deletes a file whose SHA-256 does not match, then raises", %{tmp_dir: dir} do
      path = write!(dir, "tampered")
      expected = sha256("tailwind")

      assert_raise Mix.Error, ~r/failed its checksum check/, fn ->
        Verify.verify_file!(path, expected)
      end

      refute File.exists?(path)
    end

    test "raises when nothing is installed", %{tmp_dir: dir} do
      assert_raise Mix.Error, ~r/not installed/, fn ->
        Verify.verify_file!(Path.join(dir, "missing"), "00")
      end
    end
  end

  describe "expected_checksum!/2" do
    test "has checksums for the configured version on the build targets" do
      version = Tailwind.configured_version()

      for target <- ~w(linux-x64 linux-arm64) do
        assert Verify.expected_checksum!(version, target) =~ ~r/\A[0-9a-f]{64}\z/
      end
    end

    test "raises for a version with no recorded checksums" do
      assert_raise Mix.Error, ~r/No SHA-256 is recorded for Tailwind 0\.0\.0/, fn ->
        Verify.expected_checksum!("0.0.0", "linux-x64")
      end
    end
  end

  defp sha256(data), do: Base.encode16(:crypto.hash(:sha256, data), case: :lower)

  defp write!(dir, contents) do
    path = Path.join(dir, "tailwind-bin")
    File.write!(path, contents)
    path
  end
end
