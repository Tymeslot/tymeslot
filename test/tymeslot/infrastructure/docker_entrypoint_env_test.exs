defmodule Tymeslot.Infrastructure.DockerEntrypointEnvTest do
  @moduledoc """
  `start-docker.sh` exports a default for every variable it knows before the
  release boots, often an empty string. The release's `.env` reader leaves a
  key that is already set alone, so when the file was read by the release
  alone, a value set only in `/app/data/.env` never arrived: `SMTP_PASSWORD`
  came through empty and `EMAIL_ADAPTER` stayed `test`.

  The entrypoint now applies the file itself, before its defaults, with one
  exception: the keys that choose the database and the embedded cluster's
  role stay with the container environment, because earlier releases never
  read them from the file and an install may carry a stale copy there.

  This runs the script's own environment handling (the file load, the
  section-1 defaults and the exports handed to the release) over a fixture,
  so moving the load back below the defaults, or letting the file choose the
  database, fails here. Section 2C, which picks the embedded cluster's
  password when none is set, runs the same way against a temporary data
  directory. Nothing else in the script runs: it would start PostgreSQL.
  """

  use ExUnit.Case, async: true

  import Bitwise, only: [&&&: 2]

  @moduletag :infrastructure

  @script Path.expand("../../../start-docker.sh", __DIR__)
  @reader Path.expand("../../../scripts/dotenv-reader.sh", __DIR__)

  @moduletag :tmp_dir

  test "a value set only in /app/data/.env reaches the release", %{tmp_dir: tmp_dir} do
    {env, _output} =
      run(tmp_dir, "SMTP_PASSWORD=from_file\nEMAIL_ADAPTER=smtp\nPOSTGRES_PASSWORD=pg_file\n")

    assert env["SMTP_PASSWORD"] == "from_file"
    assert env["EMAIL_ADAPTER"] == "smtp"
    assert env["POSTGRES_PASSWORD"] == "pg_file"
  end

  test "a variable passed to the container still wins over the file", %{tmp_dir: tmp_dir} do
    {env, _output} = run(tmp_dir, "SMTP_PASSWORD=from_file\n", [{"SMTP_PASSWORD", "from_docker"}])

    assert env["SMTP_PASSWORD"] == "from_docker"
  end

  test "defaults still apply to keys neither sets", %{tmp_dir: tmp_dir} do
    {env, _output} = run(tmp_dir, "SMTP_PASSWORD=from_file\n")

    assert env["SMTP_PORT"] == "587"
    assert env["POSTGRES_DB"] == "tymeslot"
    assert env["SMTP_HOST"] == ""
  end

  # A default exported here would exist for the server alone, not for a command
  # run through `docker exec`; DockerImageDefaults supplies it to both.
  test "the settings the release has defaults for are passed on unset", %{tmp_dir: tmp_dir} do
    {env, _output} = run(tmp_dir, "SMTP_PASSWORD=from_file\n")

    for name <- ~w(EMAIL_ADAPTER EMAIL_FROM_NAME EMAIL_FROM_ADDRESS DATABASE_POOL_SIZE) do
      assert env[name] == "<unset>", "start-docker.sh exports a default for #{name}"
    end
  end

  describe "database selection stays with the container" do
    test "POSTGRES_DB and DATABASE_URL in the file are ignored with a warning naming them",
         %{tmp_dir: tmp_dir} do
      {env, output} =
        run(
          tmp_dir,
          "POSTGRES_DB=stale_db\nDATABASE_URL=postgres://u:p@db.example.com/stale\nSMTP_PASSWORD=from_file\n"
        )

      assert env["POSTGRES_DB"] == "tymeslot"
      assert env["DATABASE_URL"] == ""
      assert env["SMTP_PASSWORD"] == "from_file"

      # The fixture's path holds the test name, so the key lists are matched
      # after the ".env:" separator rather than anywhere on the line.
      assert output =~ "container settings"
      assert keys_listed(output, "Ignored in") == "POSTGRES_DB DATABASE_URL"
      assert keys_listed(output, "Loaded from") == "SMTP_PASSWORD"
    end

    test "a POSTGRES_DB passed to the container is kept", %{tmp_dir: tmp_dir} do
      {env, output} = run(tmp_dir, "POSTGRES_DB=stale_db\n", [{"POSTGRES_DB", "from_docker"}])

      assert env["POSTGRES_DB"] == "from_docker"
      refute output =~ "Ignored in"
    end

    test "a file setting none of the container-only keys draws no warning", %{tmp_dir: tmp_dir} do
      {_env, output} = run(tmp_dir, "SMTP_PASSWORD=from_file\n")

      refute output =~ "Ignored in"
    end
  end

  describe "embedded cluster password" do
    test "an existing role is altered to the configured password" do
      section_6 = section(File.read!(@script), "SECTION 6:", "SECTION 7:")

      assert section_6 =~ "CREATE USER ${POSTGRES_USER} WITH PASSWORD ${PG_PASSWORD_LITERAL}"
      assert section_6 =~ "ALTER USER ${POSTGRES_USER} WITH PASSWORD ${PG_PASSWORD_LITERAL}"
    end

    test "reaches psql unchanged however many shell metacharacters it holds",
         %{tmp_dir: tmp_dir} do
      password = ~S|a$HOME`id`"b\c'd|

      {sql, commands} = set_role_password(tmp_dir, password)

      assert sql == ~S|CREATE USER tymeslot WITH PASSWORD 'a$HOME`id`"b\c''d';| <> "\n"
      refute commands =~ password
    end

    test "a single quote in the password cannot end the SQL literal" do
      section_6 = section(File.read!(@script), "SECTION 6:", "SECTION 7:")

      [literal_line] =
        for line <- String.split(section_6, "\n"),
            String.starts_with?(String.trim_leading(line), "PG_PASSWORD_LITERAL="),
            do: line

      {literal, 0} =
        System.cmd(
          "/bin/bash",
          ["-c", "#{literal_line}\nprintf '%s' \"$PG_PASSWORD_LITERAL\""],
          env: [{"POSTGRES_PASSWORD", "it's o'clock"}]
        )

      assert literal == "'it''s o''clock'"
    end
  end

  describe "embedded cluster password when none is set" do
    test "is generated at random and kept on the data volume, readable by its owner alone",
         %{tmp_dir: tmp_dir} do
      password = resolve_password(tmp_dir, embedded: true)
      file = Path.join(tmp_dir, ".postgres_password")

      assert password =~ ~r/\A[A-Za-z0-9]{40}\z/
      assert File.read!(file) == password
      assert (File.stat!(file).mode &&& 0o777) == 0o600
    end

    test "is the same on the next boot", %{tmp_dir: tmp_dir} do
      first = resolve_password(tmp_dir, embedded: true)

      assert resolve_password(tmp_dir, embedded: true) == first
    end

    test "differs between installs", %{tmp_dir: tmp_dir} do
      one = Path.join(tmp_dir, "one")
      two = Path.join(tmp_dir, "two")
      File.mkdir_p!(one)
      File.mkdir_p!(two)

      refute resolve_password(one, embedded: true) == resolve_password(two, embedded: true)
    end

    test "gives way to one the operator set, and writes no file", %{tmp_dir: tmp_dir} do
      assert resolve_password(tmp_dir, embedded: true, password: "chosen") == "chosen"
      refute File.exists?(Path.join(tmp_dir, ".postgres_password"))
    end

    test "falls back to the old default for an external database", %{tmp_dir: tmp_dir} do
      assert resolve_password(tmp_dir, embedded: false) == "tymeslot"
      refute File.exists?(Path.join(tmp_dir, ".postgres_password"))
    end
  end

  describe "embedded cluster authentication" do
    # initdb's defaults, as an embedded cluster has them, plus the line the
    # script appends at init and a comment that mentions the method.
    @initdb_hba """
    # "trust" lets anyone connect; see the PostgreSQL manual.
    local   all             all                                     trust
    host    all             all             127.0.0.1/32            trust
    host    all             all             ::1/128                 trust
    local   replication     all                                     trust
    host    replication     all             127.0.0.1/32            trust
    host    replication     all             ::1/128                 trust
    host all all 0.0.0.0/0 md5
    """

    test "socket connections become peer and TCP ones need a password", %{tmp_dir: tmp_dir} do
      {hba, output} = enforce_passwords(tmp_dir, @initdb_hba)

      assert rules(hba) == [
               ~w(local all all peer),
               ~w(host all all 127.0.0.1/32 scram-sha-256),
               ~w(host all all ::1/128 scram-sha-256),
               ~w(local replication all peer),
               ~w(host replication all 127.0.0.1/32 scram-sha-256),
               ~w(host replication all ::1/128 scram-sha-256),
               ~w(host all all 0.0.0.0/0 md5)
             ]

      assert hba =~ ~s(# "trust" lets anyone connect)
      assert output =~ "now requires a password"
    end

    test "a cluster already moved over is left alone", %{tmp_dir: tmp_dir} do
      {once, _output} = enforce_passwords(tmp_dir, @initdb_hba)
      {twice, output} = enforce_passwords(tmp_dir, once)

      assert twice == once
      refute output =~ "now requires a password"
    end
  end

  # Runs the script's section 3B over a pg_hba.conf with the given contents in
  # a PGDATA under tmp_dir, with chown stubbed out (the test runs as neither
  # root nor postgres). Returns the file afterwards and what the script printed.
  defp enforce_passwords(tmp_dir, contents) do
    pgdata = Path.join(tmp_dir, "pgdata")
    File.mkdir_p!(pgdata)
    hba = Path.join(pgdata, "pg_hba.conf")
    File.write!(hba, contents)

    harness = Path.join(tmp_dir, "auth_harness.sh")

    File.write!(harness, """
    set -eu
    chown() { :; }
    USING_EXTERNAL_DB=false
    #{"#" <> section(File.read!(@script), "SECTION 3B:", "SECTION 4:")}
    """)

    {output, 0} = System.cmd("/bin/bash", [harness], env: [{"PGDATA", pgdata}])
    {File.read!(hba), output}
  end

  # Runs the script's section 6 with `su` replaced by a recorder, so nothing
  # reaches a real cluster. Returns the SQL that arrived on psql's stdin and
  # the command lines `su` was handed.
  defp set_role_password(tmp_dir, password) do
    sql_log = Path.join(tmp_dir, "sql.log")
    command_log = Path.join(tmp_dir, "commands.log")
    harness = Path.join(tmp_dir, "role_harness.sh")

    File.write!(harness, """
    set -eu
    exec </dev/null
    su() { printf '%s\\n' "$*" >>"$COMMAND_LOG"; cat >>"$SQL_LOG"; }
    USING_EXTERNAL_DB=false
    POSTGRES_USER=tymeslot
    POSTGRES_DB=tymeslot
    PGDATA=/nonexistent
    #{"#" <> section(File.read!(@script), "SECTION 6:", "SECTION 7:")}
    """)

    env = [
      {"POSTGRES_PASSWORD", password},
      {"SQL_LOG", sql_log},
      {"COMMAND_LOG", command_log}
    ]

    {_output, 0} = System.cmd("/bin/bash", [harness], env: env)
    {File.read!(sql_log), File.read!(command_log)}
  end

  defp rules(hba) do
    for line <- String.split(hba, "\n"),
        line = String.trim(line),
        line != "",
        not String.starts_with?(line, "#"),
        do: String.split(line)
  end

  # Runs the script's section 2C against a data directory under tmp_dir, with
  # section 1's view of POSTGRES_PASSWORD and section 2B's database choice
  # given, and returns the password it hands on.
  defp resolve_password(data_dir, opts) do
    section_2c = section(File.read!(@script), "SECTION 2C:", "SECTION 3:")
    file_line = "PG_PASSWORD_FILE=/app/data/.postgres_password"
    assert section_2c =~ file_line

    body =
      String.replace(section_2c, file_line, ~S|PG_PASSWORD_FILE="$DATA_DIR/.postgres_password"|)

    harness = """
    set -eu
    # The script's own progress output is dropped; fd 3 carries the result.
    exec 3>&1 1>/dev/null
    # As section 1 leaves it: set, and empty when the operator gave none.
    POSTGRES_PASSWORD=${POSTGRES_PASSWORD:-}
    USING_EXTERNAL_DB=#{not Keyword.fetch!(opts, :embedded)}
    ##{body}
    printf '%s' "$POSTGRES_PASSWORD" >&3
    """

    path = Path.join(data_dir, "password_harness.sh")
    File.write!(path, harness)

    # An empty value would unset the variable rather than pass it on.
    env = [{"DATA_DIR", data_dir}, {"POSTGRES_PASSWORD", Keyword.get(opts, :password)}]

    {password, 0} = System.cmd("/bin/bash", [path], env: env)
    password
  end

  defp keys_listed(output, prefix) do
    [line] = for line <- String.split(output, "\n"), line =~ prefix, do: line
    [_path, keys] = String.split(line, ".env:", parts: 2)
    String.trim(keys)
  end

  defp section(script, from, to) do
    [_before, from_marker] = String.split(script, "# ==================== #{from}", parts: 2)
    [section, _rest] = String.split(from_marker, "# ==================== #{to}", parts: 2)
    section
  end

  # Builds a harness from the script's section 0 and section 1 and its export
  # lines, pointed at a fixture file instead of /app/data/.env. Returns the
  # environment handed to the release and what the script printed on the way.
  defp run(tmp_dir, contents, container_env \\ []) do
    env_file = Path.join(tmp_dir, ".env")
    File.write!(env_file, contents)

    script = File.read!(@script)
    sections_0_and_1 = section(script, "SECTION 0:", "SECTION 2:")

    load_line = ~S|. "$(dirname "$0")/dotenv-reader.sh"|
    assert sections_0_and_1 =~ "ENV_FILE=/app/data/.env"
    assert sections_0_and_1 =~ load_line

    head =
      ("#" <> sections_0_and_1)
      |> String.replace("ENV_FILE=/app/data/.env", "ENV_FILE=#{env_file}")
      |> String.replace(load_line, ". #{@reader}")

    exports =
      script
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, "export "))

    assert Enum.any?(exports, &String.starts_with?(&1, "export SMTP_PASSWORD="))

    harness = Path.join(tmp_dir, "harness.sh")
    output_file = Path.join(tmp_dir, "output.log")

    File.write!(harness, """
    set -eu
    # The script's own progress output goes to a file; fd 3 carries the result.
    exec 3>&1 1>"#{output_file}"
    #{head}
    #{Enum.join(exports, "\n")}
    for key in SMTP_PASSWORD SMTP_HOST SMTP_PORT EMAIL_ADAPTER EMAIL_FROM_NAME EMAIL_FROM_ADDRESS \\
      DATABASE_POOL_SIZE POSTGRES_PASSWORD POSTGRES_DB DATABASE_URL; do
      printf '%s\\0%s\\0' "$key" "${!key-<unset>}" >&3
    done
    """)

    cleared = Enum.map(System.get_env(), fn {name, _value} -> {name, nil} end)

    {result, 0} =
      System.cmd("/bin/bash", [harness], env: cleared ++ [{"LANG", "C.UTF-8"} | container_env])

    env =
      result
      |> :binary.split(<<0>>, [:global])
      |> Enum.chunk_every(2, 2, :discard)
      |> Map.new(fn [key, value] -> {key, value} end)

    {env, File.read!(output_file)}
  end
end
