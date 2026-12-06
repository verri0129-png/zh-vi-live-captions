#!/usr/bin/env python3
"""把 corpus.py 的句子變成可直接打的請求檔（body 與 system prompt）。

system prompt 完全照 App 的邏輯組：術語只挑「這句真的出現的」（上限 40）、
專有名詞當「照原文保留」清單（上限 20）。差別只在這裡不跑 corrections/OpenCC。

用法：python3 prep.py <輸出目錄>
輸出：<out>/meta.json、<out>/bodies/<id>.txt、<out>/sys/<id>.txt
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, HERE)
import corpus  # noqa: E402


def load_glossary():
    path = os.path.join(REPO, "data", "glossary.json")
    with open(path, encoding="utf-8") as f:
        g = json.load(f)
    terms = sorted(g.get("zh_to_vi", {}).items(), key=lambda kv: -len(kv[0]))
    keep = sorted(g.get("keep_as_is", []), key=len, reverse=True)
    return terms, keep


def pick_terms(text, terms):
    low = text.lower()
    out = []
    for s, t in terms:
        if len(out) >= 40:
            break
        if s.lower() in low or t.lower() in low:
            out.append((s, t))
    return out


def pick_keep(text, keep):
    low = text.lower()
    out = []
    for k in keep:
        if len(out) >= 20:
            break
        if k.lower() in low:
            out.append(k)
    return out


def system_prompt(text, target, terms, keep):
    ts = pick_terms(text, terms)
    ks = pick_keep(text, keep)
    table = "、".join("%s=>%s" % (a, b) for a, b in ts)
    g = ""
    if table:
        g = "\n術語必須原樣照抄下表（原文=>譯文），不得改寫或另選同義詞：" + table
    if ks:
        g += "\n以下專有名詞照原文保留、不要翻譯：" + "、".join(ks)
    if target == "vi":
        return ("你是工作會議的資深中越口譯。把使用者說的句子翻成越南文，只輸出譯文，不要解釋、不要加引號。\n"
                "譯文裡不可以出現任何中文字；人名、公司名、產品代號保留原文。" + g)
    return ("你是工作會議的資深中越口譯。把使用者說的越南文句子翻成繁體中文，只輸出譯文，不要解釋、不要加引號。\n"
            "只使用繁體字，不要簡體字；人名、公司名、產品代號保留原文。" + g)


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else "/tmp/translate-eval"
    terms, keep = load_glossary()
    os.makedirs(os.path.join(out, "bodies"), exist_ok=True)
    os.makedirs(os.path.join(out, "sys"), exist_ok=True)
    meta = []
    for i, (zh, exp) in enumerate(corpus.ZH):
        meta.append({"id": "zh%d" % i, "text": zh, "target": "vi", "exp": exp})
    for i, (vi, exp) in enumerate(corpus.VI):
        meta.append({"id": "vi%d" % i, "text": vi, "target": "zh", "exp": exp})
    for m in meta:
        with open(os.path.join(out, "bodies", m["id"] + ".txt"), "w", encoding="utf-8") as f:
            f.write(m["text"])
        with open(os.path.join(out, "sys", m["id"] + ".txt"), "w", encoding="utf-8") as f:
            f.write(system_prompt(m["text"], m["target"], terms, keep))
    with open(os.path.join(out, "meta.json"), "w", encoding="utf-8") as f:
        json.dump(meta, f, ensure_ascii=False)
    print("prepared %d sentences -> %s" % (len(meta), out))


if __name__ == "__main__":
    main()
