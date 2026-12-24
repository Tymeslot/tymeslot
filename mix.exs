defmodule Tymeslot.MixProject do
  use Mix.Project

  def project do
    [
      app: :tymeslot,
      version: "1.66.0",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      build_path: "_build",
      aliases: aliases(),
      deps: deps(),
      # Resolution skips releases younger than a week, so a compromised
      # release has time to be spotted and retired before we adopt it.
      # Installs from mix.lock are unaffected.
      hex: [cooldown: "7d"],
      listeners: [Phoenix.CodeReloader],
      gettext: [
        # Reference comments keep the file but drop the line number. A line
        # number is invalidated by any edit above the call, so with it on, every
        # refactor, extraction or reformat leaves the catalogues stale and needs
        # a re-extract commit carrying no information. Without it, references
        # change only when a message is added, removed, or moved between files,
        # which is the part a translator can act on.
        write_reference_line_numbers: false
      ],
      dialyzer: [
        ignore_warnings: ".dialyzer_ignore.exs",
        # Surfaces filters in .dialyzer_ignore.exs that no longer match, so
        # suppressions cannot outlive the warning they were added for.
        list_unused_filters: true,
        # Include Mix and Credo so Dialyzer knows about their behaviours and
        # modules; the custom checks under dev_support/ implement Credo's.
        # Dialyxir is here for the same reason: it is `runtime: false`, so
        # `plt_add_deps: :app_tree` leaves it out, and `mix dialyzer.incremental`
        # calls into it. Without it every one of those calls is reported as a
        # call to a function that does not exist.
        plt_add_apps: [:mix, :credo, :dialyxir],
        # Analyse against the full runtime dependency tree rather than the
        # direct deps alone, so cross-dependency contract errors are caught.
        plt_add_deps: :app_tree,
        # xmerl (pulled in by sweet_xml) has warn_missing_spec in its OTP 28
        # BEAMs. PLT-construction warnings bypass dialyxir's filter, so we
        # exclude xmerl from the PLT entirely. Sweet_xml's own specs are
        # sufficient for our analysis.
        plt_ignore_apps: [:xmerl],
        plt_core_path: "priv/plts",
        plt_local_path: "priv/plts",
        flags: [:error_handling, :missing_return, :extra_return]
      ],
      releases: [
        tymeslot: [
          applications: [tymeslot: :permanent]
        ]
      ],
      test_coverage: [tool: ExCoveralls],
      licenses: ["AGPL-3.0-or-later"],
      links: %{
        "License" => "https://www.gnu.org/licenses/agpl-3.0.html"
      }
    ]
  end

  def cli do
    [
      preferred_envs: [
        "test.e2e": :test,
        "test.affected": :test,
        coveralls: :test,
        "coveralls.cobertura": :test,
        "coveralls.detail": :test,
        "coveralls.html": :test,
        "coveralls.json": :test,
        "coveralls.lcov": :test,
        "coveralls.post": :test,
        "coveralls.xml": :test
      ]
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {Tymeslot.Application, []},
      extra_applications: [:logger, :runtime_tools]
    ]
  end

  # Specifies which paths to compile per environment. `dev_support/tooling`
  # (the precommit gate, test selection and other dev-only Mix tasks) is never
  # compiled into a release.
  defp elixirc_paths(:dev), do: ["lib", "dev_support/dev_calendar", "dev_support/tooling"]
  defp elixirc_paths(:test), do: ["lib", "test/support", "dev_support/tooling"]
  defp elixirc_paths(:prod), do: ["lib"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:phoenix, "~> 1.8"},
      {:phoenix_html, "~> 4.3"},
      {:phoenix_live_reload, "~> 1.6", only: :dev},
      {:phoenix_live_view, "~> 1.1"},
      {:floki, ">= 0.30.0", only: :test},
      {:lazy_html, "~> 0.1.8", only: :test},
      {:esbuild, "~> 0.8", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.5.1", runtime: Mix.env() == :dev},
      # 1.27 is the first release carrying the AhaSend adapter.
      {:swoosh, "~> 1.27"},
      # Required by Swoosh's Mailgun adapter (multipart request bodies).
      {:multipart, "~> 0.4"},
      # Shows an internationalised join-link host as the punycode a browser
      # opens (`Tymeslot.Integrations.Video.JoinHosts`). Swoosh requires it too.
      {:idna, "~> 8.0"},
      {:finch, "~> 0.20"},
      {:req, "~> 0.7"},
      # Reports TymeslotWeb.Telemetry.metrics/0 to admins at /admin/metrics.
      {:phoenix_live_dashboard, "~> 0.9.1"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.3"},
      {:gettext, "~> 1.0"},
      {:jason, "~> 1.2"},
      {:altcha, "~> 2.3"},
      # Argon2id password hashing (`Tymeslot.Security.Password`) and key
      # derivation for ALTCHA's memory-hard challenges
      # (`Tymeslot.Captcha.Altcha`), which the library leaves to the caller.
      {:argon2_elixir, "~> 5.0"},
      {:joken, "~> 2.6"},
      {:bandit, "~> 1.8"},
      {:tz, "~> 0.28"},
      # QR codes are drawn server-side (booking-link email, onboarding).
      {:eqrcode, "~> 0.2"},
      # Verifies the password hashes that predate Argon2id.
      {:bcrypt_elixir, "~> 4.0"},
      {:mox, "~> 1.0", only: :test},
      {:meck, "~> 1.1", only: :test},
      {:ex_machina, "~> 2.8", only: :test},
      {:html_sanitize_ex, "~> 1.4"},
      {:gen_smtp, "~> 1.2"},
      {:castore, "~> 1.0"},
      {:mjml, "~> 6.0"},
      {:oban, "~> 2.20"},
      {:error_tracker, "~> 0.9"},
      {:logger_json, "~> 7.0"},
      {:ecto_sql, "~> 3.15"},
      {:postgrex, "~> 0.22"},
      {:ex_image_info, "~> 1.0"},
      # libvips through vix, which ships prebuilt binaries: re-encodes uploaded
      # images so their metadata (EXIF location, capture time, device) is never
      # published.
      {:vix, "~> 0.42"},
      {:sweet_xml, "~> 0.7"},
      {:dialyxir, "~> 1.4", only: [:dev], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:excoveralls, "~> 0.18", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.14", only: [:dev, :test], runtime: false},
      # Matches mix.lock against the Elixir security advisory database. Sobelow
      # analyses this codebase; this covers the dependencies it pulls in.
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      # Migration safety: locks, downtime, and rewrites. Runs as its own gate
      # step (`mix excellent_migrations.check_safety`), deliberately outside
      # .credo.exs's included paths. Complements
      # CredoChecks.MigrationConstraintSafety, which covers data safety.
      {:excellent_migrations, "~> 0.1", only: [:dev, :test], runtime: false},
      # Test-quality Credo checks: tests that assert nothing, assert weakly, or
      # never reach application code. Introduced at :low priority, so they are
      # visible under --strict without gating until the backlog is triaged.
      {:jump_credo_checks, "~> 0.5", only: [:dev, :test], runtime: false},
      {:flagpack, "~> 0.6"},
      # Plug for setting conn.remote_ip from proxy headers
      {:remote_ip, "~> 1.1"},
      {:stream_data, "~> 1.1", only: :test},
      # The browser suite's driver. Pinned to the minor releases that drive
      # Playwright 1.64 (playwright_ex rejects an older driver at startup),
      # the version `assets/package.json` installs and the one the SaaS
      # media and e2e_matrix tools use, so one browser build serves all
      # three; move all of them together.
      {:phoenix_test_playwright, "~> 0.19.0", only: :test, runtime: false},
      {:playwright_ex, "~> 0.16.0", only: :test, runtime: false},
      {:phoenix_ecto, "~> 4.6"}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      # `mix precommit` is a task (dev_support/tooling/mix/tasks/precommit.ex), not an alias:
      # an alias aborts at the first failing step, and the gate is more useful
      # when one run reports everything that needs fixing.
      setup: ["deps.get", "ecto.setup", "assets.setup", "assets.build"],
      "ecto.setup": ["ecto.create", "ecto.migrate"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      # `--preload-modules` loads every application's modules before the suite
      # starts. Otherwise `mix test` loads each one on first use, all through
      # the single code server, while ExUnit is also compiling test files into
      # the same queue; under CPU contention a LiveView's first render can wait
      # there long enough to time out. One batch up front costs no measurable
      # time and matches a release, which boots with every module loaded.
      #
      # `test.prepare_db` creates and migrates the test database, rebuilding it
      # first when a migration it already ran has changed since.
      test: ["test.prepare_db -r Tymeslot.Repo", "test --preload-modules"],
      # Every `:e2e` test module lives in this repo, and the endpoint's server
      # and the Playwright driver start only when E2E is set, so the tag is
      # unrunnable without this alias. It is slow and needs a browser, which
      # is why it is not part of the default gate; CI runs it in `e2e.yml`. The
      # browser loads the bundles in priv/static, which nothing else rebuilds
      # outside a running dev server's watchers, so without `assets.build` a
      # JavaScript or CSS change goes untested and the run passes against the
      # stale build.
      "test.e2e": [
        &set_e2e_env/1,
        &ensure_playwright/1,
        "assets.build",
        "test.prepare_db -r Tymeslot.Repo",
        &run_e2e_tests/1
      ],
      # The Vitest suite under assets/, which `mix test` does not reach. A
      # `mix precommit` step and a CI step of its own.
      "test.js": [&run_js_tests/1],
      # npm's advisories against assets/package-lock.json. A `mix precommit`
      # step, and a nightly CI check of its own.
      "npm.audit": [&run_npm_audit/1],
      "assets.setup": [
        "tailwind.install --if-missing",
        "tymeslot.tailwind.verify",
        "esbuild.install --if-missing",
        "tymeslot.esbuild.verify"
      ],
      "assets.build":
        ["tailwind tymeslot"] ++
          Enum.map(theme_stylesheets(), &"tailwind #{&1}") ++
          [
            "esbuild tymeslot",
            "esbuild bundles",
            "esbuild embed",
            "esbuild iframe_embed",
            "esbuild altcha"
          ],
      # The minified build on its own, without digesting. Split out of
      # `assets.deploy` so that a project consuming this one as a path
      # dependency can build these assets and then digest them from its own
      # tree. `phx.digest` needs the configured `:static_compressors` modules
      # loaded, so running it here means running Mix in this project, which
      # uses a separate `_build` and would recompile the whole application
      # just to reach the digest step.
      "assets.minify":
        ["tailwind tymeslot --minify"] ++
          Enum.map(theme_stylesheets(), &"tailwind #{&1} --minify") ++
          [
            "esbuild tymeslot --minify",
            "esbuild bundles --minify",
            "esbuild embed --minify",
            "esbuild iframe_embed --minify",
            "esbuild altcha --minify"
          ],
      "assets.deploy": ["assets.minify", "phx.digest"]
    ]
  end

  # One stylesheet per booking-page theme directory; the Tailwind profiles and
  # dev watchers read the same file.
  defp theme_stylesheets do
    {keys, _binding} = Code.eval_file("config/theme_stylesheets.exs", __DIR__)
    keys
  end

  # `config/runtime.exs` reads this to start the endpoint's HTTP server, which
  # the browser connects to, and `test_helper.exs` to start the Playwright
  # driver.
  defp set_e2e_env(_args), do: System.put_env("E2E", "true")

  # The Playwright driver is the `playwright` package in assets/node_modules,
  # installed from the lockfile whenever it is missing or at another version
  # than assets/package.json pins: playwright_ex checks only a minimum, so a
  # newer leftover install would run a combination nothing has tested.
  # `playwright install` then fetches the Chromium build that driver version
  # expects, and returns at once when it is already in the shared browser
  # cache.
  defp ensure_playwright(_args) do
    assets = Path.expand("assets", __DIR__)
    pinned = json_at(Path.join(assets, "package.json"), ["devDependencies", "playwright"])
    installed = json_at(Path.join(assets, "node_modules/playwright/package.json"), ["version"])

    if installed != pinned, do: npm!(["ci"], assets)

    npm!(["exec", "--", "playwright", "install", "chromium"], assets)
  end

  defp json_at(path, keys) do
    case File.read(path) do
      {:ok, body} -> body |> JSON.decode!() |> get_in(keys)
      {:error, _reason} -> nil
    end
  end

  # Without a path, the browser suite's own directory rather than the whole
  # of `test/`: `--only e2e` over everything loads every other test module
  # only to exclude it, about a minute of a run.
  defp run_e2e_tests(args) do
    paths =
      if Enum.any?(args, &String.starts_with?(&1, "test/")),
        do: [],
        else: ["test/tymeslot_web/e2e"]

    Mix.Task.run("test", ["--color", "--preload-modules", "--only", "e2e"] ++ args ++ paths)
  end

  # `mix setup` builds the assets with the esbuild and Tailwind binaries and
  # never runs npm, so a fresh clone has no node_modules until this installs
  # them from the lockfile.
  defp run_js_tests(_args) do
    assets = Path.expand("assets", __DIR__)

    unless File.dir?(Path.join(assets, "node_modules")) do
      npm!(["ci"], assets)
    end

    npm!(["test"], assets)
  end

  # Reads only the lockfile, so it needs no node_modules. Like `hex.audit`, it
  # asks the live registry, so its answer can change without any commit here.
  # Every package it reads is a dev-only test tool, so the gate fails only on
  # high and critical advisories; the nightly audit reports every severity.
  defp run_npm_audit(_args),
    do: npm!(["audit", "--audit-level=high"], Path.expand("assets", __DIR__))

  defp npm!(args, dir) do
    unless System.find_executable("npm") do
      Mix.raise("npm is not on PATH; the JavaScript tests and the browser suite need Node.js")
    end

    case System.cmd("npm", args, cd: dir, env: [{"CI", "true"}], into: IO.stream()) do
      {_output, 0} -> :ok
      {_output, status} -> Mix.raise("npm #{Enum.join(args, " ")} failed (exit #{status})")
    end
  end
end
