defmodule Tymeslot.Infrastructure.DockerEntrypointSecretsTest do
  @moduledoc """
  `start-docker.sh` generates `SECRET_KEY_BASE` and `DATA_ENCRYPTION_KEY` on a
  new install's first start and keeps them on the data volume, so removing the
  container and running the same command again keeps stored credentials
  readable. On volumes an earlier container has used with its own secrets it
  stops instead, because fresh ones would leave those credentials unreadable.

  This runs the script's own section 2 against temporary data and cluster
  directories. Nothing else in the script runs: it would start PostgreSQL.
  """

  use ExUnit.Case, async: true

  import Bitwise, only: [&&&: 2]

  alias Tymeslot.Infrastructure.PersistedSecrets

  @moduletag :infrastructure
  @moduletag :security
  @moduletag :tmp_dir

  @script Path.expand("../../../start-docker.sh", __DIR__)
  @dotenv_reader Path.expand("../../../scripts/dotenv-reader.sh", __DIR__)

  describe "a new install with no secrets set" do
    test "gets random ones, readable by their owner alone", %{tmp_dir: tmp_dir} do
      assert {:ok, env, output} = start(tmp_dir)

      assert byte_size(Base.decode64!(env["SECRET_KEY_BASE"])) == 64
      assert byte_size(Base.decode64!(env["DATA_ENCRYPTION_KEY"])) == 48

      for {file, name} <- [
            {secret_file(tmp_dir), "SECRET_KEY_BASE"},
            {data_key_file(tmp_dir), "DATA_ENCRYPTION_KEY"}
          ] do
        assert File.read!(file) == env[name]
        assert (File.stat!(file).mode &&& 0o777) == 0o600
        assert output =~ "Generated #{name}"
        refute output =~ env[name]
      end
    end

    test "keeps them when the container is replaced", %{tmp_dir: tmp_dir} do
      {:ok, first, _output} = start(tmp_dir)
      mark_as_used(tmp_dir)

      assert {:ok, ^first, output} = start(tmp_dir)
      refute output =~ "Generated"
    end

    test "treats the blank values an unedited .env passes as unset", %{tmp_dir: tmp_dir} do
      assert {:ok, env, _output} =
               start(tmp_dir, [{"SECRET_KEY_BASE", " "}, {"DATA_ENCRYPTION_KEY", " "}])

      assert File.read!(secret_file(tmp_dir)) == env["SECRET_KEY_BASE"]
      assert File.read!(data_key_file(tmp_dir)) == env["DATA_ENCRYPTION_KEY"]
    end

    test "gives the release's own reader the same values", %{tmp_dir: tmp_dir} do
      {:ok, env, _output} = start(tmp_dir)

      assert PersistedSecrets.secret_key_base(data_dir(tmp_dir)) == env["SECRET_KEY_BASE"]
      assert PersistedSecrets.data_encryption_key(data_dir(tmp_dir)) == env["DATA_ENCRYPTION_KEY"]
    end

    test "stops when the volume cannot be written", %{tmp_dir: tmp_dir} do
      # A directory in the temporary file's place refuses the write for root too.
      File.mkdir_p!(secret_file(tmp_dir) <> ".new")

      assert {:error, output} = start(tmp_dir)
      assert output =~ "could not write"
      refute File.exists?(secret_file(tmp_dir))
    end
  end

  describe "secrets the operator set" do
    test "win over the kept ones, which stay as they are", %{tmp_dir: tmp_dir} do
      {:ok, kept, _output} = start(tmp_dir)
      chosen = [{"SECRET_KEY_BASE", "chosen"}, {"DATA_ENCRYPTION_KEY", "chosen-key"}]

      assert {:ok, env, output} = start(tmp_dir, chosen)

      assert env["SECRET_KEY_BASE"] == "chosen"
      assert env["DATA_ENCRYPTION_KEY"] == "chosen-key"
      assert output =~ "Data encryption key set"
      assert File.read!(secret_file(tmp_dir)) == kept["SECRET_KEY_BASE"]
      assert File.read!(data_key_file(tmp_dir)) == kept["DATA_ENCRYPTION_KEY"]
    end

    test "are never written to the volume", %{tmp_dir: tmp_dir} do
      {:ok, _env, _output} =
        start(tmp_dir, [{"SECRET_KEY_BASE", "chosen"}, {"DATA_ENCRYPTION_KEY", "chosen-key"}])

      assert File.ls!(data_dir(tmp_dir)) == []
    end

    # Without a lasting data volume every container is a new install, and a data
    # key generated in one could not be read by the next.
    test "leave a missing data key to be derived from the chosen SECRET_KEY_BASE",
         %{tmp_dir: tmp_dir} do
      assert {:ok, env, output} = start(tmp_dir, [{"SECRET_KEY_BASE", "chosen"}])

      assert env["SECRET_KEY_BASE"] == "chosen"
      assert env["DATA_ENCRYPTION_KEY"] == ""
      assert output =~ "DATA_ENCRYPTION_KEY is not set"
      assert File.ls!(data_dir(tmp_dir)) == []
    end

    test "leave a data key to generate beside the SECRET_KEY_BASE, not instead of it",
         %{tmp_dir: tmp_dir} do
      assert {:ok, env, _output} = start(tmp_dir, [{"DATA_ENCRYPTION_KEY", "chosen-key"}])

      assert env["DATA_ENCRYPTION_KEY"] == "chosen-key"
      assert File.ls!(data_dir(tmp_dir)) == [".secret_key_base"]
    end

    test "DATA_ENCRYPTION_KEYS alone keeps the kept key out, as after key 1 is retired",
         %{tmp_dir: tmp_dir} do
      {:ok, _env, _output} = start(tmp_dir)

      assert {:ok, env, output} = start(tmp_dir, [{"DATA_ENCRYPTION_KEYS", "2:key"}])
      assert env["DATA_ENCRYPTION_KEY"] == ""
      assert output =~ "Data encryption key set"
    end
  end

  describe "volumes an earlier container used with its own secrets" do
    @markers [
      "pg/postgresql.conf",
      "pg/pgdata/postgresql.conf",
      "data/tzdata",
      "data/.postgres_password",
      "data/.erlang.cookie"
    ]

    test "stop the start without SECRET_KEY_BASE", %{tmp_dir: tmp_dir} do
      for {marker, index} <- Enum.with_index(@markers) do
        volumes = Path.join(tmp_dir, "#{index}")
        mark_as_used(volumes, marker)

        assert {:error, output} = start(volumes), "started despite #{marker}"
        assert output =~ "SECRET_KEY_BASE is not set"
        assert output =~ "docker inspect"
        refute File.exists?(secret_file(volumes))
        refute File.exists?(data_key_file(volumes))
      end
    end

    test "warn about a missing data key rather than generate one", %{tmp_dir: tmp_dir} do
      mark_as_used(tmp_dir)

      assert {:ok, env, output} = start(tmp_dir, [{"SECRET_KEY_BASE", "chosen"}])
      assert env["DATA_ENCRYPTION_KEY"] == ""
      assert output =~ "DATA_ENCRYPTION_KEY is not set"
      refute File.exists?(data_key_file(tmp_dir))
    end
  end

  # A value passed with -e wins over the kept one, so a command that generates
  # a secret inline replaces the install's keys every time it is run again.
  for guide <- ["README.md", "README-Docker.md"] do
    test "running the #{guide} quick start again keeps the secrets", %{tmp_dir: tmp_dir} do
      assert {:ok, first, _output} = start(tmp_dir, quick_start_env(tmp_dir, unquote(guide)))
      mark_as_used(tmp_dir)

      assert {:ok, ^first, _output} =
               start(tmp_dir, quick_start_env(tmp_dir, unquote(guide)))
    end
  end

  describe "the command that saves secrets passed with -e to the volume" do
    test "saves the ones the container was given", %{tmp_dir: tmp_dir} do
      given = [{"SECRET_KEY_BASE", "chosen=="}, {"DATA_ENCRYPTION_KEY", "chosen-key"}]

      assert save_secrets(tmp_dir, given, "PHX_HOST=localhost") ==
               %{
                 "PHX_HOST" => "localhost",
                 "SECRET_KEY_BASE" => "chosen==",
                 "DATA_ENCRYPTION_KEY" => "chosen-key"
               }
    end

    # The last line for a key wins, so a blank one would hide the key in use.
    test "leaves a key that only the file holds alone", %{tmp_dir: tmp_dir} do
      assert save_secrets(
               tmp_dir,
               [{"SECRET_KEY_BASE", "chosen"}],
               "DATA_ENCRYPTION_KEY=kept\n"
             ) == %{"SECRET_KEY_BASE" => "chosen", "DATA_ENCRYPTION_KEY" => "kept"}
    end
  end

  # Runs README-Docker.md's command in a container given `container_env`, whose
  # volume holds `dotenv`, and returns what the entrypoint then reads from the
  # file for a container started without them.
  defp save_secrets(tmp_dir, container_env, dotenv) do
    file = Path.join(tmp_dir, ".env")
    File.write!(file, dotenv)

    contents = File.read!(Path.expand("../../../README-Docker.md", __DIR__))
    [_all, command] = Regex.run(~r/^docker exec tymeslot (sh -c '[^']*\.env')$/m, contents)

    {_output, 0} =
      System.cmd("/bin/bash", ["-c", String.replace(command, "/app/data/.env", file)],
        env: clean_env() ++ container_env
      )

    reader = """
    . "$READER"
    loaded_keys=
    load_env_file "$ENV_FILE"
    for key in $loaded_keys; do printf '%s=%s\\0' "$key" "${!key}"; done
    """

    {output, 0} =
      System.cmd("/bin/bash", ["-c", reader],
        env: clean_env() ++ [{"READER", @dotenv_reader}, {"ENV_FILE", file}]
      )

    for pair <- String.split(output, <<0>>, trim: true), into: %{}, do: split_pair(pair)
  end

  # Runs a guide's first `docker run` command with `docker` stubbed out, and
  # returns the environment its -e options hand the container.
  defp quick_start_env(tmp_dir, guide) do
    contents = File.read!(Path.expand("../../../#{guide}", __DIR__))
    [command] = Regex.run(~r/^docker run -d(?:.*\\\n)+.*$/m, contents)
    script = Path.join(tmp_dir, "quick_start.sh")

    File.write!(script, """
    docker() {
      while [ "$#" -gt 0 ]; do
        if [ "$1" = -e ]; then printf '%s\\0' "$2"; shift; fi
        shift
      done
    }
    #{command}
    """)

    {output, 0} = System.cmd("/bin/bash", [script], env: clean_env())
    env = for pair <- String.split(output, <<0>>, trim: true), do: split_pair(pair)
    assert {"PHX_HOST", "localhost"} in env
    env
  end

  # Nothing of the machine running the suite but its PATH.
  defp clean_env do
    Enum.map(System.get_env(), fn {name, _value} -> {name, nil} end) ++
      [{"PATH", System.get_env("PATH")}]
  end

  defp split_pair(pair), do: pair |> String.split("=", parts: 2) |> List.to_tuple()

  defp data_dir(tmp_dir), do: Path.join(tmp_dir, "data")
  defp secret_file(tmp_dir), do: Path.join(data_dir(tmp_dir), ".secret_key_base")
  defp data_key_file(tmp_dir), do: Path.join(data_dir(tmp_dir), ".data_encryption_key")

  # Leaves what a container that has started on these volumes leaves behind.
  defp mark_as_used(tmp_dir, marker \\ "pg/pgdata/postgresql.conf") do
    path = Path.join(tmp_dir, marker)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "x")
  end

  # Runs the script's section 2 with the container's environment. Returns the
  # secrets it resolved and what it printed, or the output of a refused start.
  defp start(tmp_dir, container_env \\ []) do
    File.mkdir_p!(data_dir(tmp_dir))
    [_before, rest] = String.split(File.read!(@script), "# ==================== SECTION 2: ")
    [section_2, _after] = String.split(rest, "# ==================== SECTION 2B:")
    assert section_2 =~ "/app/data/.secret_key_base"

    result_file = Path.join(tmp_dir, "result")
    harness = Path.join(tmp_dir, "harness.sh")

    File.write!(harness, """
    set -eu
    PG_MOUNT="$VOLUMES/pg"
    PGDATA="$PG_MOUNT/pgdata"
    ##{String.replace(section_2, "/app/data/", ~S|"$VOLUMES"/data/|)}
    printf '%s\\0%s' "$SECRET_KEY_BASE" "${DATA_ENCRYPTION_KEY:-}" >"$VOLUMES/result"
    """)

    case System.cmd("/bin/bash", [harness],
           env: clean_env() ++ [{"VOLUMES", tmp_dir} | container_env],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        [secret, data_key] = result_file |> File.read!() |> :binary.split(<<0>>)
        {:ok, %{"SECRET_KEY_BASE" => secret, "DATA_ENCRYPTION_KEY" => data_key}, output}

      {output, _status} ->
        {:error, output}
    end
  end
end
