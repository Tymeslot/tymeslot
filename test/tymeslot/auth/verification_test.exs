defmodule Tymeslot.Auth.VerificationTest do
  # async: false — tests use Repo.update_all to manipulate timestamps directly,
  # which requires exclusive sandbox access to avoid interfering with other tests.
  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :auth
  @moduletag sync: :logger

  alias Tymeslot.Auth.SignupBrowser
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Auth.UserTokenQueries
  alias Tymeslot.Auth.Verification
  alias Tymeslot.Emails.EmailScheduler
  alias Tymeslot.Repo
  alias Tymeslot.Security.{RateLimiter, Token}
  alias Tymeslot.Test.JobRefusal
  alias Tymeslot.Test.LogCapture
  alias Tymeslot.Workers.EmailWorker
  alias TymeslotWeb.Helpers.ClientIP

  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Tymeslot.Factory

  describe "verify_email_and_maybe_login/2" do
    @browser "the-browser-that-signed-up"

    defp user_with_link(browser) do
      user = insert(:unverified_user)
      {:ok, _user, token} = Verification.issue_verification_token(user.id, browser)
      {user, token}
    end

    defp follow(token, browser),
      do: Verification.verify_email_and_maybe_login(token, ip: "203.0.113.9", browser: browser)

    test "grants auto-login in the browser that asked for the link" do
      {user, token} = user_with_link(@browser)

      assert {:ok, verified, :auto_login} = follow(token, @browser)
      assert verified.id == user.id
      assert verified.verified_at
    end

    test "verifies but requires a manual login in any other browser" do
      for browser <- ["another-browser", nil] do
        {user, token} = user_with_link(@browser)

        assert {:ok, _verified, :manual} = follow(token, browser)
        assert Repo.reload!(user).verified_at
      end
    end

    test "requires a manual login when the link was asked for by no browser" do
      for browser <- [@browser, nil] do
        {_user, token} = user_with_link(nil)
        assert {:ok, _verified, :manual} = follow(token, browser)
      end
    end

    test "a link rebound to another browser is not a link at all" do
      {user, token} = user_with_link(@browser)
      [random, _fingerprint] = String.split(token, ".")

      for forged <- [random, SignupBrowser.bind(random, "another-browser")] do
        assert {:error, :invalid_token} = follow(forged, "another-browser")
      end

      refute Repo.reload!(user).verified_at
    end

    test "rejects an unknown token" do
      assert {:error, :invalid_token} =
               Verification.verify_email_and_maybe_login("no-such-token", ip: "203.0.113.9")
    end
  end

  describe "verify_user/1 with token" do
    test "verification tokens are single-use" do
      user = insert(:unverified_user)
      token = Token.generate()

      {:ok, _result} = UserTokenQueries.set_verification_token(user, token)

      # Use the token
      {:ok, _verified_user} = Verification.verify_user(token)

      # Second use fails
      assert {:error, :invalid_token} = Verification.verify_user(token)
    end

    test "verifying a user emits anonymous [:tymeslot, :auth, :email_verified] telemetry" do
      user = insert(:unverified_user)
      token = Token.generate()
      {:ok, _result} = UserTokenQueries.set_verification_token(user, token)

      ref = :telemetry_test.attach_event_handlers(self(), [[:tymeslot, :auth, :email_verified]])

      {:ok, _verified_user} = Verification.verify_user(token)

      assert_received {[:tymeslot, :auth, :email_verified], ^ref, %{count: 1}, %{}}
    end

    test "expired token (>24 hours) returns {:error, :token_expired}" do
      user = insert(:unverified_user)
      token = Token.generate()

      {:ok, _result} = UserTokenQueries.set_verification_token(user, token)

      # Manually set verification_sent_at to 25 hours ago to simulate expiry
      expired_time = DateTime.add(DateTime.utc_now(), -25 * 3600, :second)

      Repo.update_all(
        from(u in UserSchema, where: u.id == ^user.id),
        set: [verification_sent_at: expired_time]
      )

      assert {:error, :token_expired} = Verification.verify_user(token)
    end

    test "invalid/non-existent token returns {:error, :invalid_token}" do
      assert {:error, :invalid_token} = Verification.verify_user("nonexistent-token-value")
    end

    test "verifying stamps the token as used and clears it, so reuse fails at lookup" do
      user = insert(:unverified_user)
      token = Token.generate()

      {:ok, _result} = UserTokenQueries.set_verification_token(user, token)

      # First use succeeds
      {:ok, _verified_user} = Verification.verify_user(token)

      verified = Repo.reload!(user)
      assert %DateTime{} = verified.verification_token_used_at
      assert is_nil(verified.verification_token)

      # The lookup requires a matching token *and* an unset used_at marker, so a
      # replay is never classified as expired: it is simply an unknown token.
      assert {:error, :invalid_token} = Verification.verify_user(token)
    end
  end

  describe "resend_verification_email_by_email/2" do
    test "every account state gets the same :ok, and only an unverified account is sent mail" do
      unverified = insert(:unverified_user)
      verified = insert(:user)
      unknown = "nobody-#{System.unique_integer([:positive])}@example.com"

      replies =
        for email <- [unverified.email, verified.email, unknown, nil] do
          Verification.resend_verification_email_by_email(email, ip: ClientIP.get(%Plug.Conn{}))
        end

      assert replies == [:ok, :ok, :ok, :ok]

      assert [job] = all_enqueued(worker: EmailWorker)
      assert job.args["user_id"] == unverified.id
    end

    test "a verified account's stored token is left alone" do
      verified = insert(:user)

      assert :ok =
               Verification.resend_verification_email_by_email(
                 verified.email,
                 ip: ClientIP.get(%Plug.Conn{})
               )

      assert Repo.get!(UserSchema, verified.id).verification_token ==
               verified.verification_token
    end

    test "an account at its per-user cap is answered :ok and sent nothing" do
      user = insert(:unverified_user)

      for _i <- 1..5 do
        RateLimiter.check_verification_rate_limit(user.id, "198.51.100.77")
      end

      assert :ok =
               Verification.resend_verification_email_by_email(
                 user.email,
                 ip: ClientIP.get(%Plug.Conn{})
               )

      assert [] = all_enqueued(worker: EmailWorker)
    end

    test "the address bucket is charged before the lookup, whatever the address" do
      conn = ClientIP.get(%Plug.Conn{remote_ip: {198, 51, 100, 78}})

      # Five resends for addresses with no account still use up the budget...
      for i <- 1..5 do
        assert :ok =
                 Verification.resend_verification_email_by_email(
                   "unknown-#{i}@example.com",
                   ip: conn
                 )
      end

      # ...so a real unverified account is refused from that address too.
      user = insert(:unverified_user)

      assert {:error, :rate_limited, message} =
               Verification.resend_verification_email_by_email(user.email, ip: conn)

      assert message =~ "verification emails"
      assert [] = all_enqueued(worker: EmailWorker)
    end

    test "a resend within the dedup window rotates the token and updates the queued job" do
      user = insert(:unverified_user)

      # Simulate signup: the first token is stored and its email is already queued.
      original_token = Token.generate()
      {:ok, _user} = UserTokenQueries.set_verification_token(user, original_token)

      assert {:ok, :scheduled} =
               EmailScheduler.schedule_email_verification(
                 user.id,
                 "https://example.com/verify",
                 Token.hash_token(original_token)
               )

      # The user hammers "resend" while that first email is still in the dedup window.
      # The token is rotated unconditionally; the scheduler replaces the queued job's
      # args with the new URL so job payload and DB token remain in lock-step.
      assert :ok =
               Verification.resend_verification_email_by_email(
                 user.email,
                 ip: ClientIP.get(%Plug.Conn{})
               )

      # The original token is now invalid — a fresh token was persisted.
      assert {:error, :invalid_token} = Verification.verify_user(original_token)

      # The single queued job now carries the rotated hash, matching the stored token,
      # so the worker's staleness guard will deliver (not discard) it — the new link
      # is genuinely deliverable end to end.
      updated = Repo.get!(UserSchema, user.id)
      assert [job] = all_enqueued(worker: EmailWorker)
      assert job.args["token_hash"] == updated.verification_token
    end

    test "an account over its own allowance is reported only to who may know" do
      user = insert(:unverified_user)
      for _i <- 1..5, do: RateLimiter.check(:verification_user, user.id)
      resend = &Verification.resend_verification_email_by_email(user.email, &1)

      assert :ok = resend.(ip: "192.0.2.61")
      assert {:error, :rate_limited, _message} = resend.(ip: "192.0.2.61", tell_outcome: true)
      assert [] = all_enqueued(worker: EmailWorker)
    end

    test "a requester told the outcome hears :ok when the email goes out" do
      user = insert(:unverified_user)

      assert :ok =
               Verification.resend_verification_email_by_email(user.email,
                 ip: "192.0.2.62",
                 tell_outcome: true
               )

      assert [_job] = all_enqueued(worker: EmailWorker)
    end

    test "a send that failed is reported only to who may know" do
      user = insert(:unverified_user)
      JobRefusal.refuse_inserts(JobRefusal.action("send_email_verification"))
      resend = &Verification.resend_verification_email_by_email(user.email, &1)

      capture_log(fn ->
        assert :ok = resend.(ip: "192.0.2.63")
        assert {:error, :not_sent} = resend.(ip: "192.0.2.63", tell_outcome: true)
      end)
    end

    test "an account verified since is reported only to who may know" do
      user = insert(:user, verified_at: DateTime.utc_now(:second))
      resend = &Verification.resend_verification_email_by_email(user.email, &1)

      assert :ok = resend.(ip: "192.0.2.64")
      assert {:error, :already_verified} = resend.(ip: "192.0.2.64", tell_outcome: true)
      assert [] = all_enqueued(worker: EmailWorker)
    end

    test "a resend with no email in flight rotates the token and sends a fresh link" do
      user = insert(:unverified_user)

      # An older, still-stored token with no queued email (its delivery never happened).
      stale_token = Token.generate()
      {:ok, _user} = UserTokenQueries.set_verification_token(user, stale_token)

      assert :ok =
               Verification.resend_verification_email_by_email(
                 user.email,
                 ip: ClientIP.get(%Plug.Conn{})
               )

      # A genuinely new email is sent, so the token is rotated; the stale token no
      # longer verifies and the fresh raw token lives only in the new email link.
      assert {:error, :invalid_token} = Verification.verify_user(stale_token)
    end
  end

  describe "token tamper resistance" do
    test "a single-bit-flipped token is rejected as :invalid_token, not matched to a neighbour" do
      user = insert(:unverified_user)
      token = Token.generate()
      {:ok, _result} = UserTokenQueries.set_verification_token(user, token)

      # Flip the last character of the base64url token.
      tampered = flip_last_char(token)
      refute tampered == token

      assert {:error, :invalid_token} = Verification.verify_user(tampered)

      # The real token still verifies the user — the tampered attempt must not
      # have consumed the legitimate token.
      assert {:ok, verified_user} = Verification.verify_user(token)
      assert verified_user.verified_at
    end
  end

  describe "verify_user/1 never logs the raw token" do
    test "an expired token's audit entry identifies the user, never the token" do
      user = insert(:unverified_user)
      token = Token.generate()
      {:ok, _result} = UserTokenQueries.set_verification_token(user, token)

      expired_time = DateTime.add(DateTime.utc_now(), -25 * 3600, :second)

      Repo.update_all(
        from(u in UserSchema, where: u.id == ^user.id),
        set: [verification_sent_at: expired_time]
      )

      LogCapture.with_capture([logger_level: :info], fn ->
        assert {:error, :token_expired} = Verification.verify_user(token)
      end)

      assert_receive {:captured_log, %{meta: %{event: "email_verification_failure"} = meta}}
      assert meta[:identifier_masked] == user.id
      refute inspect(meta) =~ token
    end

    # The caller reports the rejection, once; see the session controller.
    test "an invalid token is not logged here" do
      LogCapture.with_capture([logger_level: :info, scope: :test], fn ->
        assert {:error, :invalid_token} =
                 Verification.verify_user("unknown-token-value-not-in-the-database")
      end)

      assert LogCapture.drain() == []
    end
  end

  # --- Helpers for the tamper suite ---

  defp flip_last_char(token) do
    prefix_size = byte_size(token) - 1
    <<prefix::binary-size(^prefix_size), last::utf8>> = token
    flipped = if last == ?A, do: ?B, else: ?A
    <<prefix::binary, flipped::utf8>>
  end
end
