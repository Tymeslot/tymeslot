defmodule Tymeslot.Infrastructure.Logging.ProviderBodyTest do
  use ExUnit.Case, async: true

  @moduletag :infrastructure
  @moduletag :security
  @moduletag :unit

  alias Tymeslot.Infrastructure.Logging.ProviderBody

  @scope_error %{
    "error" => %{
      "code" => 403,
      "message" => "Request had insufficient authentication scopes.",
      "status" => "PERMISSION_DENIED",
      "details" => [
        %{
          "@type" => "type.googleapis.com/google.rpc.ErrorInfo",
          "reason" => "ACCESS_TOKEN_SCOPE_INSUFFICIENT",
          "domain" => "googleapis.com",
          "metadata" => %{"service" => "calendar-json.googleapis.com"}
        }
      ]
    }
  }

  describe "redact/1" do
    test "leaves a Google scope error as it came" do
      body = Jason.encode!(@scope_error, pretty: true)

      assert Jason.decode!(ProviderBody.redact(body)) == @scope_error
    end

    test "redacts credentials by key, at any level" do
      body = ~s({"access_token":"s3cret-a","list":[{"signing_key":"s3cret-b","id":7}],"apiKey":1})

      assert Jason.decode!(ProviderBody.redact(body)) == %{
               "access_token" => "[REDACTED]",
               "list" => [%{"signing_key" => "[REDACTED]", "id" => 7}],
               "apiKey" => "[REDACTED]"
             }
    end

    test "redacts a credential inside a message" do
      redacted = ProviderBody.redact(~s({"message":"Rejected header Bearer ya29.leaked"}))

      assert Jason.decode!(redacted) == %{"message" => "Rejected header Bearer [REDACTED]"}
    end

    test "drops what is nested deeper than redaction reaches" do
      body = Enum.reduce(1..20, ~s({"password":"s3cret"}), fn _level, acc -> ~s({"a":#{acc}}) end)

      redacted = ProviderBody.redact(body)
      assert redacted =~ "[NESTED TOO DEEPLY]"
      refute redacted =~ "s3cret"
    end

    test "falls back to the text redactor for a body that is not JSON" do
      assert ProviderBody.redact(~s(oops, access_token="s3cret" and token=abc)) =~ "oops"
      refute ProviderBody.redact(~s(<p>"access_token": "s3cret"</p>)) =~ "s3cret"
      refute ProviderBody.redact(~s({"access_token": "s3cret", )) =~ "s3cret"
      refute ProviderBody.redact(%{"access_token" => "s3cret"}) =~ "s3cret"
    end

    test "cuts a long body" do
      body = Jason.encode!(%{message: String.duplicate("x y ", 1_000)})

      assert byte_size(ProviderBody.redact(body)) == 2_048 + byte_size("... [TRUNCATED]")
    end
  end

  describe "excerpt/1" do
    test "masks GUIDs and email addresses" do
      assert ProviderBody.excerpt(
               "Mailbox 3f2b8c1e-9d47-4a60-b1c5-7e8f90a1b2c3 of jane@example.com is full"
             ) == "Mailbox [GUID] of j***@example.com is full"
    end

    test "masks an address the cut would have shortened" do
      excerpt = ProviderBody.excerpt(String.duplicate("x ", 95) <> "jane.doe@example.com")

      refute excerpt =~ "jane"
      assert excerpt =~ "j***@"
      assert String.ends_with?(excerpt, "... [TRUNCATED]")
    end

    test "keeps the reason of a Google scope error readable" do
      body = Jason.encode!(%{reason: "ACCESS_TOKEN_SCOPE_INSUFFICIENT", domain: "googleapis.com"})

      assert Jason.decode!(ProviderBody.excerpt(body)) == Jason.decode!(body)
    end
  end
end
