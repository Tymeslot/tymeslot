defmodule Tymeslot.Integrations.Calendar.Shared.CalendarReadsTest do
  use ExUnit.Case, async: true

  @moduletag :calendar

  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.Shared.CalendarReads

  @calendars for id <- ~w(a b c d e), do: %CalendarEntry{id: id}

  # Answers each read of `answers` in turn, telling the test of every one.
  defp read(answers) do
    test_pid = self()
    {:ok, left} = Agent.start_link(fn -> answers end)

    fn ->
      send(test_pid, :read)
      Agent.get_and_update(left, fn [answer | rest] -> {answer, rest} end)
    end
  end

  defp reads(count \\ 0) do
    receive do
      :read -> reads(count + 1)
    after
      0 -> count
    end
  end

  test "reads no more calendars at once than allowed, and answers in their order" do
    test_pid = self()

    task =
      Task.async(fn ->
        CalendarReads.each(@calendars, 3, fn calendar ->
          send(test_pid, {:reading, calendar.id, self()})

          receive do
            :answer -> {:ok, calendar.id}
          end
        end)
      end)

    first = for _read <- 1..3, do: assert_reading()
    refute_receive {:reading, _id, _pid}, 50

    Enum.each(first, &send(&1, :answer))
    for _read <- 1..2, do: send(assert_reading(), :answer)

    assert Enum.map(Task.await(task), fn {outcome, calendar} -> {outcome, calendar.id} end) ==
             for(id <- ~w(a b c d e), do: {{:ok, {:ok, id}}, id})
  end

  defp assert_reading do
    assert_receive {:reading, _id, pid}
    pid
  end

  test "waits out a short rate limit once" do
    read = read([{:error, :rate_limited, "retry_after:1"}, {:ok, [:event]}])

    assert CalendarReads.once(read) == {:ok, [:event]}
  end

  test "answers a rate limit that is still there after the wait" do
    refused = {:error, :rate_limited, "retry_after:1"}

    assert CalendarReads.once(read([refused, refused, {:ok, []}])) == refused
    assert reads() == 2
  end

  for {what, answer} <- [
        {"a rate limit that lasts longer than a visitor waits",
         {:error, :rate_limited, "retry_after:10"}},
        {"a rate limit that names no wait", {:error, :rate_limited, "Too many requests"}},
        {"any other failure", {:error, :server_error, "HTTP 503"}}
      ] do
    test "does not try again after #{what}" do
      answer = unquote(Macro.escape(answer))

      assert CalendarReads.once(read([answer, {:ok, []}])) == answer
      assert reads() == 1
    end
  end
end
