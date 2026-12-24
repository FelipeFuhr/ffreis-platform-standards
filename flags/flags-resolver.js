const DEV_HOSTS = ["localhost", "127.0.0.1", "::1", "*.local", "*.ffreis.com", "*.cloudfront.net"];
(function (global, doc) {
  'use strict';

  // ---------------------------------------------------------------------
  // SYNCHRONOUS BOOT — read this before moving anything.
  //
  // Resolution runs at SCRIPT-PARSE TIME, at the bottom of this file, NOT
  // inside a DOMContentLoaded listener. That is load-bearing, not style:
  // sibling scripts register their own DOMContentLoaded listeners and read
  // flag values during their boot. A listener registered here fires in
  // registration order, so any override applied inside one lands AFTER those
  // readers have already used the un-overridden value — the override then has
  // no observable effect, and the failure is silent. The shape of that bug in
  // the wild: a page renders signed-out after a confirmed login, with zero
  // /api calls in the network panel.
  //
  // Only DOM MOUNTING (which needs document.body) may be deferred; it never
  // changes a resolved value.
  // ---------------------------------------------------------------------

  const KEY_PREFIX = 'dev.route.';
  const QUERY_PREFIX = 'flag.';

  function storageKey(flag) {
    return KEY_PREFIX + flag.category + '.' + flag.name;
  }

  function hostMatches(host, rule) {
    if (rule.charAt(0) === '*') { return host.slice(-(rule.length - 1)) === rule.slice(1); }
    return host === rule;
  }

  function isDevHost(host) {
    if (!host) { return true; }               // file:// — a local checkout
    return DEV_HOSTS.some(function (rule) { return hostMatches(host, rule); });
  }

  function lsGet(key) {
    try { return global.localStorage.getItem(key); } catch (e) { return null; }
  }

  function lsSet(key, value) {
    try {
      if (value === null) { global.localStorage.removeItem(key); }
      else { global.localStorage.setItem(key, value); }
    } catch (e) { /* private mode / disabled storage — defaults still apply */ }
  }

  function declaredDefault(flag) {
    // Route options and scalar values (including booleans) stringify the same
    // way, and every consumer wants a string: localStorage stores strings, and
    // the env projection writes strings.
    return String(flag.default);
  }

  function accepts(flag, value) {
    if (flag.effect === 'route') {
      return (flag.options || []).includes(value);
    }
    return value === 'true' || value === 'false';
  }

  // A query-string override is a one-shot convenience: ?flag.api.x=y. It is
  // persisted so a reload keeps it, and it is applied HERE, synchronously,
  // for exactly the reason in the banner above.
  function ingestQueryOverrides(flags, search) {
    if (!search || search.length < 2) { return; }
    for (const part of search.slice(1).split('&')) {
      const eq = part.indexOf('=');
      if (eq < 0) { continue; }
      const rawKey = decodeURIComponent(part.slice(0, eq).replaceAll('+', ' '));
      if (!rawKey.startsWith(QUERY_PREFIX)) { continue; }
      const target = rawKey.slice(QUERY_PREFIX.length);
      const rawValue = decodeURIComponent(part.slice(eq + 1).replaceAll('+', ' '));
      for (const flag of flags) {
        if (target !== flag.name && target !== flag.category + '.' + flag.name) { continue; }
        if (accepts(flag, rawValue)) { lsSet(storageKey(flag), rawValue); }
      }
    }
  }

  // The whole resolution rule, in one place: on a production host the stored
  // override is ignored outright, so a dial left set months ago in a dev
  // session can never re-route a real user (and can never bill real inference).
  function resolveOne(flag, devHost) {
    if (!devHost || flag.binding === 'compile') { return declaredDefault(flag); }
    const stored = lsGet(storageKey(flag));
    if (stored !== null && stored !== '' && accepts(flag, stored)) { return stored; }
    return declaredDefault(flag);
  }

  function buildApi(registry, devHost) {
    const flags = registry.flags || [];
    const byName = {};
    const values = {};
    for (const flag of flags) {
      byName[flag.name] = flag;
      values[flag.name] = resolveOne(flag, devHost);
    }
    return {
      project: registry.project,
      registry: registry,
      isDevHost: devHost,
      values: values,
      /** Active value of a flag, as a string. Empty string if undeclared. */
      get: function (name) {
        return Object.hasOwn(values, name) ? values[name] : '';
      },
      /** True iff a toggle/gate flag is on. */
      on: function (name) { return this.get(name) === 'true'; },
      /** The declared default, ignoring any override. */
      defaultOf: function (name) {
        return byName[name] ? declaredDefault(byName[name]) : '';
      },
      /** Ordered options (least-real -> most-real) of a route flag. */
      optionsOf: function (name) {
        return byName[name]?.options ? byName[name].options.slice() : [];
      },
      /** Persist a dev override. No-op on a production host. */
      set: function (name, value) {
        const flag = byName[name];
        if (!flag || !devHost || !accepts(flag, value)) { return false; }
        lsSet(storageKey(flag), value);
        values[name] = value;
        return true;
      },
      /** Drop a dev override and fall back to the declared default. */
      reset: function (name) {
        const flag = byName[name];
        if (!flag) { return false; }
        lsSet(storageKey(flag), null);
        values[name] = declaredDefault(flag);
        return true;
      },
      /** The env-var line a server needs to match the current dials. */
      envLine: function () {
        return flags.map(function (flag) {
          return flag.env + '=' + values[flag.name];
        }).join('\n');
      }
    };
  }

  // ---------------------------------------------------------------------
  // Registry-driven DOM gate. Any element carrying
  // data-flag-gate="<flag name>" is hidden while that gate flag is off. This
  // is generic on purpose: a template opts in with one attribute and no
  // JavaScript is written for it, which is the same "projection, not a
  // per-feature switch" rule the registry itself follows.
  // ---------------------------------------------------------------------
  function applyGates(api, root) {
    for (const node of (root || doc).querySelectorAll('[data-flag-gate]')) {
      node.hidden = !api.on(node.dataset.flagGate);
    }
  }

  // ---------------------------------------------------------------------
  // Toolbar. Built by iterating the registry — no flag is named here.
  // Styles are injected only on a dev host so a production page ships
  // neither the panel nor its CSS. rem units and flex only (frontend
  // contract); every node is built with createElement + textContent, never by
  // assigning an HTML string, so a strict frontend contract check passes and
  // no registry description can become markup.
  // ---------------------------------------------------------------------
  const STYLE = [
    '.mf-devbar{position:fixed;right:1rem;bottom:1rem;z-index:99999;display:flex;',
    'flex-direction:column;align-items:stretch;gap:.5rem;max-width:26rem;',
    'font:.8125rem/1.4 ui-monospace,SFMono-Regular,Menlo,monospace}',
    '.mf-devbar[data-collapsed="true"] .mf-devbar-body{display:none}',
    '.mf-devbar-toggle{display:inline-flex;align-items:center;justify-content:center;',
    'align-self:flex-end;gap:.4rem;padding:.4rem .7rem;border-radius:99rem;',
    'border:.0625rem solid #4f406d;background:#2d2738;color:#fff;cursor:pointer}',
    '.mf-devbar-body{display:flex;flex-direction:column;gap:.5rem;padding:.75rem;',
    'border-radius:.75rem;border:.0625rem solid #4f406d;background:#2d2738;color:#eae4f0;',
    'max-height:70vh;overflow:auto}',
    '.mf-devbar-row{display:flex;flex-direction:column;gap:.2rem}',
    '.mf-devbar-row label{display:flex;align-items:center;gap:.4rem;font-weight:700}',
    '.mf-devbar-row select,.mf-devbar-row input{font:inherit;padding:.25rem .4rem;',
    'border-radius:.4rem;border:.0625rem solid #6e5b91;background:#1f1b26;color:#eae4f0}',
    '.mf-devbar-note{color:#aaa1b3}',
    '.mf-devbar-tag{display:inline-flex;padding:0 .35rem;border-radius:99rem;',
    'background:#6e5b91;color:#fff;font-size:.6875rem}',
    '.mf-devbar-tag.cost{background:#9c4f60}',
    '.mf-devbar-foot{display:flex;flex-direction:column;gap:.25rem}',
    '.mf-devbar-foot textarea{font:inherit;min-height:4rem;border-radius:.4rem;',
    'border:.0625rem solid #6e5b91;background:#1f1b26;color:#eae4f0}'
  ].join('');

  function el(tag, cls, text) {
    const node = doc.createElement(tag);
    if (cls) { node.className = cls; }
    if (text !== undefined && text !== null) { node.textContent = String(text); }
    return node;
  }

  function mountToolbar(api) {
    if (doc.querySelector('.mf-devbar')) { return; }

    const style = doc.createElement('style');
    style.textContent = STYLE;
    doc.head.appendChild(style);

    const bar = el('aside', 'mf-devbar');
    bar.dataset.collapsed = lsGet('dev.toolbar.collapsed') === 'false' ? 'false' : 'true';
    bar.setAttribute('aria-label', 'Dev flag toolbar');

    const toggle = el('button', 'mf-devbar-toggle', 'flags (' + (api.registry.flags || []).length + ')');
    toggle.type = 'button';
    toggle.addEventListener('click', function () {
      const next = bar.dataset.collapsed === 'true' ? 'false' : 'true';
      bar.dataset.collapsed = next;
      lsSet('dev.toolbar.collapsed', next);
    });
    bar.appendChild(toggle);

    const body = el('div', 'mf-devbar-body');
    body.appendChild(el('strong', null, api.project + ' — declared variation'));

    const envBox = el('textarea');
    envBox.readOnly = true;

    function refreshEnv() { envBox.value = api.envLine(); }

    const flags = api.registry.flags || [];
    for (const flag of flags) {
      body.appendChild(renderRow(api, flag, refreshEnv));
    }

    const foot = el('div', 'mf-devbar-foot');
    foot.appendChild(el('span', 'mf-devbar-note', 'server env for the current dials:'));
    foot.appendChild(envBox);
    const reset = el('button', 'mf-devbar-toggle', 'reset all to declared defaults');
    reset.type = 'button';
    reset.addEventListener('click', function () {
      for (const flag of flags) { api.reset(flag.name); }
      global.location.reload();
    });
    foot.appendChild(reset);
    body.appendChild(foot);

    bar.appendChild(body);
    doc.body.appendChild(bar);
    refreshEnv();
  }

  function renderRow(api, flag, refreshEnv) {
    const row = el('div', 'mf-devbar-row');
    const label = el('label');
    label.appendChild(el('span', null, flag.env));
    label.appendChild(el('span', 'mf-devbar-tag', flag.kind + '/' + flag.category));
    if (flag.cost_guard) { label.appendChild(el('span', 'mf-devbar-tag cost', 'cost')); }
    row.appendChild(label);

    const live = flag.binding === 'runtime' && flag.scope !== 'env' && flag.scope !== 'global';
    let control;

    if (flag.effect === 'route') {
      control = doc.createElement('select');
      for (const option of flag.options || []) {
        const opt = doc.createElement('option');
        opt.value = option;
        opt.textContent = option + (option === api.defaultOf(flag.name) ? ' (default)' : '');
        control.appendChild(opt);
      }
      control.value = api.get(flag.name);
    } else {
      control = doc.createElement('input');
      control.type = 'checkbox';
      control.checked = api.on(flag.name);
    }

    control.disabled = !live;
    control.addEventListener('change', function () {
      const next = flag.effect === 'route' ? control.value : String(control.checked);
      if (flag.cost_guard && next !== api.defaultOf(flag.name)) {
        const ok = global.confirm(
          flag.env + ' = ' + next + ' can incur real cost (paid inference, live buckets).\n' +
          'The declared default ' + api.defaultOf(flag.name) + ' is the guarded one. Continue?'
        );
        if (!ok) {
          if (flag.effect === 'route') { control.value = api.get(flag.name); }
          else { control.checked = api.on(flag.name); }
          return;
        }
      }
      api.set(flag.name, next);
      applyGates(api);
      refreshEnv();
    });
    row.appendChild(control);

    let note = flag.description || '';
    if (!live) {
      note = '[' + (flag.binding === 'compile' ? 'compile-bound' : flag.scope + '-scoped') +
        ' — set ' + flag.env + ' where the service runs, then restart] ' + note;
    }
    row.appendChild(el('small', 'mf-devbar-note', note));
    return row;
  }

  // =====================================================================
  // BOOT — top level. Everything above is a declaration; the four lines
  // below are what actually runs, at parse time, before any sibling
  // script's own top-level code and before any DOMContentLoaded listener
  // anywhere in the page has been invoked.
  // =====================================================================
  const currentScript = doc.currentScript;
  if (currentScript && (currentScript.defer || currentScript.async)) {
    // A deferred/async load re-introduces exactly the bug the banner
    // describes, so say so loudly instead of resolving wrong values quietly.
    global.console.error(
      '[flags] this script must be a plain, in-order <script src> tag: ' +
      'defer/async delays flag resolution past other scripts\' boot.'
    );
  }

  const devHost = isDevHost(global.location ? global.location.hostname : '');
  ingestQueryOverrides(REGISTRY.flags || [], global.location ? global.location.search : '');
  const api = buildApi(REGISTRY, devHost);
  global.DevFlags = api;

  // DOM work only — no resolved value changes below this line.
  function afterDom() {
    applyGates(api);
    if (devHost) { mountToolbar(api); }
  }
  if (doc.readyState === 'loading') {
    doc.addEventListener('DOMContentLoaded', afterDom);
  } else {
    afterDom();
  }
})(window, document);
