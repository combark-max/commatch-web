import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { compileFunction } from 'node:vm';
import * as jsxRuntime from 'react/jsx-runtime';
import { renderToStaticMarkup } from 'react-dom/server';
import ts from 'typescript';
import * as premiumAccess from '../../../lib/premium/access.ts';

const source = readFileSync(new URL('./page.tsx', import.meta.url), 'utf8');
const compiled = ts.transpileModule(source, {
  compilerOptions: {
    esModuleInterop: true,
    jsx: ts.JsxEmit.ReactJSX,
    module: ts.ModuleKind.CommonJS,
    target: ts.ScriptTarget.ES2022,
  },
}).outputText;
const loadPage = compileFunction(compiled, ['require', 'exports']);

function renderPage(access) {
  const states = [false, true, access, false];
  const dependencies = {
    react: {
      useEffect: () => {},
      useMemo: (callback) => callback(),
      useState: () => [states.shift(), () => {}],
    },
    'react/jsx-runtime': jsxRuntime,
    'next/link': 'a',
    'next/navigation': { useRouter: () => ({}) },
    'lucide-react': new Proxy({}, { get: () => 'svg' }),
    '@/lib/supabase/client': { createClient: () => ({}) },
    '@/lib/premium/access': premiumAccess,
  };
  const loaded = {};
  loadPage((name) => {
    assert.ok(Object.hasOwn(dependencies, name), `Unexpected dependency: ${name}`);
    return dependencies[name];
  }, loaded);
  return renderToStaticMarkup(loaded.default());
}

test('Premium free policy remains visible without advertising access to a suspended membership', () => {
  const html = renderPage({
    membershipExists: true,
    status: 'suspended',
    isAvailable: false,
    startedAt: '2026-09-01T00:00:00+09:00',
    expiresAt: null,
    featureKeys: [...premiumAccess.PREMIUM_FEATURE_KEYS],
  });

  assert.match(html, /Premium 기능은 현재 무료로 제공되며, 유료화는 보류되었습니다\. 향후 운영 정책 변경 시 사전에 안내합니다\./);
  assert.match(html, /Premium 이용 정지/);
  assert.match(html, /만료일 없음/);
  assert.doesNotMatch(html, /현재 5개 Premium 기능을 이용할 수 있습니다|>이용 가능<|href="\/ai-match\?expanded=1"/);
});

test('available indefinite Premium renders the assigned feature links and period', () => {
  const html = renderPage({
    membershipExists: true,
    status: 'active',
    isAvailable: true,
    startedAt: '2026-09-01T00:00:00+09:00',
    expiresAt: null,
    featureKeys: ['expanded_recommendations'],
  });

  assert.match(html, /Premium 이용 중/);
  assert.match(html, /현재 1개 Premium 기능을 이용할 수 있습니다/);
  assert.match(html, /만료일 없음/);
  assert.match(html, /href="\/ai-match\?expanded=1"/);
  assert.doesNotMatch(html, /href="\/premium\/received-likes"/);
});
