defmodule Tymeslot.Auth.DisposableEmailTest do
  use ExUnit.Case, async: true

  @moduletag :auth

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 3]

  alias Mix.Tasks.Tymeslot.SyncDisposableDomains
  alias Tymeslot.Auth.DisposableEmail

  # Where real people keep a permanent address. One of these turning up in the
  # list after a sync is an upstream mistake: add it to allowlist.txt.
  @providers ~w(
    gmail.com googlemail.com outlook.com hotmail.com live.com msn.com
    yahoo.com ymail.com aol.com icloud.com me.com mac.com
    proton.me protonmail.com pm.me tuta.com tutanota.com fastmail.com hey.com
    zoho.com mailbox.org posteo.de runbox.com mailfence.com startmail.com
    kolabnow.com riseup.net disroot.org mail.com
    gmx.de gmx.net gmx.com web.de t-online.de freenet.de bluewin.ch
    orange.fr free.fr laposte.net libero.it virgilio.it telenet.be ziggo.nl
    wp.pl o2.pl onet.pl interia.pl op.pl vp.pl gazeta.pl poczta.fm
    seznam.cz centrum.cz email.cz post.cz azet.sk
    ukr.net yandex.ru mail.ru rambler.ru qq.com 163.com naver.com
    ua.fm email.ua broadpark.no frisurf.no getmail.no zahav.net.il hanafos.com
    sify.com
  )

  @privacy_relays ~w(
    duck.com mozmail.com privaterelay.appleid.com passmail.net passinbox.com
    simplelogin.com simplelogin.co simplelogin.io slmail.me aleeas.com
    addy.io anonaddy.com anonaddy.me addymail.com
    opayq.com e4ward.com 33mail.com
  )

  # Suffixes unrelated people register their own names under.
  @shared_suffixes ~w(pp.ua msk.ru ddns.net hopto.org com.pl co.uk)

  describe "disposable?/1" do
    test "is true at a listed domain, in any case" do
      assert DisposableEmail.disposable?("someone@mailinator.com")
      assert DisposableEmail.disposable?("Someone@Mailinator.COM")
    end

    test "is true at any subdomain of a listed domain" do
      assert DisposableEmail.disposable?("someone@mx.mailinator.com")
      assert DisposableEmail.disposable?("someone@a.b.mailinator.com")
    end

    test "is true at a listed domain spelt with full-width letters" do
      assert DisposableEmail.disposable?("someone@ｍailinator.com")
      assert DisposableEmail.disposable?("someone@mx.ＭＡＩＬＩＮＡＴＯＲ.com")
    end

    test "is false at an internationalised domain that is not listed or has no ASCII form" do
      refute DisposableEmail.disposable?("jürgen@müller.de")
      refute DisposableEmail.disposable?("someone@\u{301}mailinator.com")
    end

    test "is false at a domain that only ends in the same letters" do
      refute DisposableEmail.disposable?("someone@ordinarymailinator.com")
    end

    test "is false at every common provider and privacy relay" do
      assert Enum.filter(@providers ++ @privacy_relays, &DisposableEmail.disposable?("a@" <> &1)) ==
               []
    end

    test "is false at a person's own name under a shared suffix" do
      assert Enum.filter(@shared_suffixes, &DisposableEmail.disposable?("me@my-own-name." <> &1)) ==
               []
    end

    test "is false everywhere once the instance turns the check off" do
      with_scoped_config(:tymeslot, :block_disposable_emails, false)

      refute DisposableEmail.disposable?("someone@mailinator.com")
    end
  end

  describe "the domains mix tymeslot.sync_disposable_domains ships" do
    test "leave out public suffixes and allowlisted domains, but not names below a suffix" do
      listed = ["throwaway.example", "pp.ua", "spam.pp.ua", "wrongly-listed.example"]

      assert SyncDisposableDomains.select(listed, ["ua", "pp.ua"], ["wrongly-listed.example"]) ==
               ["spam.pp.ua", "throwaway.example"]
    end
  end
end
