defmodule Tymeslot.Security.EncryptionTest do
  use ExUnit.Case, async: true
  @moduletag :security

  alias Tymeslot.Security.Encryption
  alias Tymeslot.Security.Encryption.Keyring
  alias Tymeslot.Test.LegacyCiphertext

  describe "encrypt/1 and decrypt/1" do
    test "encrypts and decrypts a string successfully" do
      plaintext = "sensitive_password"

      encrypted = Encryption.encrypt(plaintext)
      # 1 version byte + 12-byte nonce + 16-byte GCM tag + ciphertext
      assert byte_size(encrypted) == byte_size(plaintext) + 29
      assert encrypted != plaintext

      decrypted = Encryption.decrypt(encrypted)
      assert decrypted == plaintext
    end

    test "handles nil values for encrypt" do
      assert Encryption.encrypt(nil) == nil
    end

    test "handles nil values for decrypt" do
      assert Encryption.decrypt(nil) == nil
    end

    test "encrypts different values to different ciphertexts" do
      plaintext1 = "password123"
      plaintext2 = "password123"

      encrypted1 = Encryption.encrypt(plaintext1)
      encrypted2 = Encryption.encrypt(plaintext2)

      # Same plaintext should produce different ciphertexts due to random nonce
      assert encrypted1 != encrypted2

      # But both should decrypt to the same value
      assert Encryption.decrypt(encrypted1) == plaintext1
      assert Encryption.decrypt(encrypted2) == plaintext2
    end

    test "envelope overhead is a constant 29 bytes at every plaintext length" do
      # GCM is a stream mode, so the envelope never pads: whatever the input
      # length, the overhead is exactly the version byte, nonce and tag.
      for plaintext <- ["", "t", "test", String.duplicate("a", 4096)] do
        encrypted = Encryption.encrypt(plaintext)

        assert byte_size(encrypted) - byte_size(plaintext) == 29,
               "unexpected overhead for a #{byte_size(plaintext)}-byte plaintext"
      end
    end

    test "decrypts to correct value regardless of plaintext length" do
      short_text = "ab"
      medium_text = "this is a medium length password"
      long_text = String.duplicate("a", 1000)

      assert short_text == Encryption.decrypt(Encryption.encrypt(short_text))
      assert medium_text == Encryption.decrypt(Encryption.encrypt(medium_text))
      assert long_text == Encryption.decrypt(Encryption.encrypt(long_text))
    end

    test "handles Unicode characters correctly" do
      plaintext = "пароль密码🔐"

      encrypted = Encryption.encrypt(plaintext)
      decrypted = Encryption.decrypt(encrypted)

      assert decrypted == plaintext
    end

    test "returns nil for corrupted ciphertext" do
      plaintext = "password"
      encrypted = Encryption.encrypt(plaintext)

      # Corrupt the ciphertext by flipping a bit
      <<first::binary-size(10), _remainder::binary>> = encrypted
      corrupted = first <> "corrupted"

      assert Encryption.decrypt(corrupted) == nil
    end

    test "returns nil for ciphertext that is too short" do
      short_binary = "short"

      assert Encryption.decrypt(short_binary) == nil
    end

    test "round-trips an empty string without losing it" do
      encrypted = Encryption.encrypt("")
      assert Encryption.decrypt(encrypted) == ""
    end

    test "handles long strings encryption" do
      plaintext = String.duplicate("Long password with many characters ", 100)

      encrypted = Encryption.encrypt(plaintext)
      decrypted = Encryption.decrypt(encrypted)

      assert decrypted == plaintext
    end
  end

  describe "encryption security properties" do
    test "lays the envelope out as version <> nonce(12) <> tag(16) <> ciphertext" do
      plaintext = "test_password"

      assert <<version, nonce::binary-12, tag::binary-16, ciphertext::binary>> =
               Encryption.encrypt(plaintext)

      assert version == Encryption.current_version()
      # GCM ciphertext is the same length as the plaintext; the nonce and tag
      # are the only overhead, and neither may be a run of zero bytes.
      assert byte_size(ciphertext) == byte_size(plaintext)
      refute nonce == <<0::96>>
      refute tag == <<0::128>>
    end

    test "different nonces for each encryption" do
      plaintext = "same_password"

      encrypted1 = Encryption.encrypt(plaintext)
      encrypted2 = Encryption.encrypt(plaintext)

      # Extract nonces (first 12 bytes)
      <<nonce1::binary-12, _rest1::binary>> = encrypted1
      <<nonce2::binary-12, _rest2::binary>> = encrypted2

      # Nonces should be different
      assert nonce1 != nonce2
    end
  end

  describe "versioned keyring" do
    test "stamps the current version byte on new writes" do
      <<version, _rest::binary>> = Encryption.encrypt("token")

      assert version == Encryption.current_version()
      assert Encryption.current_version() == 1
    end

    test "current?/1 is true for fresh writes and false for legacy values" do
      assert Encryption.current?(Encryption.encrypt("token"))
      refute Encryption.current?(LegacyCiphertext.encrypt("token"))
      refute Encryption.current?("not ciphertext")
    end

    test "decrypts a legacy v0 value and re-encrypts it to the current version" do
      legacy = LegacyCiphertext.encrypt("secret-token")

      # Legacy values carry no version prefix and open under the fallback key.
      assert Encryption.decrypt(legacy) == "secret-token"
      assert Encryption.decrypt_with_status(legacy) == {:ok, "secret-token"}
      refute Encryption.current?(legacy)

      reencrypted = Encryption.encrypt(Encryption.decrypt(legacy))

      assert Encryption.current?(reencrypted)
      assert Encryption.decrypt(reencrypted) == "secret-token"
    end

    test "detects tampering of a current-version value" do
      <<version, nonce::binary-12, _tag::binary-16, ciphertext::binary>> =
        Encryption.encrypt("password")

      tampered =
        <<version, nonce::binary, :crypto.strong_rand_bytes(16)::binary, ciphertext::binary>>

      assert Encryption.decrypt_with_status(tampered) == {:error, :requires_reencryption}
      assert_raise RuntimeError, fn -> Encryption.decrypt(tampered) end
    end

    test "a legacy value whose leading byte collides with the current version still decrypts" do
      current = Encryption.current_version()

      # Legacy blobs begin with a random nonce byte, so ~1/256 start with the
      # current version id. Trial decryption must still route those to the legacy
      # key rather than mistaking them for current-version ciphertext.
      collision =
        Stream.repeatedly(fn -> LegacyCiphertext.encrypt("collide") end)
        |> Stream.take(50_000)
        |> Enum.find(fn <<byte, _rest::binary>> -> byte == current end)

      assert is_binary(collision), "expected at least one leading-byte collision in the sample"
      assert Encryption.decrypt(collision) == "collide"
      refute Encryption.current?(collision)
    end
  end

  describe "context binding" do
    test "a context value decrypts only under the same context" do
      ciphertext = Encryption.encrypt("smtp-secret", "user_sending_identities:password:1")

      assert Encryption.decrypt_with_status(ciphertext, "user_sending_identities:password:1") ==
               {:ok, "smtp-secret"}

      assert Encryption.current?(ciphertext, "user_sending_identities:password:1")
      assert Encryption.key_version(ciphertext, "user_sending_identities:password:1") == {:ok, 1}
    end

    test "context decryption fails for a different context" do
      ciphertext = Encryption.encrypt("smtp-secret", "user_sending_identities:password:1")

      for other <- ["user_sending_identities:password:2", "user_sending_identities:username:1"] do
        assert Encryption.decrypt_with_status(ciphertext, other) ==
                 {:error, :requires_reencryption}

        refute Encryption.current?(ciphertext, other)
      end

      assert Encryption.decrypt_with_status(ciphertext) == {:error, :requires_reencryption}
    end

    test "an unbound value does not open under a context" do
      ciphertext = Encryption.encrypt("token")

      assert Encryption.decrypt_with_status(ciphertext, "user_sending_identities:password:1") ==
               {:error, :requires_reencryption}
    end

    test "arity-1 values still decrypt" do
      # Built by hand with the associated data every stored credential was
      # written with, so a change to the unbound AAD fails here.
      key = Map.fetch!(Keyring.build!().keys, 1)
      nonce = :crypto.strong_rand_bytes(12)

      {ciphertext, tag} =
        :crypto.crypto_one_time_aead(
          :aes_256_gcm,
          key,
          nonce,
          "stored-token",
          "Tymeslot.Encryption",
          true
        )

      stored = <<1>> <> nonce <> tag <> ciphertext

      assert Encryption.decrypt_with_status(stored) == {:ok, "stored-token"}
      assert Encryption.decrypt(stored) == "stored-token"
      assert Encryption.decrypt_with_status(LegacyCiphertext.encrypt("legacy")) == {:ok, "legacy"}
    end
  end
end
