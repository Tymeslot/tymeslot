defmodule Tymeslot.Captcha.AltchaTest do
  use Tymeslot.DataCase, async: false

  @moduletag :security
  @moduletag sync: :app_env

  import Tymeslot.Test.AltchaHelpers

  alias Altcha.V2
  alias Tymeslot.AppSettings
  alias Tymeslot.Captcha.Altcha
  alias Tymeslot.Captcha.Altcha.Verifications
  alias Tymeslot.Captcha.SpentChallengeSchema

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

    # One challenge must not buy a second Argon2id derivation, so a wrong
    # solution spends it: neither the same payload nor the right solution is
    # checked afterwards.
    test "a wrong solution is invalid and spends the challenge" do
      solved = solved_payload()
      wrong = with_derived_key(solved, String.duplicate("0", 64))

      assert {:error, :invalid} = Altcha.verify(wrong)
      assert {:error, :replayed} = Altcha.verify(wrong)
      assert {:error, :replayed} = Altcha.verify(solved)
    end

    test "a claimed key without the required prefix is refused before the challenge is spent" do
      solved = solved_payload()

      assert {:error, :invalid} =
               Altcha.verify(with_derived_key(solved, String.duplicate("f", 64)))

      assert Repo.aggregate(SpentChallengeSchema, :count) == 0
      assert :ok = Altcha.verify(solved)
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

    test "the helper's own challenge, at the issued memory cost and lanes, verifies" do
      assert :ok = Altcha.verify(payload_with([]))
    end

    # Verifying derives at the challenge's memory cost, so only the one the
    # server issues is accepted, whatever else was signed and solved.
    test "a validly signed, solved challenge at another memory cost or lane count is invalid" do
      assert {:error, :invalid} = Altcha.verify(payload_with(memory_cost: 16))

      # Two lanes need at least 16 KiB.
      with_memory_cost(16, fn ->
        assert {:error, :invalid} = Altcha.verify(payload_with(parallelism: 2))
      end)

      assert Repo.aggregate(SpentChallengeSchema, :count) == 0
    end

    test "a challenge whose signed memory cost no longer matches the configured one is invalid" do
      payload = solved_payload()

      with_memory_cost(16, fn ->
        assert {:error, :invalid} = Altcha.verify(payload)
      end)

      assert Repo.aggregate(SpentChallengeSchema, :count) == 0
    end

    test "with every verification slot taken, a payload is busy and stays unspent" do
      payload = solved_payload()
      blockers = take_every_verification_slot()

      assert {:error, :busy} = Altcha.verify(payload)
      assert Repo.aggregate(SpentChallengeSchema, :count) == 0

      release_verification_slots(blockers)
      assert :ok = Altcha.verify(payload)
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

  describe "derive_key/3" do
    # The vendored widget worker (assets/vendor/altcha/argon2id-worker.js),
    # run on this challenge, stops at counter 38 with this key: the server must
    # reject every counter before it and derive the same key at it, or no
    # visitor's solution would verify.
    test "solves a challenge exactly as the widget's worker does" do
      parameters = %V2.ChallengeParameters{
        algorithm: "ARGON2ID",
        nonce: "000102030405060708090a0b0c0d0e0f",
        salt: "f0e0d0c0b0a090807060504030201000",
        cost: 2,
        memory_cost: 64,
        parallelism: 1,
        key_length: 32,
        key_prefix: "0"
      }

      # A test vector from the worker, not a credential.
      widget_output = "0e5596f6e0f150846da7b293424b0f4080aceef3b77e3fae55918a3da82da659"

      assert %V2.Solution{counter: 38, derived_key: ^widget_output} =
               V2.solve_challenge(%V2.SolveChallengeOptions{
                 challenge: %V2.Challenge{parameters: parameters},
                 derive_key_fn: &Altcha.derive_key/3
               })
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

    test "issues Argon2id challenges at the configured memory cost, one lane, one hex digit" do
      parameters = Altcha.create_challenge().parameters

      assert parameters.algorithm == "ARGON2ID"
      assert parameters.memory_cost == 8
      assert parameters.parallelism == 1
      assert parameters.key_prefix == "0"

      with_memory_cost(65_536, fn ->
        assert Altcha.create_challenge().parameters.memory_cost == 65_536
      end)
    end

    test "a memory cost that is not a power of two of at least 8 KiB raises" do
      for bad <- [12_000, 4, 0, "16384"] do
        with_memory_cost(bad, fn ->
          assert_raise ArgumentError, ~r/memory_cost/, fn -> Altcha.create_challenge() end
        end)
      end
    end

    test "a verification slot count that is not a positive integer raises" do
      for bad <- [0, -1, 2.0, "12", :infinity] do
        with_altcha_setting(:max_concurrent_verifications, bad, fn ->
          assert_raise ArgumentError, ~r/max_concurrent_verifications/, fn ->
            Altcha.max_concurrent_verifications()
          end
        end)
      end
    end

    # The supervisor starts with the application, so a bad setting stops the
    # node at boot instead of failing every challenge once it serves.
    test "the verification supervisor refuses to start on a bad memory cost or slot count" do
      with_memory_cost(12_000, fn ->
        assert_raise ArgumentError, ~r/memory_cost/, fn -> Verifications.child_spec([]) end
      end)

      with_altcha_setting(:max_concurrent_verifications, 0, fn ->
        assert_raise ArgumentError, ~r/max_concurrent_verifications/, fn ->
          Verifications.child_spec([])
        end
      end)

      assert %{start: {Task.Supervisor, :start_link, [opts]}} = Verifications.child_spec([])
      assert opts[:max_children] == 64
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
             {1, 2, 3}
  end

  test "cost/1 reads an atom preset like its string, and prices anything else as standard" do
    original = Application.get_env(:tymeslot, Altcha)
    on_exit(fn -> Application.put_env(:tymeslot, Altcha, original) end)
    Application.delete_env(:tymeslot, Altcha)

    assert Altcha.cost(:high) == 3
    assert Altcha.cost("extreme") == 2
    assert Altcha.cost(nil) == 2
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

  defp with_derived_key(payload, key),
    do: rewrite(payload, &put_in(&1, ["solution", "derivedKey"], key))

  defp with_memory_cost(kib, fun), do: with_altcha_setting(:memory_cost, kib, fun)

  defp with_altcha_setting(key, value, fun) do
    original = Application.get_env(:tymeslot, Altcha)
    Application.put_env(:tymeslot, Altcha, Keyword.put(original, key, value))

    try do
      fun.()
    after
      Application.put_env(:tymeslot, Altcha, original)
    end
  end
end
