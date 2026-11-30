defmodule Tymeslot.Infrastructure.ReleaseEnvTest do
  @moduledoc """
  `rel/env.sh.eex` is sourced by every `bin/tymeslot` command, in every
  image. Without it the node listens on all interfaces with the cookie fixed
  into `releases/COOKIE` at build time, which every pull of a published image
  can read, so anything on the container's network can run code in the app.

  These render the template the way `mix release` does and source it under
  `set -e`, as the release script does, then read what it exported: the
  loopback-only distribution settings, and a per-install cookie that a later
  command (a `docker exec` shell running `rpc`) reads back unchanged.
  """

  use ExUnit.Case, async: true

  import Bitwise, only: [&&&: 2]

  @moduletag :infrastructure
  @moduletag :tmp_dir

  @template Path.expand("../../../rel/env.sh.eex", __DIR__)

  describe "distribution" do
    test "binds epmd and the listener to loopback and names the node by that address",
         %{tmp_dir: tmp_dir} do
      env = source!(tmp_dir, [{"ELIXIR_ERL_OPTIONS", "+fnu"}])

      assert env["ERL_EPMD_ADDRESS"] == "127.0.0.1"
      assert env["ELIXIR_ERL_OPTIONS"] == "+fnu -kernel inet_dist_use_interface {127,0,0,1}"
      assert env["RELEASE_DISTRIBUTION"] == "name"
      assert env["RELEASE_NODE"] == "tymeslot@127.0.0.1"
    end

    test "adds the interface option without a stray separator when none were set",
         %{tmp_dir: tmp_dir} do
      env = source!(tmp_dir)

      assert env["ELIXIR_ERL_OPTIONS"] == "-kernel inet_dist_use_interface {127,0,0,1}"
    end
  end

  describe "cookie" do
    test "is generated on first use and kept readable by its owner alone",
         %{tmp_dir: tmp_dir} do
      env = source!(tmp_dir)
      file = cookie_file(tmp_dir)

      assert env["RELEASE_COOKIE"] =~ ~r/\A[0-9a-f]{64}\z/
      assert File.read!(file) == env["RELEASE_COOKIE"]
      assert (File.stat!(file).mode &&& 0o777) == 0o600
    end

    test "is the same for every later command", %{tmp_dir: tmp_dir} do
      first = source!(tmp_dir)["RELEASE_COOKIE"]

      assert source!(tmp_dir)["RELEASE_COOKIE"] == first
    end

    test "differs between installs", %{tmp_dir: tmp_dir} do
      one = Path.join(tmp_dir, "one")
      two = Path.join(tmp_dir, "two")
      File.mkdir_p!(one)
      File.mkdir_p!(two)

      refute source!(one)["RELEASE_COOKIE"] == source!(two)["RELEASE_COOKIE"]
    end

    test "creates the directory that holds it", %{tmp_dir: tmp_dir} do
      file = Path.join([tmp_dir, "not", "yet", ".erlang.cookie"])

      env = source!(tmp_dir, [{"TYMESLOT_COOKIE_FILE", file}])

      assert File.read!(file) == env["RELEASE_COOKIE"]
    end

    test "set in the environment is used as given and nothing is written",
         %{tmp_dir: tmp_dir} do
      env = source!(tmp_dir, [{"RELEASE_COOKIE", "operator-chosen"}])

      assert env["RELEASE_COOKIE"] == "operator-chosen"
      refute File.exists?(cookie_file(tmp_dir))
    end

    test "that cannot be created stops the command instead of falling back to the build's",
         %{tmp_dir: tmp_dir} do
      locked = Path.join(tmp_dir, "locked")
      File.mkdir_p!(locked)
      File.chmod!(locked, 0o500)
      on_exit(fn -> File.chmod(locked, 0o700) end)

      {output, status} =
        source(tmp_dir, [{"TYMESLOT_COOKIE_FILE", Path.join(locked, ".erlang.cookie")}])

      assert status != 0
      assert output =~ "could not read or create the distribution cookie"
      refute output =~ "RELEASE_COOKIE="
    end

    test "without a writable data directory lives in the release's tmp directory",
         %{tmp_dir: tmp_dir} do
      env = source!(tmp_dir, [{"TYMESLOT_COOKIE_FILE", nil}])

      assert File.read!(tmp_cookie(tmp_dir)) == env["RELEASE_COOKIE"]
    end

    test "with a writable data directory lives there", %{tmp_dir: tmp_dir} do
      data_dir = data_dir!(tmp_dir)

      env = source!(tmp_dir, [{"TYMESLOT_COOKIE_FILE", nil}, {"TYMESLOT_DATA_DIR", data_dir}])

      assert File.read!(Path.join(data_dir, ".erlang.cookie")) == env["RELEASE_COOKIE"]
      refute File.exists?(tmp_cookie(tmp_dir))
    end

    # The release's own user could not write the data directory, so the node
    # keeps its cookie in tmp; root, who can, must still find that one.
    test "already in the tmp directory is used even where the data directory is writable",
         %{tmp_dir: tmp_dir} do
      data_dir = data_dir!(tmp_dir)
      File.mkdir_p!(Path.dirname(tmp_cookie(tmp_dir)))
      File.write!(tmp_cookie(tmp_dir), "the-running-node")

      env = source!(tmp_dir, [{"TYMESLOT_COOKIE_FILE", nil}, {"TYMESLOT_DATA_DIR", data_dir}])

      assert env["RELEASE_COOKIE"] == "the-running-node"
      refute File.exists?(Path.join(data_dir, ".erlang.cookie"))
    end

    test "already in the data directory wins over one in tmp", %{tmp_dir: tmp_dir} do
      data_dir = data_dir!(tmp_dir)
      File.write!(Path.join(data_dir, ".erlang.cookie"), "from-the-volume")
      File.mkdir_p!(Path.dirname(tmp_cookie(tmp_dir)))
      File.write!(tmp_cookie(tmp_dir), "stale")

      env = source!(tmp_dir, [{"TYMESLOT_COOKIE_FILE", nil}, {"TYMESLOT_DATA_DIR", data_dir}])

      assert env["RELEASE_COOKIE"] == "from-the-volume"
    end

    test "is neither needed nor written for eval and version", %{tmp_dir: tmp_dir} do
      locked = Path.join(tmp_dir, "locked")
      File.mkdir_p!(locked)
      File.chmod!(locked, 0o500)
      on_exit(fn -> File.chmod(locked, 0o700) end)

      for command <- ["eval", "version"] do
        env =
          source!(tmp_dir, [
            {"RELEASE_COMMAND", command},
            {"TYMESLOT_COOKIE_FILE", Path.join(locked, ".erlang.cookie")}
          ])

        assert env["RELEASE_COOKIE"] == ""
      end

      refute File.exists?(Path.join(locked, ".erlang.cookie"))
    end

    test "is still required for rpc", %{tmp_dir: tmp_dir} do
      env = source!(tmp_dir, [{"RELEASE_COMMAND", "rpc"}])

      assert env["RELEASE_COOKIE"] =~ ~r/\A[0-9a-f]{64}\z/
    end
  end

  describe "embedded database password" do
    test "is read from the data volume when none is set", %{tmp_dir: tmp_dir} do
      data_dir = data_dir!(tmp_dir)
      File.write!(Path.join(data_dir, ".postgres_password"), "generated")

      env = source!(tmp_dir, [{"TYMESLOT_DATA_DIR", data_dir}])

      assert env["POSTGRES_PASSWORD"] == "generated"
    end

    test "set on the container wins over the file", %{tmp_dir: tmp_dir} do
      data_dir = data_dir!(tmp_dir)
      File.write!(Path.join(data_dir, ".postgres_password"), "generated")

      env = source!(tmp_dir, [{"TYMESLOT_DATA_DIR", data_dir}, {"POSTGRES_PASSWORD", "chosen"}])

      assert env["POSTGRES_PASSWORD"] == "chosen"
    end

    test "is not read when DATABASE_URL names the database", %{tmp_dir: tmp_dir} do
      data_dir = data_dir!(tmp_dir)
      File.write!(Path.join(data_dir, ".postgres_password"), "generated")

      env =
        source!(tmp_dir, [
          {"TYMESLOT_DATA_DIR", data_dir},
          {"DATABASE_URL", "postgres://u:p@db/tymeslot"}
        ])

      assert env["POSTGRES_PASSWORD"] == ""
    end

    test "stays unset without the file", %{tmp_dir: tmp_dir} do
      env = source!(tmp_dir, [{"TYMESLOT_DATA_DIR", data_dir!(tmp_dir)}])

      assert env["POSTGRES_PASSWORD"] == ""
    end
  end

  defp cookie_file(tmp_dir), do: Path.join(tmp_dir, "cookie")

  defp tmp_cookie(tmp_dir), do: Path.join([tmp_dir, "tmp", ".erlang.cookie"])

  defp data_dir!(tmp_dir) do
    data_dir = Path.join(tmp_dir, "data")
    File.mkdir_p!(data_dir)
    data_dir
  end

  defp source!(tmp_dir, extra_env \\ []) do
    {output, 0} = source(tmp_dir, extra_env)

    for line <- String.split(output, "\n", trim: true),
        [key, value] <- [String.split(line, "=", parts: 2)],
        into: %{},
        do: {key, value}
  end

  defp source(tmp_dir, extra_env) do
    env_sh = Path.join(tmp_dir, "env.sh")
    File.write!(env_sh, EEx.eval_file(@template, assigns: [release: %{name: :tymeslot}]))

    script = """
    set -e
    . "#{env_sh}"
    for key in RELEASE_COOKIE RELEASE_NODE RELEASE_DISTRIBUTION ERL_EPMD_ADDRESS ELIXIR_ERL_OPTIONS POSTGRES_PASSWORD; do
      eval "printf '%s=%s\\n' \\"$key\\" \\"\\${$key:-}\\""
    done
    """

    base_env = [
      {"RELEASE_ROOT", tmp_dir},
      {"RELEASE_TMP", nil},
      {"RELEASE_COOKIE", nil},
      {"ELIXIR_ERL_OPTIONS", nil},
      {"RELEASE_COMMAND", nil},
      {"POSTGRES_PASSWORD", nil},
      {"DATABASE_URL", nil},
      # A directory that does not exist, so the machine's own /app/data (the
      # herdr box's $HOME) never takes part.
      {"TYMESLOT_DATA_DIR", Path.join(tmp_dir, "no-data-dir")},
      {"TYMESLOT_COOKIE_FILE", cookie_file(tmp_dir)}
    ]

    env = base_env |> Map.new() |> Map.merge(Map.new(extra_env)) |> Map.to_list()

    System.cmd("/bin/sh", ["-c", script], env: env, stderr_to_stdout: true)
  end
end
