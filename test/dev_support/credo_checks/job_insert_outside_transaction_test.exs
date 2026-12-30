Code.require_file(
  "dev_support/credo_checks/job_insert_outside_transaction.ex",
  Path.join(__DIR__, "../../..")
)

defmodule CredoChecks.JobInsertOutsideTransactionTest do
  use Credo.Test.Case, async: true

  alias CredoChecks.JobInsertOutsideTransaction

  @moduletag :dev_support

  setup_all do
    Application.ensure_all_started(:credo)
    :ok
  end

  # The issues of a module whose body is `body`, whose first line is line 2.
  defp check(body, filename \\ "lib/my_app/billing.ex", params \\ []) do
    "defmodule MyApp.Billing do\n#{body}\nend\n"
    |> to_source_file(filename)
    |> run_check(JobInsertOutsideTransaction, params)
  end

  defp flagged(issues), do: Enum.map(issues, &{&1.line_no, &1.trigger})

  describe "a plain insert inside another repo's transaction" do
    test "is flagged at the insert, however the repo is reached" do
      for receiver <- ["repo()", "OtherRepo", "BillingQueries", "OtherRepo.current()"] do
        issues =
          check("""
            def go(job) do
              #{receiver}.transaction(fn ->
                Oban.insert(job)
              end)
            end
          """)

        assert {receiver, flagged(issues)} == {receiver, [{4, "Oban.insert"}]}
      end
    end

    test "is flagged in every form that takes no multi" do
      issues =
        check("""
          def go(job, jobs) do
            repo().transact(fn ->
              job |> Oban.insert()
              Oban.insert(job, timeout: 5)
              Oban.insert!(job)
              Oban.insert!(MyOban, job, [])
              Oban.insert_all(jobs)
              Enum.each(jobs, &Oban.insert/1)
              Enum.each(jobs, &Oban.insert!(&1))
            end)
          end
        """)

      assert flagged(issues) == [
               {4, "Oban.insert"},
               {5, "Oban.insert"},
               {6, "Oban.insert!"},
               {7, "Oban.insert!"},
               {8, "Oban.insert_all"},
               {9, "Oban.insert"},
               {10, "Oban.insert!"}
             ]
    end

    test "is flagged in a function piped into the transaction" do
      issues =
        check("""
          def go(job) do
            fn -> Oban.insert(job) end |> repo().transaction()
          end
        """)

      assert flagged(issues) == [{3, "Oban.insert"}]
    end

    test "is flagged in a step of a multi" do
      issues =
        check("""
          def go(job) do
            Multi.new()
            |> Multi.run(:job, fn _repo, _changes -> Oban.insert(job) end)
            |> Ecto.Multi.merge(fn _changes ->
              Oban.insert!(job)
              Multi.new()
            end)
          end
        """)

      assert flagged(issues) == [{4, "Oban.insert"}, {6, "Oban.insert!"}]
    end
  end

  describe "an insert the transaction reaches through the module's own functions" do
    test "is flagged through any number of them, recursive ones included" do
      issues =
        check("""
          def go(row), do: repo().transaction(fn -> write(row) end)

          defp write(row), do: row |> save() |> notify(:now)

          defp save(row), do: save(row)

          defp notify(row, _when) when is_map(row) do
            Oban.insert(row.job)
          end
        """)

      assert flagged(issues) == [{9, "Oban.insert"}]
    end

    test "is flagged when they are captured" do
      issues =
        check("""
          def go, do: repo().transaction(&notify/0)

          defp notify, do: Oban.insert(job())

          def each(rows), do: repo().transaction(fn -> Enum.each(rows, &notify/1) end)

          defp notify(row), do: Oban.insert(row)
        """)

      assert flagged(issues) == [{4, "Oban.insert"}, {8, "Oban.insert"}]
    end

    test "is flagged in what a function running its argument in a transaction is given" do
      issues =
        check("""
          def go(id), do: locked(id, fn row -> Oban.insert(row.job) end)

          defp locked(id, fun) do
            BillingQueries.transaction(fn -> id |> get() |> fun.() end)
          end

          def pass(job), do: in_transaction(fn -> Oban.insert!(job) end)

          defp in_transaction(fun), do: repo().transaction(fun)
        """)

      assert flagged(issues) == [{2, "Oban.insert"}, {8, "Oban.insert!"}]
    end
  end

  describe "an insert that is not flagged" do
    test "a job added to a multi" do
      issues =
        check("""
          def go(job, jobs) do
            BillingQueries.transaction(fn ->
              BillingQueries.run_multi(Oban.insert(Multi.new(), :notice, job))

              Multi.new()
              |> Oban.insert(:one, job)
              |> Oban.insert_all(:many, jobs)
              |> repo().transaction()
            end)
          end
        """)

      assert flagged(issues) == []
    end

    test "one in a transaction of the repo Oban writes through" do
      for {alias_line, repo} <- [
            {"alias Tymeslot.Repo", "Repo"},
            {"alias Tymeslot.{Clock, Repo}", "Repo"},
            {"alias Tymeslot.Repo, as: Core", "Core"},
            {"", "Tymeslot.Repo"}
          ] do
        issues =
          check("""
            #{alias_line}
            def go(job), do: #{repo}.transaction(fn -> Oban.insert(job) end)
          """)

        assert {repo, flagged(issues)} == {repo, []}
      end
    end

    test "but another repo aliased as Repo is not taken for it" do
      issues =
        check("""
          alias MyApp.OtherRepo, as: Repo
          def go(job), do: Repo.transaction(fn -> Oban.insert(job) end)
        """)

      assert flagged(issues) == [{3, "Oban.insert"}]
    end

    test "one made once the transaction has returned, or outside any" do
      issues =
        check("""
          def go(job) do
            case repo().transaction(fn -> :done end) do
              {:ok, _done} -> Oban.insert(job)
              error -> error
            end
          end

          def alone(job), do: notify(job)

          defp notify(job), do: Oban.insert(job)
        """)

      assert flagged(issues) == []
    end

    test "one in a mix task or a test" do
      body = "  def go(job), do: repo().transaction(fn -> Oban.insert(job) end)"

      for filename <- ["lib/mix/tasks/seed.ex", "test/my_app/billing_test.exs"] do
        assert {filename, flagged(check(body, filename))} == {filename, []}
      end
    end
  end

  test "a function listed as called in a transaction counts as part of one" do
    body = """
      def confirm(job), do: queue(job)
      def other(job), do: Oban.insert(job)

      defp queue(job), do: Oban.insert(job)
    """

    listed = fn module -> [called_in_transaction: [{module, :confirm}]] end

    assert flagged(check(body)) == []

    assert flagged(check(body, "lib/my_app/billing.ex", listed.(MyApp.Billing))) ==
             [{5, "Oban.insert"}]

    assert flagged(check(body, "lib/my_app/billing.ex", listed.(MyApp.Elsewhere))) == []
  end

  test "the repos Oban writes through are the :oban_repos param" do
    body = "  def go(job), do: MyApp.JobsRepo.transaction(fn -> Oban.insert(job) end)"

    assert flagged(check(body)) == [{2, "Oban.insert"}]
    assert flagged(check(body, "lib/my_app/billing.ex", oban_repos: [MyApp.JobsRepo])) == []
  end
end
