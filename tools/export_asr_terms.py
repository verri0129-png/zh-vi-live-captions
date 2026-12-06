#!/usr/bin/env python3
"""把 glossary.json（唯一真相）匯出成「ASR 熱詞」中立格式。

熱詞只需要「他會講的原文詞」，不需要越南文對照：
  - zh_to_vi 的 key（中文術語）
  - keep_as_is（英文／原文詞）
  - asr_aliases 的 value（正字）
  - suppliers 的 key
  - zh_display 的 key

輸出一份 data/asr_terms.json（純字串陣列、去重、排序），
各引擎自己讀它並轉成自己的格式：
  MAI-Transcribe-2 → session.audio.input.transcription.phrase_list
  Soniox           → terms（若日後要用）
  GPT realtime     → prompt 字串
  Breeze           → initial_prompt（截 200 字）

用法：python3 tools/export_asr_terms.py [--check]
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
SRC = os.path.join(REPO, "data", "glossary.json")
OUT = os.path.join(REPO, "data", "asr_terms.json")

# 太短（1 字）或太長（>20 字）的詞不當熱詞：短的干擾大、長的多半是句子
MIN_LEN, MAX_LEN = 2, 20


def _alias_target(v):
    """asr_aliases 的 value 可能是字串，也可能是 {"to": ..., "context": [...]}"""
    return v.get("to") if isinstance(v, dict) else v


def collect(g):
    terms = set()
    terms.update(g.get("zh_to_vi", {}).keys())
    terms.update(g.get("keep_as_is", []))
    terms.update(t for t in (_alias_target(v) for v in g.get("asr_aliases", {}).values()) if t)
    sup = g.get("suppliers", {})
    if isinstance(sup, dict):
        for v in sup.values():
            if isinstance(v, list):
                terms.update(v)
            elif isinstance(v, str):
                terms.add(v)
    # zh_display 的 key 是「誤聽的中文」、value 才是正字
    terms.update(g.get("zh_display", {}).values())
    clean = []
    for t in terms:
        t = (t or "").strip()
        if MIN_LEN <= len(t) <= MAX_LEN:
            clean.append(t)
    return sorted(set(clean))


def main():
    g = json.load(open(SRC, encoding="utf-8"))
    terms = collect(g)
    old = None
    if os.path.exists(OUT):
        old = json.load(open(OUT, encoding="utf-8"))
    if "--check" in sys.argv:
        print("目前 %d 條；檔案 %d 條；%s" % (
            len(terms), len(old or []),
            "一致" if old == terms else "需要重跑"))
        if old and old != terms:
            print("新增:", sorted(set(terms) - set(old))[:10])
            print("移除:", sorted(set(old) - set(terms))[:10])
        return
    json.dump(terms, open(OUT, "w", encoding="utf-8"), ensure_ascii=False, indent=1)
    print("寫入 %s：%d 條" % (OUT, len(terms)))
    print("範例:", ", ".join(terms[:12]))


if __name__ == "__main__":
    main()
