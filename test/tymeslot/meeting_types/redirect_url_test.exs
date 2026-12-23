defmodule Tymeslot.MeetingTypes.RedirectUrlTest do
  @moduledoc """
  The redirect address rule, alone and through the meeting type changeset:
  blank is none, and anything else must be an absolute http(s) address the
  booking page can safely hand the browser.
  """

  use ExUnit.Case, async: true

  @moduletag :meeting_types

  alias Ecto.Changeset
  alias Phoenix.LiveView
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.MeetingTypes.RedirectUrl

  describe "check/1" do
    test "blank is no address" do
      for blank <- [nil, "", "   "], do: assert(RedirectUrl.check(blank) == {:ok, nil})
    end

    test "an absolute http or https address is accepted, trimmed" do
      assert RedirectUrl.check(" https://example.com/thanks?a=1 ") ==
               {:ok, "https://example.com/thanks?a=1"}

      assert RedirectUrl.check("http://example.com") == {:ok, "http://example.com"}
    end

    test "the scheme is stored in lower case, which the booking page's redirect needs" do
      for typed <- ["HTTPS://example.com/Thanks", "Https://example.com/Thanks"] do
        assert {:ok, "https://example.com/Thanks" = url} = RedirectUrl.check(typed)

        assert %{redirected: {:redirect, %{external: ^url}}} =
                 LiveView.redirect(%LiveView.Socket{}, external: url)
      end
    end

    test "non-ASCII characters are stored as a browser sends them" do
      assert RedirectUrl.check("https://münchen.de:8443/für?q=ł#ü") ==
               {:ok, "https://xn--mnchen-3ya.de:8443/f%C3%BCr?q=%C5%82#%C3%BC"}

      assert RedirectUrl.check("https://example.com/f%C3%BCr") ==
               {:ok, "https://example.com/f%C3%BCr"}
    end

    test "anything a browser should not be sent to is refused" do
      for bad <- [
            "example.com/thanks",
            "/thank-you",
            "javascript:alert(1)",
            "data:text/html,hi",
            "ftp://example.com",
            "https:///path",
            "https://",
            "https://exa mple.com",
            "https://exa＠mple.com",
            "https://ü@example.com",
            123
          ] do
        assert {:error, {_message, _opts}} = RedirectUrl.check(bad), "accepted #{inspect(bad)}"
      end
    end

    test "an address over the limit is refused" do
      long = "https://example.com/" <> String.duplicate("a", RedirectUrl.max_length())

      assert {:error, {"should be at most %{count} character(s)", opts}} = RedirectUrl.check(long)
      assert opts[:count] == RedirectUrl.max_length()
    end
  end

  describe "the meeting type changeset" do
    defp changeset(attrs) do
      MeetingTypeSchema.changeset(
        %MeetingTypeSchema{},
        Map.merge(%{name: "Intro", duration_minutes: 30, user_id: 1}, attrs)
      )
    end

    test "stores a blank address as nil" do
      changeset = changeset(%{redirect_url: "  "})

      refute Keyword.has_key?(changeset.errors, :redirect_url)
      assert Changeset.get_field(changeset, :redirect_url) == nil
    end

    test "stores a valid address trimmed, with the switch" do
      changeset =
        changeset(%{redirect_url: " https://example.com/t ", redirect_pass_details: true})

      refute Keyword.has_key?(changeset.errors, :redirect_url)
      assert Changeset.get_change(changeset, :redirect_url) == "https://example.com/t"
      assert Changeset.get_change(changeset, :redirect_pass_details) == true
    end

    test "stores the address in the form a browser sends" do
      changeset = changeset(%{redirect_url: "HTTPS://münchen.de/danke"})

      assert Changeset.get_change(changeset, :redirect_url) == "https://xn--mnchen-3ya.de/danke"
    end

    test "refuses an invalid address" do
      changeset = changeset(%{redirect_url: "example.com"})

      assert {"must be a full web address starting with http:// or https://", _opts} =
               changeset.errors[:redirect_url]
    end
  end
end
