defmodule Tymeslot.Test.GitRepo do
  @moduledoc """
  A throwaway git repository for tests of the tooling that reads git.
  """

  @identity ~w[-c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false
               -c core.hooksPath=/dev/null]

  @doc "Creates an empty repository at `dir` and returns `dir`."
  @spec init!(Path.t()) :: Path.t()
  def init!(dir) do
    File.mkdir_p!(dir)
    git!(dir, ["init", "--quiet"])
    dir
  end

  @doc "Writes `files`, contents by path, and commits everything in the repository."
  @spec commit!(Path.t(), %{Path.t() => String.t()}) :: :ok
  def commit!(repo, files) do
    write!(repo, files)
    git!(repo, ["add", "--all"])
    git!(repo, ["commit", "--quiet", "--message", "change"])
    :ok
  end

  @doc "Writes `files`, contents by path, without staging them."
  @spec write!(Path.t(), %{Path.t() => String.t()}) :: :ok
  def write!(repo, files) do
    Enum.each(files, fn {path, contents} ->
      full = Path.join(repo, path)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, contents)
    end)
  end

  @doc "Runs git in `repo` and returns its trimmed output."
  @spec git!(Path.t(), [String.t()]) :: String.t()
  def git!(repo, args) do
    {out, 0} = System.cmd("git", @identity ++ args, cd: repo, env: [], stderr_to_stdout: true)
    String.trim(out)
  end
end
