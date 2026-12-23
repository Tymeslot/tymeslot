defmodule Tymeslot.Security.PasswordTest do
  use ExUnit.Case, async: true

  @moduletag :auth
  @moduletag :security

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Security.Password

  @password "ValidPass123!"

  describe "hash_password/1" do
    test "hashes with Argon2id at 16 MiB and 4 passes unless configured otherwise" do
      without_scoped_config(:tymeslot, Password)

      assert String.starts_with?(
               Password.hash_password(@password),
               "$argon2id$v=19$m=16384,t=4,p=1$"
             )
    end
  end

  describe "verify_password/2" do
    test "accepts only the right password against an Argon2id hash" do
      hash = Password.hash_password(@password)

      assert Password.verify_password(@password, hash)
      refute Password.verify_password("WrongPass123!", hash)
    end

    test "accepts only the right password against a bcrypt hash" do
      hash = Bcrypt.hash_pwd_salt(@password)

      assert Password.verify_password(@password, hash)
      refute Password.verify_password("WrongPass123!", hash)
    end
  end

  describe "rehash/2" do
    test "replaces a bcrypt hash with an Argon2id one of the same password" do
      assert {:ok, "$argon2id$" <> _rest = new_hash} =
               Password.rehash(@password, Bcrypt.hash_pwd_salt(@password))

      assert Password.verify_password(@password, new_hash)
      refute Password.verify_password("WrongPass123!", new_hash)
    end

    test "leaves a hash made at today's costs alone" do
      assert Password.rehash(@password, Password.hash_password(@password)) == :current
    end

    test "replaces an Argon2id hash made at other costs" do
      hash = Password.hash_password(@password)
      with_scoped_config(:tymeslot, Password, m_cost: 4, t_cost: 1)

      assert {:ok, "$argon2id$v=19$m=16,t=1,p=1$" <> _rest} = Password.rehash(@password, hash)
    end

    # bcrypt accepts any ending past its 72nd byte, so the ending typed here
    # may be a slip that hashing the whole password would make compulsory.
    test "keeps a bcrypt hash whose password bcrypt did not read to the end" do
      read_in_full = "Aa1!" <> String.duplicate("a", 68)
      hash = Bcrypt.hash_pwd_salt(read_in_full <> "right")

      assert Password.verify_password(read_in_full <> "wrong", hash)
      assert Password.rehash(read_in_full <> "wrong", hash) == :current
      assert {:ok, _new_hash} = Password.rehash(read_in_full, hash)
    end
  end
end
