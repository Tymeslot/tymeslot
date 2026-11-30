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

    # On a machine that has /app/data (the herdr box's $HOME) the template
    # rightly chooses it, so this case only runs where it is absent.
    @tag skip: if(File.dir?("/app/data"), do: "/app/data exists on this machine")
    test "without /app/data lives in the release's tmp directory", %{tmp_dir: tmp_dir} do
      env = source!(tmp_dir, [{"TYMESLOT_COOKIE_FILE", nil}])

      assert File.read!(Path.join([tmp_dir, "tmp", ".erlang.cookie"])) == env["RELEASE_COOKIE"]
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
