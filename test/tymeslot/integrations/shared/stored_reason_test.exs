defmodule Tymeslot.Integrations.Shared.StoredReasonTest do
  use ExUnit.Case, async: true

  @moduletag :integrations
  @moduletag :unit

  alias Tymeslot.Integrations.Shared.StoredReason

  @named "The mailbox %{address} does not exist on this server."

  describe "with_bindings/2 and translate/1" do
    test "interpolates the stored address into the English" do
      stored = StoredReason.with_bindings(@named, address: "sam@example.com")

      assert StoredReason.translate(stored) ==
               "The mailbox sam@example.com does not exist on this server."
    end

    test "interpolates the stored address into the reader's locale" do
      stored = StoredReason.with_bindings(@named, address: "sam@example.com")

      Gettext.with_locale(TymeslotWeb.Gettext, "de", fn ->
        assert StoredReason.translate(stored) ==
                 "Das Postfach sam@example.com gibt es auf diesem Server nicht."
      end)
    end

    test "reads back an address holding the characters the encoding uses" do
      address = "o'neil+a&b=c\u001F%@example.com"
      stored = StoredReason.with_bindings(@named, address: address)

      assert StoredReason.msgid(stored) == @named

      assert StoredReason.translate(stored) ==
               "The mailbox #{address} does not exist on this server."
    end

    test "refuses a binding it does not know" do
      assert_raise ArgumentError, fn ->
        StoredReason.with_bindings(@named, user: "sam")
      end
    end
  end

  describe "translate/1 of a reason stored without bindings" do
    test "translates a plain msgid into the reader's locale" do
      Gettext.with_locale(TymeslotWeb.Gettext, "de", fn ->
        assert StoredReason.translate("The calendar server refused the request.") ==
                 "Der Kalenderserver hat die Anfrage abgelehnt."
      end)
    end

    test "returns a string that is no msgid as stored" do
      assert StoredReason.translate("econnrefused at 10.0.0.1") == "econnrefused at 10.0.0.1"
      assert StoredReason.msgid("econnrefused at 10.0.0.1") == "econnrefused at 10.0.0.1"
    end

    test "ignores a stored binding it does not know rather than creating an atom" do
      stored =
        @named <> "\u001F" <> URI.encode_query(%{"address" => "sam@example.com", "x" => "y"})

      assert StoredReason.translate(stored) ==
               "The mailbox sam@example.com does not exist on this server."
    end
  end
end
