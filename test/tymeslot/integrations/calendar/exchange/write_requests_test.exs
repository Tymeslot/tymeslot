defmodule Tymeslot.Integrations.Calendar.Exchange.WriteRequestsTest do
  use ExUnit.Case, async: true

  import SweetXml, only: [sigil_x: 2]

  @moduletag :integrations

  alias Tymeslot.Integrations.Calendar.Exchange.Soap
  alias Tymeslot.Integrations.Calendar.Exchange.WriteRequests

  describe "create_item/2" do
    test "builds a well-formed request from pasted text carrying characters XML forbids" do
      spec = %{
        summary: "Planning\vcall",
        description: "Agenda\fsee notes\x01",
        location: "Room\x0B 4",
        start_time: ~U[2026-09-03 09:00:00Z],
        end_time: ~U[2026-09-03 10:00:00Z]
      }

      assert {:ok, doc} =
               spec |> WriteRequests.create_item(:calendar) |> Soap.envelope() |> Soap.parse()

      assert Soap.xpath(doc, ~x"//t:CalendarItem/t:Subject/text()"s) == "Planningcall"
      assert Soap.xpath(doc, ~x"//t:CalendarItem/t:Body/text()"s) == "Agendasee notes"
      assert Soap.xpath(doc, ~x"//t:CalendarItem/t:Location/text()"s) == "Room 4"
    end

    # EWS validates the order: `t:Item`'s elements come before `t:Start`.
    test "marks the item with the creation key, where the schema has it" do
      spec = %{
        start_time: ~U[2026-09-03 09:00:00Z],
        end_time: ~U[2026-09-03 10:00:00Z],
        reminder_minutes: 10,
        creation_key: "key-1"
      }

      assert {:ok, doc} =
               spec |> WriteRequests.create_item(:calendar) |> Soap.envelope() |> Soap.parse()

      assert Soap.text(doc, ~x"//t:CalendarItem/t:ExtendedProperty/t:Value/text()") == "key-1"

      names = for %{name: name} <- Soap.xpath(doc, ~x"//t:CalendarItem"e).children, do: name

      assert Enum.take(names, 4) ==
               ~w(ReminderIsSet ReminderMinutesBeforeStart ExtendedProperty Start)
    end
  end
end
