# translate-eval — compare translation models offline

Runs the same sentences against any OpenAI-compatible endpoint (DeepInfra by default) and reports
first-byte latency, full latency, cost per sentence, glossary hit rate and untranslated output.
The bundled `corpus.py` is a tiny made-up demo set; replace it with your own sentences.

```bash
python3 tools/translate-eval/prep.py /tmp/te
tools/translate-eval/run.sh /tmp/te deepseek-ai/DeepSeek-V4-Flash
python3 tools/translate-eval/summary.py /tmp/te
```

- Needs `jq` (`brew install jq`) and `curl` for `run.sh`.
- Key: `~/.config/zh-vi-captions/deepinfra.env` with `DEEPINFRA_API_KEY=` (or set `DEEPINFRA_ENV`).
- Other endpoint: `DEEPINFRA_URL=...`.
- Reasoning models such as Qwen3 need thinking disabled:
  `run.sh /tmp/te <model> '{"chat_template_kwargs":{"enable_thinking":false}}'`
- Latency varies a lot by time of day; compare models in the same run.
