defmodule Tymeslot.Profiles.EmbedDomainsTest do
  use Tymeslot.DataCase, async: true
  @moduletag :profiles

  alias Tymeslot.Profiles
  alias Tymeslot.Repo
  import Tymeslot.Factory

  describe "update_allowed_embed_domains/2" do
    setup do
      user = insert(:user)
      profile = insert(:profile, user: user, allowed_embed_domains: [])
      {:ok, profile: profile}
    end

    test "successfully updates with valid domains", %{profile: profile} do
      domains = ["example.com", "test.org", "subdomain.example.com"]

      assert {:ok, updated_profile} = Profiles.update_allowed_embed_domains(profile, domains)
      assert length(updated_profile.allowed_embed_domains) == 3
      assert "example.com" in updated_profile.allowed_embed_domains
      assert "test.org" in updated_profile.allowed_embed_domains
      assert "subdomain.example.com" in updated_profile.allowed_embed_domains
    end

    test "accepts comma-separated string", %{profile: profile} do
      assert {:ok, updated_profile} =
               Profiles.update_allowed_embed_domains(profile, "example.com, test.org")

      assert length(updated_profile.allowed_embed_domains) == 2
      assert "example.com" in updated_profile.allowed_embed_domains
      assert "test.org" in updated_profile.allowed_embed_domains
    end

    test "normalizes domains to lowercase", %{profile: profile} do
      assert {:ok, updated_profile} =
               Profiles.update_allowed_embed_domains(profile, ["EXAMPLE.COM", "Test.ORG"])

      assert "example.com" in updated_profile.allowed_embed_domains
      assert "test.org" in updated_profile.allowed_embed_domains
    end

    test "trims whitespace from domains", %{profile: profile} do
      assert {:ok, updated_profile} =
               Profiles.update_allowed_embed_domains(profile, [" example.com ", "  test.org  "])

      assert "example.com" in updated_profile.allowed_embed_domains
      assert "test.org" in updated_profile.allowed_embed_domains
    end

    test "removes duplicate domains", %{profile: profile} do
      assert {:ok, updated_profile} =
               Profiles.update_allowed_embed_domains(profile, [
                 "example.com",
                 "example.com",
                 "test.org"
               ])

      assert length(updated_profile.allowed_embed_domains) == 2
    end

    test "an empty list disables embedding, the same as an empty string", %{profile: profile} do
      {:ok, profile} =
        Profiles.update_allowed_embed_domains(profile, ["example.com", "test.org"])

      assert {:ok, updated_profile} = Profiles.update_allowed_embed_domains(profile, [])
      assert updated_profile.allowed_embed_domains == ["none"]

      assert {:ok, from_string} = Profiles.update_allowed_embed_domains(profile, "")
      assert from_string.allowed_embed_domains == ["none"]
    end

    test "a list holding only blanks disables embedding", %{profile: profile} do
      assert {:ok, updated_profile} = Profiles.update_allowed_embed_domains(profile, ["", ""])
      assert updated_profile.allowed_embed_domains == ["none"]
    end

    test "strips protocols and extracts the host", %{profile: profile} do
      assert {:ok, updated_profile} =
               Profiles.update_allowed_embed_domains(profile, ["https://example.com"])

      assert "example.com" in updated_profile.allowed_embed_domains
    end

    # Duplicates are judged on the host validation extracts, so a URL and
    # its bare host are one domain.
    test "stores a URL and its bare host once", %{profile: profile} do
      assert {:ok, updated} =
               Profiles.update_allowed_embed_domains(profile, "https://a.com, a.com")

      assert updated.allowed_embed_domains == ["a.com"]
    end

    test "adding the URL form of a stored domain keeps one copy", %{profile: profile} do
      {:ok, stored} = Profiles.update_allowed_embed_domains(profile, ["example.com"])

      assert {:ok, updated} =
               Profiles.update_allowed_embed_domains(
                 stored,
                 stored.allowed_embed_domains ++ ["https://example.com"]
               )

      assert updated.allowed_embed_domains == ["example.com"]
    end

    test "rejects domains with paths", %{profile: profile} do
      assert {:error, changeset} =
               Profiles.update_allowed_embed_domains(profile, ["example.com/path"])

      assert {"Invalid domain format (e.g. example.com)", _opts} =
               changeset.errors[:allowed_embed_domains]
    end

    test "rejects domains with ports", %{profile: profile} do
      assert {:error, changeset} =
               Profiles.update_allowed_embed_domains(profile, ["example.com:8080"])

      assert {"Invalid domain format (e.g. example.com)", _opts} =
               changeset.errors[:allowed_embed_domains]
    end

    test "accepts wildcard subdomain patterns", %{profile: profile} do
      assert {:ok, updated_profile} =
               Profiles.update_allowed_embed_domains(profile, ["*.example.com"])

      assert "*.example.com" in updated_profile.allowed_embed_domains
    end

    test "rejects invalid wildcard patterns", %{profile: profile} do
      assert {:error, changeset} =
               Profiles.update_allowed_embed_domains(profile, ["*.com"])

      assert {"Invalid domain format (e.g. *.example.com)", _opts} =
               changeset.errors[:allowed_embed_domains]
    end

    test "rejects domains with @ symbol", %{profile: profile} do
      assert {:error, changeset} =
               Profiles.update_allowed_embed_domains(profile, ["user@example.com"])

      assert {"Invalid domain format (e.g. example.com)", _opts} =
               changeset.errors[:allowed_embed_domains]
    end

    test "rejects domains exceeding 255 characters", %{profile: profile} do
      long_domain = String.duplicate("a", 256) <> ".com"

      assert {:error, changeset} = Profiles.update_allowed_embed_domains(profile, [long_domain])
      assert elem(changeset.errors[:allowed_embed_domains], 0) =~ "exceed maximum length"
    end

    test "rejects more than 20 domains", %{profile: profile} do
      domains = for i <- 1..21, do: "example#{i}.com"

      assert {:error, changeset} = Profiles.update_allowed_embed_domains(profile, domains)
      assert elem(changeset.errors[:allowed_embed_domains], 0) =~ "cannot have more than 20"
    end

    test "accepts exactly 20 domains", %{profile: profile} do
      domains = for i <- 1..20, do: "example#{i}.com"

      assert {:ok, updated_profile} = Profiles.update_allowed_embed_domains(profile, domains)
      assert length(updated_profile.allowed_embed_domains) == 20
    end

    test "allows localhost for development", %{profile: profile} do
      assert {:ok, updated_profile} =
               Profiles.update_allowed_embed_domains(profile, ["localhost"])

      assert "localhost" in updated_profile.allowed_embed_domains
    end

    test "strips emoji and unicode from domains", %{profile: profile} do
      # Emoji should be stripped by sanitizer, resulting in invalid domain
      assert {:error, changeset} =
               Profiles.update_allowed_embed_domains(profile, ["example😀.com"])

      assert {"Invalid domain format (e.g. example.com)", _opts} =
               changeset.errors[:allowed_embed_domains]
    end

    test "handles domains with hyphens", %{profile: profile} do
      assert {:ok, updated_profile} =
               Profiles.update_allowed_embed_domains(profile, ["my-domain.com", "test-site.org"])

      assert "my-domain.com" in updated_profile.allowed_embed_domains
      assert "test-site.org" in updated_profile.allowed_embed_domains
    end

    test "handles multi-level subdomains", %{profile: profile} do
      assert {:ok, updated_profile} =
               Profiles.update_allowed_embed_domains(profile, [
                 "a.b.c.example.com",
                 "sub1.sub2.test.org"
               ])

      assert "a.b.c.example.com" in updated_profile.allowed_embed_domains
      assert "sub1.sub2.test.org" in updated_profile.allowed_embed_domains
    end

    test "rejects single-label domains (except localhost)", %{profile: profile} do
      assert {:error, changeset} = Profiles.update_allowed_embed_domains(profile, ["example"])

      assert {"Invalid domain format (e.g. example.com)", _opts} =
               changeset.errors[:allowed_embed_domains]
    end

    test "rejects domains starting with hyphen", %{profile: profile} do
      assert {:error, changeset} =
               Profiles.update_allowed_embed_domains(profile, ["-example.com"])

      assert {"Invalid domain format (e.g. example.com)", _opts} =
               changeset.errors[:allowed_embed_domains]
    end

    test "rejects domains ending with hyphen", %{profile: profile} do
      assert {:error, changeset} =
               Profiles.update_allowed_embed_domains(profile, ["example-.com"])

      assert {"Invalid domain format (e.g. example.com)", _opts} =
               changeset.errors[:allowed_embed_domains]
    end

    test "filters out empty strings from list", %{profile: profile} do
      assert {:ok, updated_profile} =
               Profiles.update_allowed_embed_domains(profile, ["example.com", "", "test.org", ""])

      assert length(updated_profile.allowed_embed_domains) == 2
      assert "example.com" in updated_profile.allowed_embed_domains
      assert "test.org" in updated_profile.allowed_embed_domains
    end

    test "handles comma-separated string with extra whitespace", %{profile: profile} do
      assert {:ok, updated_profile} =
               Profiles.update_allowed_embed_domains(
                 profile,
                 "  example.com ,  test.org  , subdomain.example.com  "
               )

      assert length(updated_profile.allowed_embed_domains) == 3
      assert "example.com" in updated_profile.allowed_embed_domains
    end

    test "strips \"none\" sentinel from mixed list, keeps real domains", %{profile: profile} do
      # ["none", "example.com"] should persist as ["example.com"] — the sentinel
      # is filtered out by the normalization step in update_allowed_embed_domains/2.
      assert {:ok, updated_profile} =
               Profiles.update_allowed_embed_domains(profile, ["none", "example.com"])

      assert updated_profile.allowed_embed_domains == ["example.com"]
    end
  end

  describe "normalize/1" do
    alias Tymeslot.Profiles.EmbedDomains

    test "trims, lower-cases and deduplicates, returning a plain list" do
      assert EmbedDomains.normalize([" Example.COM ", "example.com", "test.org"]) ==
               ["example.com", "test.org"]

      assert EmbedDomains.normalize(" A.com , b.org ,a.com") == ["a.com", "b.org"]
    end

    test "empty, blank and none inputs become [\"none\"]" do
      assert EmbedDomains.normalize([]) == ["none"]
      assert EmbedDomains.normalize("") == ["none"]
      assert EmbedDomains.normalize(["", " "]) == ["none"]
      assert EmbedDomains.normalize("none") == ["none"]
    end

    test "does not validate" do
      assert EmbedDomains.normalize(["not a domain"]) == ["not a domain"]
    end
  end

  describe "add_embed_domains/2" do
    setup do
      user = insert(:user)
      profile = insert(:profile, user: user, allowed_embed_domains: ["existing.com"])
      {:ok, profile: profile}
    end

    test "stores comma-separated input after the existing sites", %{profile: profile} do
      assert {:ok, updated} = Profiles.add_embed_domains(profile, "new.com, other.org")

      assert updated.allowed_embed_domains == ["existing.com", "new.com", "other.org"]
      assert Repo.reload!(profile).allowed_embed_domains == updated.allowed_embed_domains
    end

    test "returns the profile with its user loaded, as the dashboard keeps it", %{
      profile: profile
    } do
      assert {:ok, updated} = Profiles.add_embed_domains(profile, "new.com")
      assert updated.user.id == profile.user_id
    end

    test "returns :empty_input for blank string", %{profile: profile} do
      assert {:error, :empty_input} = Profiles.add_embed_domains(profile, "  , , ")
    end

    test "returns :duplicates when input overlaps existing domains", %{profile: profile} do
      assert {:error, {:duplicates, ["existing.com"]}} =
               Profiles.add_embed_domains(profile, "existing.com, new.com")

      assert Repo.reload!(profile).allowed_embed_domains == ["existing.com"]
    end

    test "duplicate check is case-insensitive", %{profile: profile} do
      assert {:error, {:duplicates, ["existing.com"]}} =
               Profiles.add_embed_domains(profile, "EXISTING.COM")
    end

    test "returns the changeset for a site that is not one", %{profile: profile} do
      assert {:error, %Ecto.Changeset{}} =
               Profiles.add_embed_domains(profile, "example.com/path")

      assert Repo.reload!(profile).allowed_embed_domains == ["existing.com"]
    end

    test "deduplicates within the input itself", %{profile: profile} do
      assert {:ok, updated} = Profiles.add_embed_domains(profile, "new.com, NEW.COM, new.com")
      assert updated.allowed_embed_domains == ["existing.com", "new.com"]
    end

    test "starts the list when every site was blocked" do
      for blocked <- [["none"], []] do
        profile = insert(:profile, allowed_embed_domains: blocked)

        assert {:ok, updated} = Profiles.add_embed_domains(profile, "new.com")
        assert updated.allowed_embed_domains == ["new.com"]
      end
    end
  end

  describe "remove_embed_domain/2" do
    test "removes the one site" do
      profile = insert(:profile, allowed_embed_domains: ["a.com", "b.com"])

      assert {:ok, updated} = Profiles.remove_embed_domain(profile, "a.com")
      assert updated.allowed_embed_domains == ["b.com"]
    end

    test "disables embedding with the last one" do
      profile = insert(:profile, allowed_embed_domains: ["a.com"])

      assert {:ok, updated} = Profiles.remove_embed_domain(profile, "a.com")
      assert updated.allowed_embed_domains == ["none"]
    end

    test "changes nothing for a site already removed" do
      profile = insert(:profile, allowed_embed_domains: ["b.com"])

      assert {:ok, updated} = Profiles.remove_embed_domain(profile, "a.com")
      assert updated.allowed_embed_domains == ["b.com"]
    end

    # `::1` is dropped from any list saved again, so it can be all that is left.
    test "disables embedding when only a retired entry is left" do
      profile = insert(:profile, allowed_embed_domains: ["::1", "a.com"])

      assert {:ok, updated} = Profiles.remove_embed_domain(profile, "a.com")
      assert updated.allowed_embed_domains == ["none"]
    end
  end

  # Another tab holds the profile as it was when that tab was opened.
  describe "a profile read before the list changed" do
    setup do
      %{stale: insert(:profile, allowed_embed_domains: ["removed.com", "kept.com"])}
    end

    test "adding a site does not allow a removed one again", %{stale: stale} do
      {:ok, _updated} = Profiles.remove_embed_domain(stale, "removed.com")

      assert {:ok, updated} = Profiles.add_embed_domains(stale, "new.com")
      assert updated.allowed_embed_domains == ["kept.com", "new.com"]
    end

    test "adding a site after all were cleared allows only that one", %{stale: stale} do
      {:ok, _updated} = Profiles.update_allowed_embed_domains(stale, ["none"])

      assert {:ok, updated} = Profiles.add_embed_domains(stale, "new.com")
      assert updated.allowed_embed_domains == ["new.com"]
    end

    test "removing a site keeps one added since", %{stale: stale} do
      {:ok, _updated} = Profiles.add_embed_domains(stale, "new.com")

      assert {:ok, updated} = Profiles.remove_embed_domain(stale, "removed.com")
      assert updated.allowed_embed_domains == ["kept.com", "new.com"]
    end

    test "clearing the list clears it, whatever the copy says" do
      stale = insert(:profile, allowed_embed_domains: ["none"])
      {:ok, _updated} = Profiles.add_embed_domains(stale, "new.com")

      assert {:ok, updated} = Profiles.update_allowed_embed_domains(stale, ["none"])
      assert updated.allowed_embed_domains == ["none"]
    end
  end

  describe "embedding_enabled?/1" do
    test "is false for the default and for every way of blocking all sites" do
      assert insert(:profile).allowed_embed_domains == ["none"]
      refute Profiles.embedding_enabled?(insert(:profile))

      for domains <- [nil, [], ["none"]],
          do: refute(Profiles.embedding_enabled?(%{allowed_embed_domains: domains}))
    end

    test "is true once a site may embed the booking page" do
      profile = insert(:profile)
      {:ok, updated} = Profiles.update_allowed_embed_domains(profile, ["example.com"])

      assert Profiles.embedding_enabled?(updated)
    end
  end
end
