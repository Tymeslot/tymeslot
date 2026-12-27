defmodule Tymeslot.Integrations.Calendar.Ics.FeedTextTest do
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :integrations
  @moduletag :unit

  alias Tymeslot.Integrations.Calendar.Ics.FeedText

  @body_bytes 2_000_000

  # The largest result is three times its document (a replacement character
  # for every byte), and a binary that grows holds up to twice its size.
  @most_times_the_body 10

  # Feeds are read several at a time, so none may cost much more than its size
  # to clean, whatever it is filled with.
  for {name, filling, content_type, cleaned_bytes} <- [
        {"null bytes", <<0>>, nil, 0},
        {"bytes that stand for nothing", <<0x81>>, nil, 3 * @body_bytes},
        {"broken UTF-8", <<0x80>>, "text/calendar; charset=utf-8", 3 * @body_bytes},
        {"characters broken by a line fold", "\xC3\n \xA9", nil, div(@body_bytes, 2)}
      ] do
    test "a document full of #{name} takes little memory to clean" do
      filling = unquote(filling)
      body = String.duplicate(filling, div(@body_bytes, byte_size(filling)))

      assert {:ok, cleaned} =
               clean_within(@most_times_the_body * @body_bytes, body, unquote(content_type))

      assert byte_size(cleaned) == unquote(cleaned_bytes)
      assert String.valid?(cleaned)
    end
  end

  test "a UTF-16 document full of null bytes takes little memory to clean" do
    body = <<0xFF, 0xFE>> <> String.duplicate(<<0>>, @body_bytes)
    assert {:ok, ""} = clean_within(@most_times_the_body * @body_bytes, body, nil)
  end

  # Runs in a process of its own, which is killed once it holds more than
  # `max_bytes`, binaries included.
  defp clean_within(max_bytes, body, content_type) do
    test_pid = self()

    limit = %{
      size: div(max_bytes, :erlang.system_info(:wordsize)),
      kill: true,
      error_logger: false,
      include_shared_binaries: true
    }

    {pid, ref} =
      :erlang.spawn_opt(
        fn -> send(test_pid, {self(), FeedText.clean(body, content_type)}) end,
        [:monitor, max_heap_size: limit]
      )

    receive do
      {^pid, cleaned} -> {:ok, cleaned}
      {:DOWN, ^ref, :process, ^pid, reason} -> {:error, reason}
    after
      30_000 -> {:error, :timeout}
    end
  end
end
