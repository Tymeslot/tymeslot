defmodule Tymeslot.Test.ProcessAccessChecker do
  @moduledoc """
  A feature access checker whose answer the test sets with `answer/1`, for
  exercising each outcome of `Tymeslot.Features.check_access/2` in turn.

  The answer is kept in the calling process and found through
  `Tymeslot.ProcessScope`, so it reaches code run in that process
  (`perform_job/2`, `Oban.drain_queue/1`) and the processes working for the
  test, such as the LiveViews it mounts, and nothing else. It is read at each
  check, so a test can mount a page under one answer and act under another.
  """

  alias Tymeslot.ProcessScope

  @key {__MODULE__, :answer}

  @doc "Makes every check in this test's processes answer `answer`."
  @spec answer(term()) :: :ok
  def answer(answer) do
    Process.put(@key, answer)
    :ok
  end

  @spec check_access(integer(), atom()) :: term()
  def check_access(_user_id, _feature) do
    case ProcessScope.find(@key, &{:ok, &1}) do
      {:ok, answer} -> answer
      :error -> :ok
    end
  end
end
