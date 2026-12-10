defmodule Tymeslot.Test.JobRefusal do
  @moduledoc """
  Makes job inserts fail, for a test that covers what happens when one does.

  `refuse_inserts/2` and `with_refused_inserts/3` refuse the test's own
  inserts in `Tymeslot.Infrastructure.ObanEngine`, which answers a refused
  `Oban.insert` (any of its forms, `Ecto.Multi` ones included) with
  `{:error, reason}`. They reach the processes working for the test (the
  LiveViews it mounts, the tasks they start) and no other test, so they are
  safe in an `async: true` module. `Oban.insert_all/2` is never refused.

  `refuse_jobs/1` makes the database itself refuse the insert, for a test
  that needs the error Postgres raises rather than a refused insert. The
  trigger is created in the test's sandbox transaction, so it is rolled back
  with it and no other connection ever sees it; a LiveView or task sharing
  the test's connection does.

  `refuse_jobs/1` is for `async: false` modules only, and once per test: the
  trigger and its function have fixed names, and creating the trigger holds a
  `SHARE ROW EXCLUSIVE` lock on `oban_jobs` until the test ends, which
  makes any other connection inserting a job wait for it.

  The error is one Oban retries every few milliseconds before it raises; it
  backs off for seconds on others.
  """

  alias Ecto.Changeset
  alias Tymeslot.Infrastructure.ObanEngine
  alias Tymeslot.Repo

  @doc """
  Refuses, for the rest of the test, every insert of a job that `refuses?`
  returns `true` for, answering it with `{:error, reason}`. With no
  arguments, refuses every insert (`all/0`). A later call replaces the
  refusal.
  """
  @spec refuse_inserts((Changeset.t() -> boolean()), term()) :: :ok
  def refuse_inserts(refuses? \\ all(), reason \\ :refused_by_test)
      when is_function(refuses?, 1) do
    Process.put(ObanEngine.refusal_key(), {refuses?, reason})
    :ok
  end

  @doc """
  Runs `fun` with the inserts `refuses?` matches refused, as
  `refuse_inserts/2` does, then puts back whatever refusal was in place
  before (none, or an earlier `refuse_inserts/2`), and returns what `fun`
  returned.
  """
  @spec with_refused_inserts((Changeset.t() -> boolean()), term(), (-> result)) :: result
        when result: term()
  def with_refused_inserts(refuses?, reason, fun) when is_function(fun, 0) do
    key = ObanEngine.refusal_key()
    previous = Process.get(key)
    refuse_inserts(refuses?, reason)

    try do
      fun.()
    after
      if previous, do: Process.put(key, previous), else: Process.delete(key)
    end
  end

  @doc "A `refuses?` function matching every job."
  @spec all() :: (Changeset.t() -> boolean())
  def all, do: fn _changeset -> true end

  @doc "A `refuses?` function matching the jobs of `worker`."
  @spec worker(module()) :: (Changeset.t() -> boolean())
  def worker(worker) when is_atom(worker) do
    name = inspect(worker)
    &(Changeset.get_field(&1, :worker) == name)
  end

  @doc """
  A `refuses?` function matching the jobs whose args carry `action` under
  `"action"` (or `:action`, as a changeset's args may still be keyed), as the
  email worker's do.
  """
  @spec action(String.t()) :: (Changeset.t() -> boolean())
  def action(action) when is_binary(action) do
    fn changeset ->
      args = Changeset.get_field(changeset, :args)
      Map.get(args, "action", Map.get(args, :action)) == action
    end
  end

  @doc """
  Refuses every insert of a job for `worker` with a database error. For
  `async: false` modules only; see the moduledoc.
  """
  @spec refuse_jobs(module()) :: :ok
  def refuse_jobs(worker) when is_atom(worker) do
    name = inspect(worker)

    Repo.query!("""
    CREATE FUNCTION refuse_test_jobs() RETURNS trigger AS $$
    BEGIN
      IF NEW.worker = '#{name}' THEN
        RAISE EXCEPTION 'jobs for #{name} refused by the test'
          USING ERRCODE = 'serialization_failure';
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_test_jobs BEFORE INSERT ON oban_jobs
    FOR EACH ROW EXECUTE FUNCTION refuse_test_jobs()
    """)

    :ok
  end
end
