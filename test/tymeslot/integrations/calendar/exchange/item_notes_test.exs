defmodule Tymeslot.Integrations.Calendar.Exchange.ItemNotesTest do
  use Tymeslot.ExchangeCase, async: true

  @moduletag :integrations
  @moduletag :calendar

  alias Tymeslot.Integrations.Calendar.Exchange.ItemNotes

  test "answers the plain text as the server sent it" do
    respond_with_body(~s(<t:Body BodyType="Text">One &lt;two&gt;&#13;\nThree</t:Body>))
    assert ItemNotes.fetch(config(), "item-1") == {:ok, "One <two>\nThree"}
  end

  test "takes the markup off a body answered as HTML" do
    html =
      "<html><head><style>p { margin: 0 }</style></head><body><p>Bring Q&amp;A</p><p>Room&nbsp;1<br>Floor 2</p></body></html>"

    respond_with_body(~s(<t:Body BodyType="HTML"><![CDATA[#{html}]]></t:Body>))

    assert {:ok, notes} = ItemNotes.fetch(config(), "item-1")
    assert String.replace(notes, " ", " ") == "Bring Q&A\nRoom 1\nFloor 2"
  end

  test "keeps accented text and the addresses behind links" do
    html = """
    <html><body><!--[if gte mso 9]><xml>Word</xml><![endif]-->
    <p class="MsoNormal">Voilà: <a class="x" href="https://zoom.example.com/j/1?a=1&amp;b=2">Join</a></p>
    <p><a href='mailto:ada@example.com'>ada@example.com</a> <a href="https://a.example.com">https://a.example.com</a></p>
    </body></html>
    """

    respond_with_body(~s(<t:Body BodyType="HTML"><![CDATA[#{html}]]></t:Body>))
    assert {:ok, notes} = ItemNotes.fetch(config(), "item-1")

    assert notes |> String.split("\n") |> Enum.map(&String.trim/1) == [
             "Voilà: Join <https://zoom.example.com/j/1?a=1&b=2>",
             "ada@example.com https://a.example.com"
           ]
  end

  test "turns notes into HTML that reads back the same, with working links" do
    notes = "Q&A <draft>\n\nJoin (https://v.example.com/r?a=1&b=2). à bientôt"
    html = ItemNotes.to_html(notes)

    assert html =~
             ~s[(<a href="https://v.example.com/r?a=1&amp;b=2">https://v.example.com/r?a=1&amp;b=2</a>).]

    respond_with_body(~s(<t:Body BodyType="HTML"><![CDATA[#{html}]]></t:Body>))
    assert ItemNotes.fetch(config(), "item-1") == {:ok, notes}

    respond_with_body(~s(<t:Body BodyType="HTML"><![CDATA[#{ItemNotes.to_html(nil)}]]></t:Body>))
    assert ItemNotes.fetch(config(), "item-1") == {:ok, nil}
  end

  test "answers nil for an item without notes" do
    for body <- ["", ~s(<t:Body BodyType="Text"/>), ~s(<t:Body BodyType="Text">\n </t:Body>)] do
      respond_with_body(body)
      assert ItemNotes.fetch(config(), "item-1") == {:ok, nil}
    end
  end

  test "does not take a missing item for one without notes" do
    respond_with(200, response_envelope("GetItem", "<m:Items/>"))
    assert ItemNotes.fetch(config(), "item-1") == {:error, :item_not_returned}
  end

  defp respond_with_body(body) do
    respond_with(
      200,
      response_envelope(
        "GetItem",
        ~s(<m:Items><t:CalendarItem><t:ItemId Id="item-1"/>#{body}</t:CalendarItem></m:Items>)
      )
    )
  end
end
