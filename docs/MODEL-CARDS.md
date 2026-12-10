# What the model cards say

Notes taken on 2026-10-23 from the Hugging Face cards of the two main profiles, because they name
settings and a known bug that our units do not use yet. Read as documentation of the model, then
checked against our build: two of the flags below do **not** exist in the engine we run today.

## What each model can do, as installed

Checked against the running units on 2026-11-12, not against the cards. "Image" means the engine
loads a projector and a client can therefore send a picture; the last row of the table is what the
client has to declare for that to happen.

| model | image | video | reasoning switch | context | speculation | weights |
|---|---|---|---|---|---|---|
| gemma-4-26b-a4b | **yes**, `--mmproj mmproj-BF16.gguf` in its active drop-in | no client channel | per request, but it hurts code (measured) | 262,144 | MTP head `mtp-gemma-…-Q8_0.gguf` | 14.9 GB |
| ornith-1.5-35b-a3b | **yes**, `--mmproj` in its vision drop-in | no client channel | `--reasoning on` since 2026-11-08 | 262,144 | MTP inside the weights, **not used** (−16% prefill for +3% decode) | 19 GB |
| ornith-1.5-122b | **yes**, `--mmproj mmproj-Ornith-1.5-122B-BF16.gguf` in its active drop-in | no client channel | on (vendor default; no `--reasoning` flag) | 262,144 | MTP inside the weights, f16 KV | 69.7 GB |
| inkling-2-mini | **yes**, `--mmproj mmproj-Inkling-2-Mini-Q8_0.gguf` in its active drop-in | no client channel | `--reasoning on`, effort `low` — measured: 94/158 on MultiPL-E at low against 71/158 at the template default `high` | 262,144 served of 1,048,576 native | DSpark drafter exists, **not used** | 17.6 GB |
| deepseek-v4-flash (optional) | no: text-only repository | no client channel | not switchable through the API here | 524,288 | — | 96 GB |
| nemotron-3.5-super-vl-120b (optional profile) | **yes**, `--mmproj mmproj-BF16.gguf` in its active drop-in | trained for it, still no client channel | `chat_template_kwargs.enable_thinking` (on / on-medium / off), on by default | 131,072 served of 1,048,576 native | MTP head `mtp-Q8_0.gguf`, **used** | 65.8 GB |

Nemotron's window was filled once, on 2026-11-08: 949,957 tokens (4.0 MB of text, one sentence
planted at 95% depth) took 173.8 minutes of prefill at 91.1 t/s, and the sentence was retrieved.

**Video is not a model limitation, it is a missing channel.** None of our clients has a tool that
reads a video file, so no model can be sent one: a video would have to be turned into frames by
something outside the client, and then each frame is just another image.

**What the client must declare for the image column to mean anything:** in Qwen Code,
`generationConfig.modalities.image: true` — `capabilities.vision` alone is cosmetic, and without
the modalities key `read_file` hands the model a placeholder instead of pixels. In PI it is
`input: ["text", "image"]`. Both are now set for gemma, ornith, ornith122, inkling and nemotron; deepseek is
declared text-only because its engine loads no projector. Verified end to end on 2026-11-08:
gemma read a real screenshot through the API and quoted the text in it, and the engine logged
`image processed in 565 ms`. The 122B's projector comes from the base model's GGUF repository,
because its MXFP4 quant ships none.

**One trap on that path:** gemma answers an image only with `enable_thinking: false` or with a large
budget. Asked with 120 tokens and the reasoning channel open it returns an empty `content`, because
the trace eats the budget — the same failure measured on the code benchmark.

**The 122B needs two flags the vendor card does not mention.** Measured on 2026-12-10, on a freshly
booted host, one variable at a time:

- **No `GGML_VK_CONCAT_TRANSPOSE=1`.** The Vulkan concat-transpose patch the 35B carries wedges this
  profile's allocation: the load froze at `fitting params to device memory` with the GTT stuck at 0,
  and with the fit off it froze at 5 GiB of GTT inside `ttm_bo_lru_cursor_next`, process unkillable in
  state `D`. Without the variable the same line loads in 340 s.
- **`-fit off`.** With llama.cpp's auto-fit on, the engine loaded and then the first decode died after
  400 s with `vk::DeviceLostError`, the kernel logging `amdgpu_gem_va_update_vm: Couldn't update BO_VA
  (-12)`: the fit had reserved the whole pool and left nothing for the compute buffers.

With both, the profile serves 262K of context with the f16 KV and the vision projector: 22.5 t/s
decode, and Italian prose clean in both modes (8 s with `enable_thinking: false`, 13 s with it on).
**After a wedge nothing else helps but a reboot:** the unkillable `llama-server` keeps its GTT, and
`mem_info_gtt_used` then reads 0 while the pool is still gone — a load started in that state fails
even with the right flags.

## ornith — julianmb/Ornith-1.5-35B-A3B-ROCmFP4-GGUF

The card documents a runtime bug and a way to switch the reasoning off.

**Reasoning.** The chat template honours `enable_thinking` and llama.cpp exposes it as
`--reasoning on|off|auto`. With `--reasoning off` the template emits a pre-closed empty `<think>`
block, so no thinking tokens are generated. The flag is server-side, not per request, and
`enable_thinking` through `--chat-template-kwargs` is deprecated and ignored on current builds.
Our build does not have `--reasoning` at all (`llama-server --help` returns nothing for it), so
today the only lever on a reasoning runaway is the output budget.

**Known bug, quoted.** "Output depends on the previous request… the same prompt can return
different text depending on what ran before it, and can collapse into degenerate repetition." The
named cause is llama.cpp issue #29092, Gated Delta Net recurrent state not cleared between
requests on a reused slot. The card's advice: run with `-np 1` (we do, `--parallel 1`), restart
the server between unrelated sessions, and set `cache_prompt: false` for the requests that matter.

**Recommended server line, quoted.**

```
llama-server -m Ornith-1.5-35B-A3B-ROCmFP4.gguf -mm mmproj-Ornith-1.5-35B-BF16.gguf \
  -ngl 999 -c 262144 -fa on -np 1
```

The card quotes the MTP pair (`--spec-type draft-mtp --spec-draft-n-max 2
--spec-draft-p-min 0.6`) as well. On this engine that pair costs 16% of prefill
and returns about 3% of decode, so the profile runs without it — the numbers are
in [`PREFILL.md`](PREFILL.md). `--spec-mtp-strict-qwen` **does** exist in our
build: patch 0012 adds it, and the 122B profile uses it.

**KV cache.** `q8_0` is described as the safe step down; `q4_0` and `q4_1` are a known cause of
degraded long-horizon coherence.

**Not usable from Ollama.** Quoted: "This quant will not load in stock ggml-org/llama.cpp, LM
Studio, or Ollama. The `q4_0_rocmfp4` tensor types (ggml ids 100 and 101) do not exist upstream."

## flash — pugant/Qwen3.8-Flash-Next-ROCMFP4_STRIX_LEAN-GGUF

*The profile this card describes was removed on 2026-11-05; the section stays as the record of
what the vendor said about that engine build, which still serves nothing here.*

The card documents the root cause of the output-integrity incidents we have been seeing.

**The bug, quoted.** "Earlier agent sessions with this quant showed output-integrity incidents
(reasoning breaking mid-sentence, digit loss inside hex/number runs, malformed tool calls,
premature stops). Root cause: a runtime bug in our fork, not the quant. The qwen4exp conv-history
writer restored the GDN conv state and the PLE history from never-written ring slots after every
speculative rollback." Fixed by patch `0012` (`qwen4exp-conv-ring-slots`); with the fix the draft
acceptance goes from ~0.74 to 0.91-0.95.

That is the same family as our two deaths of 2026-10-22/23 — `Model stream ended after a tool
result without visible progress` — and it points at the engine build, not at the client and not at
the network.

**Recommended production line, quoted.**

```
llama-server -m ...ROCmFP2...-00001-of-00002.gguf -md Qwen3.8-Flash-Next-MTP-Q8_0.gguf \
  --spec-type draft-mtp --spec-draft-ngl all \
  --spec-draft-n-max 6 --spec-draft-p-min 0.75 --spec-draft-p-split 0.10 \
  -ngl 999 -fa on --jinja -c 131072 -b 2048 --ubatch-size 512 -fit off \
  --ple-disk --ple-cache-mib 4096 --no-mmap \
  --cache-type-k q5_1 --cache-type-v q5_1 --threads 16
```

Differences from our unit worth acting on: the card measures with `--cache-type-k/v q5_1` where we
use `q8_0`, adds `--spec-draft-p-split 0.10` and `--spec-draft-ngl all`, and uses `-fit off`.
`n_max 6` matches us; 8 regresses.

**mmap.** For the LEAN base the card says keep mmap on, because `--no-mmap` runs out of memory
through the cgroup with nothing in the log. Our unit runs the ple-disk 64 GB configuration, where
`--no-mmap` is the measured choice, so the two statements are not in conflict — but the base
configuration is not ours.

## What this means for the project

Both cards say the same thing in different words: the engine build matters more than any client
setting. A rebuild to a ROCmFPX that carries patch `0012` and exposes `--reasoning` and
`--spec-mtp-strict-qwen` would give the reasoning switch for ornith and the rollback fix for every GGUF profile,
which is where our unexplained failures live. Until then the honest statement is that the profiles
run on an older build, and the assbench results of 2026-10-23 were taken on it.
