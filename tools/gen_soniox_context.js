#!/usr/bin/env node
// 把 data/glossary.json 轉成 Soniox 的 context 物件（翻譯層也讀同一份）。
//
// 用法: node gen_soniox_context.js [輸出檔]
// 詞庫來源可用 GLOSSARY_SRC 覆寫。
const fs = require('fs');
const path = require('path');

const SRC = process.env.GLOSSARY_SRC || path.join(__dirname, '..', 'data', 'glossary.json');
const OUT = process.argv[2] || 'soniox_context.json';
const g = JSON.parse(fs.readFileSync(SRC, 'utf8'));

const pairs = [];
for (const [source, target] of Object.entries(g.zh_to_vi || {})) pairs.push({ source, target });
for (const [source, target] of Object.entries(g.vi_to_zh || {})) pairs.push({ source, target });
for (const t of (g.keep_as_is || [])) pairs.push({ source: t, target: t });

const terms = [...new Set(pairs.map(p => p.source))];
fs.writeFileSync(OUT, JSON.stringify({ context: { terms, translation_terms: pairs } }));
console.log(`輸出 ${OUT}：terms ${terms.length} 條、translation_terms ${pairs.length} 對`);
