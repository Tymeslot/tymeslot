/**
 * Every hook name a template puts in `phx-hook` is registered by a page
 * bundle: LiveView ignores an unknown name with only a console error, and the
 * control it drives does nothing.
 *
 * The route bundles are run for real against a stand-in socket. The core
 * bundle starts LiveView itself, so its hooks are read from its source.
 */
import { readFileSync, readdirSync } from 'node:fs';
import { resolve } from 'node:path';
import { beforeAll, describe, expect, test } from 'vitest';

const core = readFileSync(resolve(__dirname, '../bundles/core.js'), 'utf8');

const coreHooks = () => {
  const body = core.match(/const CoreHooks = \{([\s\S]*?)\n\}/)[1].replace(/\/\/.*$/gm, '');
  return [...body.matchAll(/^\s*(\w+)\s*[,:]?/gm)].map(([, name]) => name);
};

// The names in `phx-hook="Name"`, `"phx-hook" => "Name"` and `phx-hook={... "Name"}`.
const templateHooks = () => {
  const lib = resolve(__dirname, '../../../lib');
  const names = readdirSync(lib, { recursive: true })
    .filter((path) => /\.(ex|heex)$/.test(path))
    .flatMap((path) => {
      const source = readFileSync(resolve(lib, path), 'utf8');
      return [...source.matchAll(/phx-hook"?(?:=|\s*=>\s*)(?:\{[^}"]*)?"(\w+)"/g)];
    })
    .map(([, name]) => name);
  return [...new Set(names)].sort();
};

const registeredBy = async (load) => {
  window.CoreHooks = {};
  window.liveSocket = { hooks: {}, isConnected: () => true };
  await load();
  return window.liveSocket.hooks;
};

describe('page bundles', () => {
  let bundles;

  beforeAll(async () => {
    bundles = {
      auth: await registeredBy(() => import('../bundles/auth')),
      dashboard: await registeredBy(() => import('../bundles/dashboard')),
      public: await registeredBy(() => import('../bundles/public'))
    };
  });

  test('register every hook the templates use', () => {
    const registered = new Set([
      ...coreHooks(),
      ...Object.values(bundles).flatMap((hooks) => Object.keys(hooks))
    ]);
    const used = templateHooks();

    expect(used).toEqual(expect.arrayContaining(['AutoFocus', 'CalendarCanvas', 'QuillVideo', 'ServerUrlField']));
    expect(used.filter((name) => !registered.has(name))).toEqual([]);
  });

  test('register real hooks, not missing exports', () => {
    for (const [bundle, hooks] of Object.entries(bundles)) {
      for (const [name, hook] of Object.entries(hooks)) {
        expect(typeof hook?.mounted, `${bundle}: ${name}`).toBe('function');
      }
    }
  });

  test('the video hooks are on the pages that render a video', () => {
    expect(bundles.auth).toHaveProperty('AuthVideo');
    expect(bundles.auth).toHaveProperty('BackgroundMotionToggle');
    expect(bundles.public).toHaveProperty('QuillVideo');
    expect(bundles.public).toHaveProperty('RhythmVideo');
    expect(bundles.public).toHaveProperty('BackgroundMotionToggle');
  });
});
