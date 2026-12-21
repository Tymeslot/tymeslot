defmodule Tymeslot.Integrations.Calendar.ICalParserDocumentTest do
  use ExUnit.Case, async: true

  @moduletag :calendar
  @moduletag :unit

  alias Tymeslot.Integrations.Calendar.ICalParser
  alias Tymeslot.Integrations.Shared.Lock

  defp document(event_lines) do
    Enum.join(
      ["BEGIN:VCALENDAR", "BEGIN:VEVENT", "UID:one", "DTSTART:20260810T090000Z"] ++
        event_lines ++ ["END:VEVENT", "END:VCALENDAR"],
      "\r\n"
    )
  end

  describe "parse_document/1" do
    test "reads a document as parse/1 does" do
      content = document(["SUMMARY:Sprint planning"])

      assert {:ok, [%{uid: "one", summary: "Sprint planning"}]} =
               ICalParser.parse_document(content)

      assert ICalParser.parse_document(content) == ICalParser.parse(content)
    end

    # The six lines around the padding count too.
    test "reads a document of 500,000 lines" do
      assert {:ok, [%{uid: "one"}]} =
               ICalParser.parse_document(document(List.duplicate("X:", 499_994)))
    end

    test "refuses one more line, however the lines end" do
      content = document(List.duplicate("X:", 499_995))

      for ending <- ["\r\n", "\n", "\r"] do
        assert content |> String.replace("\r\n", ending) |> ICalParser.parse_document() ==
                 {:error, :too_many_lines}
      end
    end

    test "parses a large document only once no other is being parsed" do
      small = document([])
      large = document(["DESCRIPTION:" <> String.duplicate("x", 1_000_000)])
      test_pid = self()

      Lock.with_lock(
        {:ical_parser, :large_document},
        fn ->
          Task.start(fn -> send(test_pid, {:large, ICalParser.parse_document(large)}) end)

          assert {:ok, [_event]} = ICalParser.parse_document(small)
          refute_receive {:large, _result}, 500
        end,
        mode: :blocking
      )

      assert_receive {:large, {:ok, [%{uid: "one"}]}}, 5_000
    end
  end
end
