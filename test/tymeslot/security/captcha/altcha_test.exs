defmodule Tymeslot.Security.Captcha.AltchaTest do
  use Tymeslot.DataCase, async: false

  @moduletag :security
  @moduletag sync: :app_env

  import Tymeslot.Test.AltchaHelpers

  alias Altcha.V2
  alias Tymeslot.AppSettings
  alias Tymeslot.Security.Captcha.Altcha
  alias Tymeslot.Security.Captcha.SpentChallengeSchema

  describe "verify/1" do
    test "a freshly solved payload verifies once" do
      payload = solved_payload()

      assert :ok = Altcha.verify(payload)

      %V2.Payload{challenge: challenge} = V2.decode_payload(payload)
      assert [%{signature: signature}] = Repo.all(SpentChallengeSchema)
      assert signature == challenge.signature
    end

    test "the same payload a second time is a replay" do
      payload = solved_payload()

      assert :ok = Altcha.verify(payload)
      assert {:error, :replayed} = Altcha.verify(payload)
    end

    test "the hook's marker for a challenge it could not fetch is :unreachable" do
      assert {:error, :unreachable} = Altcha.verify("ALTCHA_CHALLENGE_UNREACHABLE")
    end

    test "the hook's marker for a page that is not a secure context is :insecure_context" do
      assert {:error, :insecure_context} = Altcha.verify("ALTCHA_INSECURE_CONTEXT")
    end

    test "a tampered signature is invalid and records nothing" do
      assert {:error, :invalid} = Altcha.verify(payload_with(tamper_signature: true))
      assert Repo.aggregate(SpentChallengeSchema, :count) == 0
    end

    test "an expired challenge is refused" do
      payload = payload_with(expires_at: System.os_time(:second) - 30)

      assert {:error, :expired} = Altcha.verify(payload)
      assert Repo.aggregate(SpentChallengeSchema, :count) == 0
    end

    test "a challenge without an expiry is refused" do
      assert {:error, :invalid} = Altcha.verify(payload_with(expires_at: nil))
      assert {:error, :invalid} = Altcha.verify(payload_with(expires_at: 0))
      assert Repo.aggregate(SpentChallengeSchema, :count) == 0
    end

    test "a challenge that expires far in the future is refused" do
      payload = payload_with(expires_at: System.os_time(:second) + 86_400)

      assert {:error, :invalid} = Altcha.verify(payload)
      assert Repo.aggregate(SpentChallengeSchema, :count) == 0
    end

    test "garbage and empty payloads" do
      assert {:error, :invalid} = Altcha.verify("%%%")
      assert {:error, :missing} = Altcha.verify(nil)
      assert {:error, :missing} = Altcha.verify("")
    end

    test "a payload over the size limit is refused for its size alone" do
      payload = rewrite(solved_payload(), &Map.put(&1, "padding", String.duplicate("a", 20_000)))

      assert byte_size(payload) > 10_000
      assert {:error, :invalid} = Altcha.verify(payload)
      assert Repo.aggregate(SpentChallengeSchema, :count) == 0
    end

    test "a validly signed challenge with the wrong solution is invalid" do
      assert {:error, :invalid} = Altcha.verify(payload_with(tamper_solution: true))
      assert Repo.aggregate(SpentChallengeSchema, :count) == 0
    end

    test "numbers that sign the same as integers but are floats are refused, not a crash" do
      for {path, value} <- [
            {["challenge", "parameters", "cost"], 1.0},
            {["challenge", "parameters", "keyLength"], 32.0},
            {["solution", "counter"], 5.0}
          ] do
        payload = rewrite(solved_payload(), &put_in(&1, path, value))

        assert {:error, :invalid} = Altcha.verify(payload)
      end

      assert Repo.aggregate(SpentChallengeSchema, :count) == 0
    end

    # A memory-hard parameter (Scrypt/Argon2id) would make the visitor's
    # browser allocate that much per worker; the server issues none, so a
    # signed challenge carrying one is not ours to accept.
    test "a validly signed challenge carrying a memory cost is invalid" do
      assert {:error, :invalid} = Altcha.verify(payload_with(memory_cost: 65_536))
      assert Repo.aggregate(SpentChallengeSchema, :count) == 0
    end

    test "well-formed JSON of the wrong shape is invalid, not a crash" do
      for json <- [
            ~s({}),
            ~s({"challenge": "x", "solution": "y"}),
            ~s({"challenge": {"parameters": "x", "signature": 1}, "solution": {}}),
            ~s({"challenge": {"parameters": {"expiresAt": "soon"}, "signature": "x"}, "solution": {"counter": "a"}})
          ] do
        assert {:error, :invalid} = Altcha.verify(Base.encode64(json))
      end
    end
  end

  describe "secure_origin?/1" do
    test "https, and http on a loopback host, give a secure context" do
      for url <- [
            "https://book.example.com",
            "http://localhost:4000",
            "http://app.localhost",
            "http://127.0.0.1",
            "http://[::1]:4000"
          ] do
        assert Altcha.secure_origin?(url), url
      end
    end

    test "http on any other host does not" do
      for url <- [
            "http://book.example.com",
            "http://192.168.1.20:4000",
            "http://localhost.example.com"
          ] do
        refute Altcha.secure_origin?(url), url
      end
    end
  end

  describe "create_challenge/0" do
    test "difficulty setting drives the challenge cost" do
      original = Application.get_env(:tymeslot, Altcha)
      on_exit(fn -> Application.put_env(:tymeslot, Altcha, original) end)

      Application.put_env(:tymeslot, Altcha,
        costs: %{"low" => 11, "standard" => 22, "high" => 33}
      )

      {:ok, _settings} = AppSettings.update(%{altcha_difficulty: "high"})
      assert Altcha.create_challenge().parameters.cost == 33

      {:ok, _settings} = AppSettings.update(%{altcha_difficulty: "low"})
      assert Altcha.create_challenge().parameters.cost == 11
    end

    # Solving costs the visitor's device CPU only: PBKDF2 has no memory
    # parameter, so the widget's memory use is its workers' own, which it
    # caps itself (at most four on a device reporting 4 GB or less, halved and
    # retried on an out-of-memory error).
    test "issues PBKDF2 challenges with no memory or parallelism cost" do
      parameters = Altcha.create_challenge().parameters

      assert parameters.algorithm == "PBKDF2/SHA-256"
      assert parameters.memory_cost == nil
      assert parameters.parallelism == nil
    end

    test "the challenge expires in the documented lifetime" do
      expires_at = Altcha.create_challenge().parameters.expires_at
      now = System.os_time(:second)

      assert expires_at in (now + Altcha.expires_in_seconds() - 5)..(now +
                                                                       Altcha.expires_in_seconds() +
                                                                       5)
    end
  end

  test "cost/1 falls back to the shipped presets" do
    original = Application.get_env(:tymeslot, Altcha)
    on_exit(fn -> Application.put_env(:tymeslot, Altcha, original) end)
    Application.delete_env(:tymeslot, Altcha)

    assert {Altcha.cost("low"), Altcha.cost("standard"), Altcha.cost("high")} ==
             {2_500, 5_000, 15_000}
  end

  test "cost/1 reads an atom preset like its string, and prices anything else as standard" do
    original = Application.get_env(:tymeslot, Altcha)
    on_exit(fn -> Application.put_env(:tymeslot, Altcha, original) end)
    Application.delete_env(:tymeslot, Altcha)

    assert Altcha.cost(:high) == 15_000
    assert Altcha.cost("extreme") == 5_000
    assert Altcha.cost(nil) == 5_000
  end

  describe "secret_key_base handling" do
    setup do
      original = Application.get_env(:tymeslot, TymeslotWeb.Endpoint)
      on_exit(fn -> Application.put_env(:tymeslot, TymeslotWeb.Endpoint, original) end)
      %{original: original}
    end

    test "a blank secret_key_base raises instead of signing with a weak key", %{original: o} do
      payload = solved_payload()
      Application.put_env(:tymeslot, TymeslotWeb.Endpoint, Keyword.put(o, :secret_key_base, ""))

      assert_raise ArgumentError, fn -> Altcha.create_challenge() end
      assert_raise ArgumentError, fn -> Altcha.verify(payload) end
    end

    test "a rotated secret_key_base invalidates outstanding challenges", %{original: o} do
      payload = solved_payload()
      rotated = String.duplicate("r", 64)

      Application.put_env(
        :tymeslot,
        TymeslotWeb.Endpoint,
        Keyword.put(o, :secret_key_base, rotated)
      )

      assert {:error, :invalid} = Altcha.verify(payload)
    end
  end
end
