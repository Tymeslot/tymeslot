defmodule Tymeslot.Utils.TextLengthTest do
  use ExUnit.Case, async: true

  @moduletag :utils

  alias Tymeslot.Utils.TextLength

  # One grapheme, seven codepoints.
  @family "👨‍👩‍👧‍👦"

  describe "count/1" do
    test "counts codepoints rather than graphemes" do
      assert TextLength.count("") == 0
      assert TextLength.count("Zażółć") == 6
      assert TextLength.count(@family <> @family) == 14
    end
  end

  describe "cut/2" do
    test "leaves text within the limit alone" do
      assert TextLength.cut("", 0) == ""
      assert TextLength.cut("Focus", 5) == "Focus"
      assert TextLength.cut("Zażółć", 6) == "Zażółć"
      assert TextLength.cut(@family, 7) == @family
    end

    test "cuts plain text at the limit" do
      assert TextLength.cut("Focus time", 5) == "Focus"
      assert TextLength.cut("Zażółć gęślą", 6) == "Zażółć"
      assert TextLength.cut("Focus", 0) == ""
    end

    test "drops a grapheme that does not fit whole" do
      combining_acute = <<0x0301::utf8>>

      assert TextLength.cut(@family <> @family, 13) == @family
      assert TextLength.cut(@family, 6) == ""
      assert TextLength.cut("cafe" <> combining_acute, 4) == "caf"
    end

    test "stops at the first grapheme that does not fit, skipping none" do
      assert TextLength.cut("ab" <> @family <> "cd", 5) == "ab"
    end

    test "cuts text that is not valid UTF-8 without raising" do
      assert TextLength.cut(<<"ab", 0xFF, 0xFE, "cd">>, 3) == <<"ab", 0xFF>>
    end
  end
end
