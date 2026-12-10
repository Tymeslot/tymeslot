/**
 * LiveSocket takes one onBeforeElUpdated; the bundle installs a runner over a
 * list so a new DOM-patch callback never replaces an existing one.
 */
import { describe, expect, test } from 'vitest';
import { runEachBeforeElUpdated } from '../dom_patch_callbacks';
import { preserveSmtpCredentialValue } from '../smtp_credential_input';

/** Build the server's empty credential input, as the SMTP form renders it. */
function credentialInput() {
  const el = document.createElement('input');
  el.id = 'smtp-password-1';
  el.name = 'smtp[password]';
  el.type = 'password';
  el.setAttribute('data-smtp-credential', '');
  el.setAttribute('value', '');
  return el;
}

describe('runEachBeforeElUpdated', () => {
  test('a second onBeforeElUpdated callback runs alongside the credential guard', () => {
    const current = credentialInput();
    current.value = 'unsaved-password';
    const incoming = credentialInput();
    const seen = [];
    const onBeforeElUpdated = runEachBeforeElUpdated([
      preserveSmtpCredentialValue,
      (fromEl, toEl) => seen.push([fromEl, toEl])
    ]);

    onBeforeElUpdated(current, incoming);

    expect(incoming.value).toBe('unsaved-password');
    expect(seen).toEqual([[current, incoming]]);
  });
});
