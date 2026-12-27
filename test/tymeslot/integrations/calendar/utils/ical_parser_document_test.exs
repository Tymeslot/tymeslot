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

      assert {:ok, [%{uid: "one", summary: "Sprint planning"}], []} =
               ICalParser.parse_document(content)

      assert ICalParser.parse_document(content) == ICalParser.parse_with_skipped(content)
    end

    # The six lines around the padding count too.
    test "reads a document of 600,000 lines" do
      assert {:ok, [%{uid: "one"}], []} =
               ICalParser.parse_document(document(List.duplicate("X:", 599_994)))
    end

    test "refuses one more line, however the lines end" do
      content = document(List.duplicate("X:", 599_995))

      for ending <- ["\r\n", "\n", "\r"] do
        assert content |> String.replace("\r\n", ending) |> ICalParser.parse_document() ==
                 {:error, :too_large}
      end
    end

    test "reads 100,000 excluded and added dates, however they are spread" do
      dates = fn count -> "20260811" |> List.duplicate(count) |> Enum.join(",") end

      content =
        document(["EXDATE;VALUE=DATE:" <> dates.(60_000), "RDATE;VALUE=DATE:" <> dates.(40_000)])

      assert {:ok, [%{exdates: exdates, rdates: rdates}], []} = ICalParser.parse_document(content)
      assert length(exdates) == 60_000
      assert length(rdates) == 40_000
    end

    test "refuses more dates than that, blank, folded or spread over events" do
      half = String.duplicate(",", 50_000)
      event = ["END:VEVENT", "BEGIN:VEVENT", "UID:two", "DTSTART:20260811T090000Z"]

      for lines <- [
            ["EXDATE:" <> String.duplicate(",", 100_000)],
            ["EXD\r\n ATE:" <> half <> "\r\n " <> half],
            ["EXDATE:" <> half] ++ event ++ ["RDATE:" <> half]
          ] do
        assert ICalParser.parse_document(document(lines)) == {:error, :too_large}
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

          assert {:ok, [_event], []} = ICalParser.parse_document(small)
          refute_receive {:large, _result}, 500
        end,
        mode: :blocking
      )

      assert_receive {:large, {:ok, [%{uid: "one"}], []}}, 5_000
    end
  end
end
