defmodule Tymeslot.CalendarGrid.WriteTaskTest do
  @moduledoc """
  A calendar write runs in a supervised task and always answers the process
  that started it, with its result or, if it crashed, the crash result.
  """

  use ExUnit.Case, async: true

  @moduletag :calendar

  import ExUnit.CaptureLog

  alias Tymeslot.CalendarGrid.WriteReports
  alias Tymeslot.CalendarGrid.WriteTask

  # Nobody's: no page of theirs is open.
  @user_id 0

  test "sends the result back tagged" do
    assert :ok =
             WriteTask.start(@user_id, :event_update_result, fn -> {:ok, :written} end, :crashed)

    assert_receive {:event_update_result, {:ok, :written}}
  end

  test "sends the crash result when the write raises" do
    capture_log(fn ->
      assert :ok =
               WriteTask.start(
                 @user_id,
                 :event_update_result,
                 fn -> raise "boom" end,
                 {:error, :crashed}
               )

      assert_receive {:event_update_result, {:error, :crashed}}
    end)
  end

  test "a {tag, ref} tag answers with the ref, so many of one kind can run at once" do
    assert :ok =
             WriteTask.start(
               @user_id,
               {:calendar_create_result, "d1"},
               fn -> {:ok, :one} end,
               :crashed
             )

    assert :ok =
             WriteTask.start(
               @user_id,
               {:calendar_create_result, "d2"},
               fn -> {:ok, :two} end,
               :crashed
             )

    assert_receive {:calendar_create_result, "d1", {:ok, :one}}
    assert_receive {:calendar_create_result, "d2", {:ok, :two}}
  end

  test "a {tag, ref} tag answers with the ref and the crash result when the write raises" do
    capture_log(fn ->
      assert :ok =
               WriteTask.start(
                 @user_id,
                 {:calendar_create_result, "d1"},
                 fn -> raise "boom" end,
                 :crashed
               )

      assert_receive {:calendar_create_result, "d1", :crashed}
    end)
  end

  describe "once the process that started it has gone" do
    setup do
      user_id = System.unique_integer([:positive])
      :ok = WriteReports.listen(user_id)
      {:ok, user_id: user_id}
    end

    test "a failure is told on the organiser's open page, once", %{user_id: user_id} do
      write_from_a_gone_process(user_id, {:error, :provider_down})

      assert_receive {:calendar_write_report,
                      {:calendar_create_result, "d1", {:error, :provider_down}}}

      refute_receive {:calendar_write_report, _message}, 50
    end

    test "a success is told to nobody", %{user_id: user_id} do
      write_from_a_gone_process(user_id, {:ok, :written})
      refute_receive {:calendar_write_report, _message}, 50
    end

    test "a create that leaves the organiser something to do is told", %{user_id: user_id} do
      for created <- [%{warning: "No video link."}, %{reauth_required: true}] do
        write_from_a_gone_process(user_id, {:ok, created})

        assert_receive {:calendar_write_report, {:calendar_create_result, "d1", {:ok, ^created}}}
      end

      write_from_a_gone_process(user_id, {:ok, %{warning: nil, reauth_required: false}})
      refute_receive {:calendar_write_report, _message}, 50
    end

    test "a move is told when its original may still be there", %{user_id: user_id} do
      for source <- [:left_behind, :unknown] do
        write_from_a_gone_process(user_id, {:ok, [source: source]}, :event_move_result)
        assert_receive {:calendar_write_report, {:event_move_result, {:ok, [source: ^source]}}}
      end

      for source <- [nil, :queued_delete] do
        write_from_a_gone_process(user_id, {:ok, [source: source]}, :event_move_result)
      end

      refute_receive {:calendar_write_report, _message}, 50
    end

    test "another organiser's page hears nothing", %{user_id: user_id} do
      write_from_a_gone_process(user_id + 1_000_000_000, {:error, :provider_down})
      refute_receive {:calendar_write_report, _message}, 50
    end
  end

  # Starts a write answering `result` from a process that is gone by the time
  # the write returns.
  defp write_from_a_gone_process(user_id, result, tag \\ {:calendar_create_result, "d1"}) do
    test_pid = self()

    owner =
      spawn(fn ->
        WriteTask.start(
          user_id,
          tag,
          fn ->
            send(test_pid, {:writing, self()})
            receive do: (:finish -> result)
          end,
          :crashed
        )
      end)

    ref = Process.monitor(owner)
    assert_receive {:DOWN, ^ref, :process, ^owner, _reason}
    assert_receive {:writing, task}
    send(task, :finish)
  end
end
