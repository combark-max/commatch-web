import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { resolve } from 'node:path';
import test from 'node:test';
import vm from 'node:vm';
import ts from 'typescript';

const require = createRequire(import.meta.url);
const root = resolve(import.meta.dirname, '..');

// Exercise the real page handlers without sending email or changing an account.
function pageHarness(path, { session = false, mailResult = { data: {}, error: null }, loginError = null, status = null } = {}) {
  const slots = [], effects = [], requests = [], updates = [], destinations = [];
  const searchParams = new URLSearchParams(path.includes('/verify-email/') ? 'email=person%40example.com' : '');
  if (status !== null) searchParams.set('status', status);
  const resetHandlers = {};
  let cursor = 0, component;
  const jsx = (type, props) => ({ type, props: props ?? {} });
  const react = {
    useRef(initial) { const index = cursor++; return slots[index] ??= { current: initial }; },
    useMemo(factory) { return factory(); },
    useState(initial) {
      const index = cursor++;
      if (!(index in slots)) slots[index] = initial;
      return [slots[index], value => { slots[index] = typeof value === 'function' ? value(slots[index]) : value; }];
    },
    useEffect(effect) { const index = cursor++; if (!(index in slots)) { slots[index] = true; effects.push(effect); } },
    Suspense: 'suspense',
  };
  const supabase = {
    auth: {
      resetPasswordForEmail: async (...args) => {
        requests.push(args);
        if (mailResult instanceof Error) throw mailResult;
        return typeof mailResult === 'function' ? mailResult() : mailResult;
      },
      resend: async (...args) => { requests.push(args); return mailResult; },
      getSession: async () => ({ data: { session: session ? { user: { id: 'test-user' } } : null }, error: null }),
      getUser: async () => ({ data: { user: session ? { id: 'test-user' } : null }, error: null }),
      onAuthStateChange: () => ({ data: { subscription: { unsubscribe() {} } } }),
      updateUser: async (value) => { updates.push(value); return { data: { user: { id: 'test-user' } }, error: null }; },
    },
    rpc: async () => ({ data: [{ is_allowed: true, account_status: 'active', profile_visibility: 'visible', suspended_until: null, reason: null }], error: null }),
  };
  const overrides = {
    react,
    'react/jsx-runtime': { jsx, jsxs: jsx, Fragment: 'fragment' },
    'next/link': { __esModule: true, default: 'a' },
    'next/navigation': {
      useRouter: () => ({ push: value => destinations.push(value), refresh() {}, back() {} }),
      useSearchParams: () => searchParams,
    },
    'lucide-react': new Proxy({}, { get: () => 'svg' }),
    '@/lib/supabase/client': { createClient: () => supabase },
    '@/lib/push/client': { cleanupPushBeforeSignOut: async () => {} },
    '@/lib/analytics/promotion': { trackPromotionEvent() {} },
    '@/components/ui/Button': { __esModule: true, default: 'button' },
    '@/components/ui/Toast': { __esModule: true, default: 'toast' },
    'react-hook-form': {
      useForm: ({ resolver }) => ({
        register: () => ({}), formState: { errors: {} },
        handleSubmit: submit => async values => {
          const result = await resolver(values, {}, { fields: {}, shouldUseNativeValidation: false });
          if (Object.keys(result.errors).length === 0) await submit(result.values);
        },
      }),
    },
    '@/lib/auth/auth': {
      signUp: async (...args) => { requests.push(args); return { data: { user: { identities: [{ id: 'test' }] } }, error: null }; },
      signIn: async (...args) => { requests.push(args); return { data: { user: session ? { id: 'test-user' } : null, session: null }, error: loginError }; },
    },
  };
  function load(relativePath) {
    let source = readFileSync(resolve(root, relativePath), 'utf8');
    // Capture the actual current handler so hiding the form alone cannot satisfy the submission test.
    if (relativePath === 'app/(auth)/reset-password/page.tsx') {
      source = source.replace('  const handleResend =', '  resetHandlers.submit = handleSubmit;\n  const handleResend =');
    }
    const compiled = ts.transpileModule(source, { compilerOptions: {
      jsx: ts.JsxEmit.ReactJSX, module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022, esModuleInterop: true,
    } }).outputText;
    const loaded = { exports: {} };
    vm.runInNewContext(`(function(require, module, exports) { ${compiled}\n})`, {
      window: { location: { origin: 'https://www.commatch.net', hash: '' } },
      sessionStorage: { setItem() {} }, console: { error() {} },
      resetHandlers,
    })(name => name in overrides ? overrides[name] : name.startsWith('@/') ? load(name.slice(2) + '.ts') : require(name), loaded, loaded.exports);
    return loaded.exports;
  }
  component = load(path).default;
  const render = () => {
    cursor = 0;
    let tree = component();
    if (tree.type === 'suspense') tree = tree.props.children.type();
    return tree;
  };
  return {
    requests, updates, destinations, render,
    setStatus(value) { searchParams.set('status', value); },
    submitReset(event) { return resetHandlers.submit(event); },
    async settle() { let tree; for (let i = 0; i < 3; i++) { tree = render(); for (const effect of effects.splice(0)) effect(); await new Promise(resolve => setImmediate(resolve)); } return tree; },
  };
}

function find(node, predicate) {
  if (!node || typeof node !== 'object') return undefined;
  if (Array.isArray(node)) return node.map(child => find(child, predicate)).find(Boolean);
  return predicate(node) ? node : find(node.props?.children, predicate);
}
const text = node => typeof node === 'string' ? node : Array.isArray(node) ? node.map(text).join(' ') : node && typeof node === 'object' ? text(node.props?.children) : '';
const event = { preventDefault() {} };

for (const path of ['app/(auth)/forgot-password/page.tsx', 'app/(auth)/reset-password/page.tsx']) {
  for (const [outcome, mailResult] of [
    ['accepted (including an unknown email)', { data: {}, error: null }],
    ['provider error', { data: null, error: { name: 'AuthApiError', code: 'unexpected_failure', status: 500, message: 'private provider detail' } }],
    ['rate limit', { data: null, error: { name: 'AuthApiError', code: 'over_email_send_rate_limit', status: 429, message: 'private rate limit detail' } }],
    ['network exception', new TypeError('Failed to fetch')],
    ['returned network error', { data: null, error: { name: 'AuthRetryableFetchError', status: 0, message: 'Failed to fetch' } }],
  ]) {
    test(`${path}: ${outcome} shows the appropriate non-enumerating result`, async () => {
      const h = pageHarness(path, { mailResult });
      let tree = await h.settle();
      find(tree, n => n.type === 'input' && n.props.type === 'email').props.onChange({ target: { value: 'person@example.com' } });
      tree = h.render();
      await find(tree, n => n.type === 'form').props.onSubmit(event);
      tree = h.render();
      assert.deepEqual(JSON.parse(JSON.stringify(h.requests)), [['person@example.com', { redirectTo: 'https://www.commatch.net/auth/callback?next=/reset-password' }]]);
      if (!mailResult.error && !(mailResult instanceof Error)) {
        assert.match(text(find(tree, n => n.props.role === 'status')), /가입된 이메일이라면/);
      } else {
        assert.equal(find(tree, n => n.props.role === 'status'), undefined);
        assert.ok(find(tree, n => n.props.role === 'alert' && /잠시 후|다시 시도|연결/.test(text(n))));
        assert.doesNotMatch(text(tree), /private provider|private rate|Failed to fetch|등록되지|가입되지/);
      }
      assert.equal(find(tree, n => n.type === 'button' && n.props.type === 'submit').props.disabled, false);
    });
  }
}

for (const [password, allowed] of [['abc1234', false], ['abcdefgh', false], ['12345678', false], ['가나다라마바사아1', false], ['abc12345', true], ['ABC12345!', true]]) {
  test(`reset and signup enforce the same password policy: ${password}`, async () => {
    const reset = pageHarness('app/(auth)/reset-password/page.tsx', { session: true });
    let tree = await reset.settle();
    find(tree, n => n.props.id === 'newPassword').props.onChange({ target: { value: password } });
    find(tree, n => n.props.id === 'confirmPassword').props.onChange({ target: { value: password } });
    tree = reset.render();
    await find(tree, n => n.type === 'form').props.onSubmit(event);
    const signup = pageHarness('app/(auth)/signup/page.tsx');
    await find(signup.render(), n => n.type === 'form').props.onSubmit({ email: 'person@example.com', password, confirmPassword: password });
    assert.equal(reset.updates.length, allowed ? 1 : 0);
    assert.equal(signup.requests.length, allowed ? 1 : 0);
    if (allowed) {
      assert.equal(reset.updates[0].password, password);
      assert.match(text(reset.render()), /비밀번호가 변경되었습니다/);
    } else assert.match(text(reset.render()), /비밀번호.*조건|8자/);
  });
}

test('mismatched passwords never reach updateUser', async () => {
  const h = pageHarness('app/(auth)/reset-password/page.tsx', { session: true });
  let tree = await h.settle();
  find(tree, n => n.props.id === 'newPassword').props.onChange({ target: { value: 'abc12345' } });
  find(tree, n => n.props.id === 'confirmPassword').props.onChange({ target: { value: 'abc12346' } });
  tree = h.render();
  await find(tree, n => n.type === 'form').props.onSubmit(event);
  assert.equal(h.updates.length, 0);
  assert.match(text(h.render()), /일치하지/);
});

for (const path of ['app/(auth)/forgot-password/page.tsx', 'app/(auth)/reset-password/page.tsx']) {
  test(`${path}: a failed retry clears the previous success message`, async () => {
    let attempt = 0;
    const h = pageHarness(path, { mailResult: () => ++attempt === 1 ? { data: {}, error: null } : { data: null, error: { status: 429 } } });
    let tree = await h.settle();
    find(tree, n => n.type === 'input' && n.props.type === 'email').props.onChange({ target: { value: 'person@example.com' } });
    await find(h.render(), n => n.type === 'form').props.onSubmit(event);
    assert.ok(find(h.render(), n => n.props.role === 'status'));
    await find(h.render(), n => n.type === 'form').props.onSubmit(event);
    tree = h.render();
    assert.equal(find(tree, n => n.props.role === 'status'), undefined);
    assert.ok(find(tree, n => n.props.role === 'alert' && /잠시 후/.test(text(n))));
  });
}

test('login still validates input, trims email and sends an allowed member to consent', async () => {
  const h = pageHarness('app/(auth)/login/page.tsx', { session: true });
  const submit = find(h.render(), n => n.type === 'form').props.onSubmit;
  await submit({ email: 'invalid', password: 'abc12345' });
  assert.equal(h.requests.length, 0);
  await submit({ email: ' person@example.com ', password: 'abc12345' });
  assert.deepEqual(JSON.parse(JSON.stringify(h.requests)), [['person@example.com', 'abc12345']]);
  assert.deepEqual(h.destinations, ['/consent']);
});

test('login failures keep the generic credential error without navigating', async () => {
  const h = pageHarness('app/(auth)/login/page.tsx', { loginError: { code: 'invalid_credentials' } });
  await find(h.render(), n => n.type === 'form').props.onSubmit({ email: 'person@example.com', password: 'abc12345' });
  assert.deepEqual(h.destinations, []);
  assert.match(find(h.render(), n => n.type === 'toast').props.message, /이메일 또는 비밀번호/);
});

test('email verification resend still uses signup type and the consent callback', async () => {
  const h = pageHarness('app/(auth)/verify-email/page.tsx');
  const tree = h.render();
  await find(tree, n => n.type === 'button' && /인증 메일 다시 받기/.test(text(n))).props.onClick();
  assert.deepEqual(JSON.parse(JSON.stringify(h.requests)), [[{ type: 'signup', email: 'person@example.com', options: { emailRedirectTo: 'https://www.commatch.net/auth/callback?next=/consent' } }]]);
  assert.match(text(h.render()), /인증 메일을 다시 발송했습니다/);
});

for (const status of ['invalid', 'expired', 'session_error', 'error']) {
  for (const session of [false, true]) {
    test(`reset failure ${status}, session=${session}: hide passwords and keep recovery request available`, async () => {
      const h = pageHarness('app/(auth)/reset-password/page.tsx', { session, status });
      let tree = await h.settle();
      assert.equal(find(tree, n => n.props.id === 'newPassword'), undefined);
      assert.equal(find(tree, n => n.props.id === 'confirmPassword'), undefined);
      assert.ok(find(tree, n => n.props.role === 'alert'));
      find(tree, n => n.props.id === 'recoveryEmail').props.onChange({ target: { value: 'person@example.com' } });
      tree = h.render();
      await find(tree, n => n.type === 'form').props.onSubmit(event);
      assert.deepEqual(JSON.parse(JSON.stringify(h.requests)), [['person@example.com', { redirectTo: 'https://www.commatch.net/auth/callback?next=/reset-password' }]]);
      assert.match(text(find(h.render(), n => n.props.role === 'status')), /가입된 이메일이라면/);
      assert.equal(h.updates.length, 0);
    });
  }

  test(`reset failure ${status}: the submit handler rejects a valid password despite an existing session`, async () => {
    const h = pageHarness('app/(auth)/reset-password/page.tsx', { session: true });
    let tree = await h.settle();
    const password = 'abc12345';
    find(tree, n => n.props.id === 'newPassword').props.onChange({ target: { value: password } });
    find(tree, n => n.props.id === 'confirmPassword').props.onChange({ target: { value: password } });
    h.setStatus(status);
    tree = h.render();
    await h.submitReset(event);
    assert.equal(h.updates.length, 0);
    assert.doesNotMatch(text(h.render()), /비밀번호가 변경되었습니다/);
    assert.ok(find(h.render(), n => n.props.role === 'alert'));
  });
}
