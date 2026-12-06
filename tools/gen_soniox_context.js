#!/usr/bin/env node
// 把 data/glossary.json 轉成 Soniox 的 context 物件。
//
// 用法:
//   node gen_soniox_context.js                        # 完整詞庫（舊行為）
//   node gen_soniox_context.js <輸出檔>
//   node gen_soniox_context.js --compact [預算] [輸出檔]   # 精簡版，預算預設 600 tokens
//
// 為什麼要有 --compact：Soniox 的 context 是「每一條連線全額計費」，沒有快取，
// 短句多、常開開關關時詞庫會是帳單的大宗，所以要能只送精簡版。
//
// 精簡版的取捨原則：**砍「模型自己就會的通用詞彙」，留「模型一定會翻錯的專有對照」**。
//   保留：ASR 常聽錯字的正確詞、指定的硬對照、keep_as_is 短代碼、
//         流程術語（雙向）、供應商名（預算還夠才放）
//   砍掉：一般詞彙與整句範例
//
// 注意：這份輸出同時被 Soniox 引擎與 MAI 引擎的翻譯層讀取（Glossary.loadSonioxContext），
// 所以縮小詞庫也會讓 MAI 那條路的術語表變小。
const fs = require('fs');
const path = require('path');

// 詞庫來源：data/glossary.json（本 repo 附的是示範資料），可用 GLOSSARY_SRC 覆寫。
const SRC = process.env.GLOSSARY_SRC || path.join(__dirname, '..', 'data', 'glossary.json');
const argv = process.argv.slice(2);
const compact = argv.includes('--compact');
const rest = argv.filter(a => a !== '--compact');
const budget = compact ? (parseInt(rest[0], 10) || 600) : 0;
const OUT = (compact ? rest[1] : rest[0]) || (compact ? 'soniox_context.compact.json' : 'soniox_context.json');
const g = JSON.parse(fs.readFileSync(SRC, 'utf8'));

const LIMIT = 8000;

// 估算 token 數（CJK ÷1.2、其他 ÷3.5）——與實測誤差 <8%（649 vs 613、1,320 vs 1,442）
function estTokens(s) {
  const cjk = (s.match(/[\u4e00-\u9fff\u3000-\u303f\uff00-\uffef]/g) || []).length;
  return cjk / 1.2 + (s.length - cjk) / 3.5;
}

// 固定修正（語音模型常混淆的同音詞）
const EXTRA_TERMS = ['WidgetX', 'Soniox'];
const EXTRA_PAIRS = [
  { source: '威基特', target: 'WidgetX' },   // 示範：常聽錯的字 → 正確寫法
  { source: 'Soniox', target: 'Soniox' },     // 品牌名保留原樣
];

// 精簡版 p3：「模型自己翻會翻錯」的術語（概念成對，兩個方向都要）。以下是示範資料。
const CORE_CONCEPTS = [
  ['示範產品', 'sản phẩm mẫu'], ['交期', 'ngày giao hàng'], ['測試報告', 'báo cáo thử nghiệm'],
];
// 一定要對的詞（示範）
const MUST = new Set(['示範產品', '訂單']);

function buildFull() {
  const terms = new Set();
  const pairs = [];
  const seen = new Set();
  const addPair = (source, target) => {
    const key = source + '\u0000' + target;
    if (seen.has(key)) return;
    seen.add(key);
    pairs.push({ source, target });
  };

  // (3) 提升辨識用的詞：keep_as_is + 供應商名 + 兩方向詞庫的來源詞
  for (const t of (g.keep_as_is || [])) terms.add(t);
  for (const t of ((g.suppliers || {}).canonical || [])) terms.add(t);
  for (const k of Object.keys(g.zh_to_vi || {})) terms.add(k);
  for (const k of Object.keys(g.vi_to_zh || {})) terms.add(k);

  // (1) 兩方向的明確對照（zh→vi 與 vi→zh）
  for (const [k, v] of Object.entries(g.zh_to_vi || {})) addPair(k, v);
  for (const [k, v] of Object.entries(g.vi_to_zh || {})) addPair(k, v);

  // (2) 供應商名一律保留原樣（官方建議：source == target）
  for (const t of ((g.suppliers || {}).canonical || [])) addPair(t, t);
  // 別名一律正規化成標準名
  for (const [alias, canonical] of Object.entries((g.suppliers || {}).aliases || {})) addPair(alias, canonical);
  // keep_as_is 的詞也保留原樣
  for (const t of (g.keep_as_is || [])) addPair(t, t);

  // (2b) 聽錯字（asr_aliases）：key 是「Soniox 常聽錯的字」，value 是「正確的字」。
  // 無 context → 直接進 translation_terms；有 context → 只把正確詞放進 terms
  // （硬加對照會讓正常用法也被改掉）。
  for (const [wrong, v] of Object.entries(g.asr_aliases || {})) {
    const right = (v && typeof v === 'object') ? v.to : v;
    if (!wrong || !right) continue;
    terms.add(right);
    if (v && typeof v === 'object' && Array.isArray(v.context) && v.context.length) continue;
    addPair(wrong, right);
  }

  // (2c) zh_display（「畫面上要顯示成什麼」那類）仍未讀取：
  // 那是顯示層替換，交給前端修正表處理比較合適。

  for (const t of EXTRA_TERMS) terms.add(t);
  for (const p of EXTRA_PAIRS) addPair(p.source, p.target);

  return { terms: [...terms], pairs };
}

function report(ctx, json, out) {
  const est = Math.round(estTokens(json));
  console.log(`輸出 ${out}`);
  console.log(`  terms = ${ctx.terms.length} 條`);
  console.log(`  translation_terms = ${ctx.translation_terms.length} 對`);
  console.log(`  JSON 大小 = ${json.length} 字元（${(json.length / 1024).toFixed(1)} KB）`);
  console.log(`  估算輸入文字 tokens = ${est} / Soniox 上限 ${LIMIT} → ${est <= LIMIT ? 'OK（' + (est / LIMIT * 100).toFixed(0) + '%）' : '★ 超過上限，會回 invalid_request'}`);
  console.log(`  每場（每條連線）成本 = $${(est / 1e6 * 4).toFixed(4)}`);
  return est;
}

if (!compact) {
  const { terms, pairs } = buildFull();
  const ctx = {
    terms: [...new Set(terms)].filter(t => t && t.trim()).map(t => t.trim()),
    translation_terms: pairs,
  };
  const json = JSON.stringify({ context: ctx });
  fs.writeFileSync(OUT, json);
  report(ctx, json, OUT);
  process.exit(0);
}

// ── 精簡版：按優先序填預算，填滿就停 ────────────────────────────────────────
const keepAsIs = (g.keep_as_is || []);
const suppliers = ((g.suppliers || {}).canonical || []);
const asrRight = new Set();
for (const v of Object.values(g.asr_aliases || {})) {
  const right = (v && typeof v === 'object') ? v.to : v;
  if (right) asrRight.add(right);
}

const cands = [];
// p1 terms：ASR 正確詞 ＋ 指定的字
for (const t of asrRight) cands.push({ p: 1, kind: 'term', value: t });
for (const t of ['WidgetX', 'Soniox']) cands.push({ p: 1, kind: 'term', value: t });
// p1 pairs：指定的硬對照（雙向）＋ ASR 無條件修正
for (const [k, v] of Object.entries(g.zh_to_vi || {})) {
  if (!MUST.has(k)) continue;
  cands.push({ p: 1, kind: 'pair', source: k, target: v });
  cands.push({ p: 1, kind: 'pair', source: v, target: k });
}
for (const [wrong, v] of Object.entries(g.asr_aliases || {})) {
  const right = (v && typeof v === 'object') ? v.to : v;
  if (!right) continue;
  if (v && typeof v === 'object' && Array.isArray(v.context) && v.context.length) continue;
  cands.push({ p: 1, kind: 'pair', source: wrong, target: right });
}
cands.push({ p: 1, kind: 'pair', source: '威基特', target: 'WidgetX' });
// p2 terms：keep_as_is 短代碼（長字串／片語先不進）
for (const t of keepAsIs) if (t.length <= 6) cands.push({ p: 2, kind: 'term', value: t });
// p3 pairs／terms：核心術語（雙向，術語本身也進 terms 提升辨識）
for (const [zh, vi] of CORE_CONCEPTS) {
  cands.push({ p: 3, kind: 'pair', source: zh, target: vi });
  cands.push({ p: 3, kind: 'pair', source: vi, target: zh });
  cands.push({ p: 3, kind: 'term', value: zh });
}
// p4 terms：供應商名（短的先，長的靠後）
for (const t of suppliers.slice().sort((a, b) => a.length - b.length)) cands.push({ p: 4, kind: 'term', value: t });

const terms = new Set();
const pairs = [];
const seenPair = new Set();
let used = 0;
const dropped = [];
const skeleton = () => JSON.stringify({ context: { terms: [...terms], translation_terms: pairs } });

for (const c of cands.sort((a, b) => a.p - b.p)) {
  const before = estTokens(skeleton());
  if (c.kind === 'term') {
    if (!c.value || terms.has(c.value)) continue;
    terms.add(c.value);
  } else {
    const key = c.source + '\u0000' + c.target;
    if (!c.source || !c.target || seenPair.has(key)) continue;
    seenPair.add(key);
    pairs.push({ source: c.source, target: c.target });
  }
  const delta = estTokens(skeleton()) - before;
  if (used + delta > budget) {           // 放不進去 → 撤回，留給後面的小項目
    if (c.kind === 'term') terms.delete(c.value);
    else pairs.pop();
    dropped.push(c);
    continue;
  }
  used += delta;
}

const ctx = {
  terms: [...terms].filter(t => t && t.trim()).map(t => t.trim()),
  translation_terms: pairs,
};
const json = JSON.stringify({ context: ctx });
fs.writeFileSync(OUT, json);
report(ctx, json, OUT);
const dropCount = { term: 0, pair: 0 };
for (const d of dropped) dropCount[d.kind]++;
console.log(`  預算 ${budget} tokens，實際用掉 ≈ ${Math.round(used)}（${(used / budget * 100).toFixed(0)}%）`);
console.log(`  放不進預算而略過：terms ${dropCount.term} 條、pairs ${dropCount.pair} 對`);
