# Changelog

## Unreleased

### Fixed

- **The verify phase reported two differences that were not on the machine.** `ornith:--spec-mtp-strict-qwen`
  asked for a flag the reference unit deliberately omits: `deploy/profiles/ornith.service` records the
  2026-11-12 measurement (16% of prefill, 1,036 against 1,241 tok/s at 9,916 tokens, for ~3% of decode), so
  the check now asserts the MTP pair is **absent** — re-adding it without a number that pays for the prefill
  fails there. The `--reasoning` engine check was a false negative of `set -o pipefail`: `grep -q` closes the
  pipe on its first match, podman dies of SIGPIPE and the pipeline reports failure on a machine whose engine
  does carry the flag (measured 2026-12-13: **rc=141** piped, **rc=0** with the help captured first). The help
  is captured before the grep. With both corrected the phase answers "this machine matches the reference".
- **A client that sends a tool catalog and `response_format` together no longer gets a 400.** The
  engine builds one grammar for the two, the lazy path leaves the root rule empty and the whole
  request is refused with `400 Failed to initialize samplers: failed to parse grammar`
  (llama.cpp#31342; the fix in #31637 is still open and covers `qwen3-coder`, `ministral3` and
  `deepseek` only, not the `Content-only` format the `nemotron` profile uses). Measured 2026-12-13 on
  this host: **one** tool alone answers, `response_format` alone answers, the two together 400 —
  the catalog's size has nothing to do with it. The gateway now drops `response_format` when the
  request carries a non-empty `tools` list, which fixes every client at once (AgentBridge, Qwen Code,
  the benchmarks) instead of each one on its own. Requests without tools, and requests without a
  declared length, are forwarded untouched; `tools/superfast-gateway.py` and its self-test carry the
  case, and the installer's verify phase fails on a gateway copy that lacks the rewrite.
  It cost the 04:00 scheduled podcast on the AgentBridge machine: the first model call was refused,
  no episode was produced, and the publisher that reacts to the file never fired.
- **A profile left `failed` no longer poisons every later request.** In `mode auto`, when the engine
  was down and the requested profile was not the one "loading", the gateway answered **503 at once**
  instead of starting it: measured 2026-12-10, one failed `ornith122` load made the next request for
  `nemotron` come back 503 in 0 s with no model loaded at all. `decide()` now starts the requested
  profile whenever nothing serves, and the same three-hop test (nemotron → 122B → nemotron) answers
  200 / 502 / **200**, where it used to answer 200 / 502 / 503.
- **`--no-mmap` does not rescue the 122B**, and the unit does not carry it: with it the load still
  died at the warm-up with `vk::DeviceLostError` after another profile had run. Four hypotheses have
  now been measured and excluded — the concat-transpose patch, the auto-fit, the page cache and mmap
  — so the remaining statement is the one the evidence supports: this profile loads only on a host
  that has just booted.

### Fixed

- **The 122B loads again: two flags, both measured.** Since the Vulkan
  concat-transpose patch was switched on in the units, `ornith122` never came
  up: with `GGML_VK_CONCAT_TRANSPOSE=1` the load froze at `fitting params to
  device memory` (GTT 0) or, with the fit off, at 5 GiB of GTT inside
  `ttm_bo_lru_cursor_next`, the process unkillable in state `D` and its GTT
  held until a reboot. With llama.cpp's auto-fit left on, the engine instead
  loaded and died on the first decode after 400 s with `vk::DeviceLostError`
  (`amdgpu_gem_va_update_vm: Couldn't update BO_VA (-12)`), because the fit had
  reserved the whole pool. The profile now runs **without the variable** and
  with **`-fit off`** in both the unit and the vision drop-in: ready in 340 s,
  22.5 t/s decode, 262K context, f16 KV and the projector all intact. Italian
  checked in both modes (8 s and 13 s for ~120 words, no errors). The unit
  carries the reasoning as a comment; the remedy for a wedge stays the reboot,
  because `mem_info_gtt_used` reads 0 while the pool is still held.

### Added

- **A fourth profile: Inkling-2-Mini, on an engine the fork does not have.**
  `thinkingmachines/Inkling-2-Mini` is a 26.4B looped mixture-of-experts (3.4B
  active, ~5.4B per token because the middle 12 of its 24 layers run three
  times), and its `inkling2_loop` architecture reached llama.cpp only on
  2026-11-20 — after the `strix-nebulosa` snapshot the other GGUF profiles are
  built from. The `inkling` unit therefore runs the upstream Vulkan image
  `ghcr.io/ggml-org/llama.cpp:server-vulkan` (build 12648), which carries the
  architecture and `--spec-type draft-dspark`; nothing in the unit needs patch
  0012. Weights are `ggml-org/Inkling-2-Mini-GGUF` IQ4_NL (17,627,940,768 B,
  SHA-256 `cbdf3fa9…81af4` — the quant ggml-org's own command uses, and at 4.3
  bits per weight the closest to the vendor checkpoint's NVFP4/MXFP8 mix) plus
  the Q8_0 projector (345,910,944 B). Served context is 262,144 of the
  1,048,576 the model holds — the vendor's cap for this hardware class, and the
  only window that survives the harness. Measured on 2026-11-28: 512K opens and
  answers small prompts, but Qwen Code's ~132k-token context makes the Vulkan
  backend flood `Failed to allocate pinned memory` and the slot never
  progresses; 1M opens and answers text, but a text-then-image turn kills
  llama.cpp (`GGML_ASSERT ... "tensor not allocated"` in `update_prompt_cache`,
  exit 139). The window costs ~40 KiB of KV per token — 26.3 GiB at 262,144,
  36.3 at 512K, 56.4 at 1M — and the projector adds 478 MiB; the rule that
  decides whether a profile with vision fits is in `docs/VISION.md`.
  Sampling is Unsloth's llama.cpp recipe for this model — `--temp 1.0 --top-p
  1.0 --top-k 0 --min-p 0.0` — which agrees with the repository's
  `generation_config.json` (temperature 1.0, no other sampler); the card
  publishes none. `--reasoning on --reasoning-effort high` is the template's
  own default (0.9); `off` maps to 0.0, which the card warns does not fully
  stop the trace. The profile is in the switch, the TUI, the GNOME panel and
  the installer's default set, and carries a vision drop-in. Its 30 GB entry in
  the image-generator gate is the one estimate in that table, to be replaced by
  the measured footprint at the first load. The DSpark drafter is not fetched
  yet: as with the ornith MTP head, it waits for a decode number that pays for
  its prefill. Benchmarks: PipelineScore **82.7** (MAINLINE) — code 100, reason
  80, tool use 87.5, RAG 100, speed 29.1 — and MultiPL-E **94/158** at
  `--reasoning-effort low`, which is the setting the unit now ships. The same
  run at the template default (effort high) passed only **71/158**, with 50
  answers cut at the 2,048-token cap against 7 at low, and a median of 1,258
  generated tokens against 497: the high arm was measuring the budget, not the
  model. Effort low also halves the time, 17.2 s per task against 43.2.

- **A fifth profile: Nemotron-3.5-Super-VL-120B-A12B, on its own engine image.**
  The model had been measured on this machine since 2026-11-07 as a *reference*
  and had no profile: it ran from a hand-written script on port 8755. It is now
  first class — unit, vision drop-in, downloader entry, switch, TUI, GNOME
  panel — and still optional in the installer, because its checkpoint is 66 GB
  (`PROFILES="... nemotron"`). Weights are unsloth's `UD-Q3_K_XL` (three
  shards, 65.8 GB) plus the Q8_0 MTP head from ggml-org's GGUF repository and
  the BF16 projector; every file carries its SHA-256 in `download-weights.sh`,
  and the three shards, the head and the projector were all re-hashed here
  before being pinned. Sampling is the vendor's text recipe from the card's
  "Recommended Sampling" row — temperature 1.0, top_p 0.95 — and the card's
  vision recipe (temperature 0.6) is written in the unit, because a server
  default cannot be both. Reasoning is a template variable here, not an effort
  level: `--chat-template-kwargs '{"enable_thinking": true}'` is the "on" level
  and `medium_effort` the cheaper one the card documents. Served context is
  131,072 of the 1M the card declares: a 950k-token prompt was measured at
  91 t/s prefill, i.e. 2.9 hours before the first generated token. Measured
  after the first load: 69 GB of GTT, 30.1 t/s decode on prose and 35.2 on
  code with the MTP head (draft acceptance 0.75), prefill ~86 t/s. The engine
  image `localhost/superfast-vk:nemotron` is the mainline build that carries
  `nemotron_h_moe`; the fork's patch0012 snapshot predates the architecture.

- **The 122B reads images, from a projector its quant repository does not
  ship.** `ornith122` was the only profile without vision, and not for memory
  reasons — it is 75 GB resident and leaves about 45 GB of the 124 GB pool, and
  the encoder is 870 MiB. The cause was the quant itself:
  `prithivMLmods/Ornith-1.5-122B-MXFP4_MOE-MTP` carries no `mmproj`, so there was
  nothing to load and no drop-in to load it with. The base model's own GGUF
  repository has one, `ornith-ai/Ornith-1.5-122B-GGUF` →
  `mmproj-Ornith-1.5-122B-BF16.gguf` (912,263,200 B, SHA-256
  `dba9e757…734a7`), and it is now fetched by `download-weights.sh` with the
  profile, staged as `ornith122.service.vision.conf`, installed active by the
  setup like the other two, and listed in `VISION_CAPABLE` so
  `superfast-switch vision status` reports `supported=yes` and the panel switch
  works on it. Measured on the reference machine on 2026-11-12: the engine
  logged `loaded multimodal model` and transcribed a rendered page containing a
  random code exactly (`R7QM-4821-ZX`) in 5 s with a 280-token prompt; the
  profile keeps its 262,144-token window and its MTP speculation. The client
  entries that declare `vision: true` now cover all three profiles.

- **A MultiPL-E run can be repeated from the repository, and it refuses to
  measure the wrong model.** The harness (`benchmarks/multipl-e/run.py`) and the
  158 `humaneval-cs` rows (`benchmarks/multipl-e/multipl_e_cs.jsonl`, rebuilt
  from the Hugging Face datasets server by `tools/fetch-multipl-e.py`, matching
  the archive name for name) are now versioned; the runner takes
  `--max-tokens` (512 for the October records, 2048 for the published table),
  reads the API key from `MPE_KEY` instead of carrying it, and takes the dotnet
  path and target framework from `MPE_DOTNET`/`MPE_TFM` — the host has the 10.0
  SDK, so `net8.0` built but could not run. The guard is the point: it asks
  `/v1/models` before the first task and every 25, aborts on a mismatch, and
  writes `served` into every row. `tools/bench-guard.sh` is the same check for
  harnesses we do not own (`ps-bench`). The check exists because the gateway
  serves the loaded profile and ignores the `model` field: the archived
  `halogen-qwen3.8-27b.jsonl` holds gemma's answers. The control run that
  followed — 35B, 512 tokens, 2026-11-12 — passed **71 of 158 against the
  archive's 70** (McNemar χ² 0.00) while only 53 tasks passed in both, because
  the engine gained `--reasoning on` and MTP since October; its record is
  `benchmarks/multipl-e/ornith-1.5-35b-a3b-512-20261112.jsonl`.

- **`docs/PREFILL.md` records the prefill measurements**, the flag sweep behind
  the KV decision, the head-width arithmetic that decides whether the upstream
  Vulkan fixes pay, and the exact branches and commits of the two we did not
  port — with the reason, so the decision can be revisited on numbers instead
  of re-researched.

- **Two of the upstream Vulkan prefill fixes are ported, measured, and enabled in
  the units.** The delta-net concat transpose (`1440613`) and the fused silu/mul
  (`ed809a4`) from `Nathanw1014/llama.cpp` were adapted to our tree — the concat
  dispatch there extends helpers (`ggml_vk_concat_*`) ours does not have — and
  built as `localhost/superfast-vk:prefill`, now tagged `patch0012` with the old
  image kept as `patch0012-base`. The change is
  `deploy/patches/vulkan-prefill-20261112.patch`, with the build recipe beside
  it, and the concat path sits behind `GGML_VK_CONCAT_TRANSPOSE=1`, which the
  four profile files now pass. On the 35B, cold cache, one binary, 96K window:
  1,199 → 1,243 tok/s at 9,916 tokens (+3.7%), 995 → 1,025 at 39,617 (+3.0%),
  823 → 831 at 64,016 (+1.0%). On the production configuration — 262K window,
  MTP, vision, gateway, the same unit restarted with and without the variable —
  the gain is +2.4% at 9,916, +1.5% at 39,617 and **0% at 64,016**. Generated
  text is byte-identical (375 bytes, same 16 lines at temperature 0). `mmid-scale-epilogue` is not
  ported — it needs the `mmid-rowlists` prepass our tree lacks — and
  `fa-f16-kv-contig` is for head-dim 128 models.

- **The window stays at 262,144, because halving it buys nothing.** Tested on the
  same unit restarted with `-c 131072`: 1,045 / 906 / 745 tok/s at 9,916 / 39,617
  / 64,016 tokens against 1,040 / 897 / 726 with 262,144 — the same within
  noise, for about 3 GiB less memory. The window is the one resource this
  machine exists to provide (a conversation, the tool definitions and the files
  an agent is editing), so the change was reverted: there is no speed to trade
  it for. This also corrects a wrong conclusion from earlier the same day — the
  12% prefill gap I had attributed to the window is the difference between the
  test container and the production unit, and which of the unit's other flags
  owns it is not measured yet.

- **`docs/UPSTREAM.md` is the register of everything the machine is pinned to**
  or was measured against: engine source commit and image digest, Mesa and
  kernel versions, the headless client, the benchmark dataset, and the seven
  external projects we evaluated — the Vulkan patch set, the NPU burst pipeline,
  FastFlowLM, Lemonade, the two setup guides and the NPU offload proof of
  concept — each with the state it was in on 2026-11-12 and the one change that
  would make it worth adopting. The last section is the loop to check it, so a
  future review is a comparison and not a new investigation.

### Changed

- **Decode was measured on every lever the engine offers, and it stays at about
  72 tok/s.** On one image and a 256-token code generation: no speculation
  68.8-73.2 tok/s; `--spec-type draft-mtp` 75.1 with `n-max 2` (+3%) and 77.0
  with `n-max 1` (+5%), both costing 15-16% of prefill; `ngram-simple` 64.0
  (**−7%**) and `ngram-mod` 69.0 (0%), the one lever with no memory cost and no
  gain on a fresh generation, because ngram copies repeated text and there is
  none. A separate draft model would need Ornith's vocabulary and the small
  models here do not share it. So the day's gains are all on prefill, and decode
  is the model's ceiling on this hardware.

- **Two client traps confirmed by the functional check.** A corrupt image
  returns HTTP 400 (`failed to decode image bytes` in the engine log) rather
  than a slow answer, so a vision failure points at the payload first; and
  `--reasoning on` with a small `max_tokens` returns an empty `content` because
  the budget goes to the reasoning channel — a one-word probe with 16 tokens
  came back empty and looked like a broken model. Clients either disable
  thinking through `chat_template_kwargs` or budget for both.

- **The driver the engine uses is in the image, and a newer Mesa changes
  nothing.** `llama-server` runs with the image's own Vulkan loader and driver —
  `mesa-vulkan-drivers 25.3.6-3.fc43` — not the host's 26.1.8, so `dnf update` on
  the host never touched it. Getting a newer driver in is also a trap: the
  Dockerfile copies the builder's whole `/usr` into the runtime stage, and that
  copy carries `/usr/lib/os-release` and the rpm database, so the runtime stage
  becomes the builder's release and an update there finds nothing (measured
  twice, before and after the copy, both reporting 25.3.6-3.fc43). Rebuilt with
  both stages on `fedora:44` and Mesa **26.2.6**: 1,237 / 1,023 / 850 tok/s at
  9,910 / 39,611 / 64,010 tokens against 1,245 / 1,026 / 843 — **neutral on all
  three**, so the image was left alone and the rebuild was deleted after the
  measurement. `runtime/Dockerfile.vulkan` now carries the explanation, so the
  next person bumps both stages instead of one.

- **The prefix cache already covers the agent loop, and `--cache-reuse` adds
  nothing.** Measured on the production engine with a 72,016-token prompt: cold
  90.9 s, the same prompt plus one line **1.5 s**, and the same text with its
  first 2,000 sentences removed (a compacted conversation) **7.8 s** — 54,023
  tokens re-prefilled from the checkpoint at an effective 6,891 tok/s.
  `--cache-reuse 256` gives 7.8 s as well, so it stays off. The expensive case is
  the cold one, once per issue.

- **The two large models do not fit together, and a second 70 GB load needs a
  pause.** The 35B (25 GB) and the 122B (70 GB) against a 124 GB pool give
  `vk::DeviceLostError` on the second allocation, so measuring one means stopping
  the other; and a load started immediately after removing the previous
  container fails the same way until the GPU memory comes back — the 122B with
  MTP, the concat patch and vision came up in 60 s once it had the machine to
  itself, which also says the 122B profile is healthy. Measured on the 122B
  without MTP: 382 tok/s prefill at 9,916 tokens and 19.0 tok/s decode, against
  the 20.4 tok/s the project recorded, so the flags stay there: their measured
  decode gain (+23-40%) pays for the same prefill cost that made them a loss on
  the 35B.

- **The 35B drops the MTP flags: they cost 16% of prefill and return 3% of
  decode.** Measured on one image and one prompt, cold cache: without them
  1,241 tok/s prefill and 73.2 tok/s decode; with `--spec-type draft-mtp
  --spec-draft-n-max 2 --spec-draft-p-min 0.6`, 1,036 and 75.1; with `n-max 1`,
  1,049 and 77.0. The pair is a net loss on this runtime and the draft depth
  does not change it. On the production unit that is **1,245 / 1,026 / 843 tok/s**
  at 9,916 / 39,617 / 64,016 tokens, against 1,040 / 897 / 726 with the flags —
  +20% / +14% / +16%. The 122B keeps them, because there the measured decode
  gain is +25-40% and pays for the prefill. This is also the cause of the
  10-15% gap between the test container and the production unit that I had
  wrongly attributed to the context window.

- **The build applies `deploy/patches/` itself, and its self-check no longer
  lies.** Two defects in `build-vulkan-image.sh`: the patch series lived outside
  the script, so a rebuild from a fresh clone produced an engine without them
  (and the local changes were wiped by `git reset --hard`), and `has_patch0012`
  piped `podman run` into `grep -q` under `set -o pipefail` — `grep` exits on the
  first match, the producer takes SIGPIPE, and the pipeline reports failure, so
  two good images were declared broken. The script now applies every
  `patches/*.patch` after the clone (recognising an already-patched tree) and
  tests the help text with a `case` instead of a pipe.

- **The tiled concat path is confirmed to run.** A temporary instrumented build
  printed five selections per request, on `src0 3x8192` / `src1 2x8192`
  (strides 32768/4/4) — the delta-net conv-state concat. So the +2.4% is the
  patch, not a branch that never executes. The instrumentation was not kept;
  `deploy/patches/README.md` records the result and the shapes.

- **The engine source commit is not on the remote any more.** Production runs
  `502e810`, which `git fetch` from `pugant/strix-nebulosa` no longer returns:
  the branch tip is `ad1ccf5` and its `rocmfpx/` is empty, so
  `build-vulkan-image.sh` on a fresh machine would "build from 8.0K" of source.
  A rebuild now needs a copy of `~/.cache/strix-nebulosa` or the published
  image. Recorded in `docs/UPSTREAM.md`; the local changes on top of it live in
  `deploy/patches/`.

- **The 122B ships the f16 KV cache, because the quantized one costs a quarter
  of the prefill.** The vendor recommends q8_0 for this model and it buys back
  about 3 GiB of the 262K window, which is why the profile shipped it. Measured
  on 2026-11-12, on a 60,016-token prompt with a cold cache: 272.6 s with q8_0
  against 224.1 s with f16, 220 against 268 t/s (+22%); the same comparison on
  the 35B gives 619 against 831 t/s. The project's own PipelineScore rows also
  put f16 ahead on quality, 84.0 against 81.9, with reasoning 80 against 90. It
  costs decode, 22.2 against 23.5 t/s, and ~3 GiB of the 45 GiB this profile
  leaves free. Nothing else about the profile changed: same window, same MTP
  speculation, same vision drop-in. The flag sweep behind the decision — batch
  size, explicit Flash Attention, the KV type — is in `docs/FLAGS.md`, and the
  two flags that look free are worth nothing: FA `auto` is already on and
  `-ub 512` is the best of the three sizes tried.

- **The project is MIT-licensed.** `LICENSE.md` was a Peonist End User License
  Agreement covering an engine binary that no longer ships; it is now the plain
  MIT text, copyright Andrea Bruno, and it covers everything in this repository
  — installer, profile units, tools, panel, benchmark harnesses and docs. Model
  weights keep their authors' licenses and the components inside the container
  images keep theirs (`THIRD-PARTY-NOTICES.md`); neither is covered by the MIT
  grant. The README badge and License section say the same in one place.

- **MultiPL-E is re-measured at a 2,048-token budget, and the 512-token table is
  withdrawn.** The 512 was our own setting, not the benchmark's: MultiPL-E's
  `automodel_vllm.py` takes `max_tokens` as a request parameter and prescribes
  nothing. Counting the answers that ended exactly at the old cap showed what it
  cost — 56 of the 35B's 91 failures, 140 of dense's 147 and 55 of GLM's 86 — so
  every model still on the machine was run again at 2,048 with its own card
  sampling: **Nemotron 95, gemma 90, ornith-1.5-122b 85, ornith-1.5-35b-a3b 83**
  of 158, with three answers in 632 reaching the ceiling. The rows produced under
  the withdrawn budget (dense, flash, GLM) leave the table; their PipelineScore
  rows stay, because that benchmark was not affected. The README's claim that
  "coding quality is not measured here yet" contradicted the section above it and
  is replaced by what is actually measured.

- **Nemotron is measured and served from the 65.8 GB quant, not the 88.6 GB one.**
  `UD-Q3_K_XL` against `UD-Q4_K_XL` on the same bench: **96 against 95 passed**,
  154 against 150 compiled, seven tasks gained and six lost — no degradation outside
  the noise — while decode went from 25.5 to 29.7 t/s and 23 GB of weights left the
  disk. The per-task median stays at 6.2 s because MultiPL-E pays a fresh prefill
  every task. The PipelineScore rows stay the larger quant's: the smaller one has not
  been scored there.

- **MultiPL-E now reports each model at its best reasoning setting, and that is not
  the same setting for all of them.** With the reasoning channel open the 35B goes from
  66 to **96** of 158 (1.9× the time), the 122B from 85 to **94** (2.7×), Nemotron from
  95 to **97** (4.4×); gemma is the only one that loses, 12 of 20 down to 7. So the
  earlier table, pinned to thinking off for everyone, was measuring the switch: it hid
  30 tasks on the 35B and 9 on the 122B.

  The 35B's "off" number moved from 83 to 66 in the process, and the reason is not the
  sampling: 83 was measured through the stale vision drop-in, which ran the ROCmFPX image
  without MTP, while 66 and 96 come from the Vulkan engine the profile ships. Same
  weights, same sampling, same budget, two engines — 17 tasks apart. That is a larger
  effect than any sampling choice measured here, and it is why the unit and its drop-in
  are now generated from the same repository file.

### Removed

- **The `dense` profile and the halogen engine it ran on are gone, and every
  profile this repository ships now runs llama.cpp.** Qwen3.8-27B leaves the
  installer (the default `PROFILES` is `gemma ornith ornith122 small`, so a
  command that still names `dense` asks for a profile that no longer exists),
  `deploy/profiles/` (its `dense.service` is deleted), `superfast-switch` (the
  profile list, the unit map and the `qwen3.8-27b` alias), the TUI,
  `superfast-recover` and the GNOME panel.
  `docker-compose.yml` and `deploy/entrypoint.sh` — the two files that carried
  the engine's `HALOGEN_*` environment — are deleted, and so is
  `docs/QUANT.md`, which described that checkpoint's quantization. Its 35.9 GB
  checkpoint and its tokenizer directory are deleted from the reference host:
  `~/superfast-models` is gone. The image was
  `ghcr.io/peonist-ai/halogen:0.1.3`, a third engine image that this repository
  did not build, and it is no longer pulled. The README, `docs/FLAGS.md`,
  `docs/VISION.md`, the plain guide, the weights table, the client examples and
  the installer failure template are rewritten around what remains: `gemma`
  (Gemma-4-26B-A4B, ROCmFPX), `ornith` (Ornith-1.5-35B-A3B, Vulkan) and
  `ornith122` (Ornith-1.5-122B, Vulkan), plus the `small` orchestrator and the
  optional `deepseek`. There is no `HALOGEN_*` variable any more: both
  remaining engines are llama.cpp, a Vulkan build and `llama-rocmfpx:7.2.4`,
  and their settings are the flags in the units.

  Why it left, measured: it is the only profile in either benchmark table that
  won nothing. On PipelineScore it scores 85.9 — second, behind the 35B and at
  about twice that model's memory — and on MultiPL-E it is last at 11 of 158,
  a number that measures a format failure rather than capacity, because 140 of
  its 158 answers ran into the 512-token budget writing a whole program. It was
  also the only profile whose repository carries no vision projector, so it
  could not read an image at all, and the only one that needed an engine image
  of its own. Both rows stay in the README, in italics and marked removed, next
  to that reasoning.

- **The 125B flash profile is gone, and `ornith122` is the largest profile the
  machine serves.** Qwen3.8-Flash-Next leaves the installer (the default
  `PROFILES` no longer offers it), `deploy/profiles/` (its four unit templates
  are deleted), `superfast-switch` (the profile list, the unit map and the
  `qwen3.8-flash-next` alias), `superfast-recover`, the GNOME panel's profile
  list and the `superfast-download@flash` unit. Its 224 GB of weights are
  deleted from the reference host: `~/ple-models` (103 GB, the GGUF the unit
  mounted) and `~/superfast-flash` (121 GB, the dead `.hgn` checkpoint of the
  engine it used before 2026-10-20) — disk use went from 535 GB to 311 GB.
  The README, `docs/FLAGS.md`, `docs/VISION.md`, the plain guide, the flash
  weights table and the client examples now describe Ornith-1.5-122B (122B in
  total, 124.6 B measured, 25.0/28.2 t/s, 69.7 GB on disk, 75 GB resident) as
  the flagship, and the published PipelineScore and MultiPL-E tables no longer
  carry the flash rows: those figures were measured on a profile that this
  machine can no longer serve. Every client configuration drops its
  `qwen3.8-flash-next` entries — Qwen Code on Windows and on the host, PI
  (`superfast` and `superfast-remote`), OpenCode, whose global default moves to
  `superfast-lan/ornith-1.5-35b-a3b`, and the dsh profile.

- **`VULKAN_FLASH` is now `VULKAN_ENGINE`.** The variable builds the Vulkan
  engine that serves `ornith` and `ornith122`; the old name is still read, so an
  existing invocation keeps working.

### Added

- **Gemma comes up with vision on a fresh install.** `VISION_DEFAULT` has
  defaulted to 1 since the drop-ins were added, so `setup-fedora.sh` installs
  the vision drop-in active for gemma, ornith and flash; the file headers and
  the table in `deploy/profiles/README.md` claimed the opposite — staged
  inactive, a text-only machine — and were corrected. The reference machine
  still had gemma's drop-in staged but never installed: installed on
  2026-10-21, and the staged copy of flash's drop-in was refreshed so
  `superfast-switch vision on` no longer drops `-ub 128` and the q8_0 KV cache.

- **Flash spends 16 GB less on the same 262144-token window.** The unit now
  ships `-ctk q8_0 -ctv q8_0 -fa on`, `-ub 128` and `--parallel 1` (the slot
  flag was missing from the ple-disk unit while every other GGUF unit already
  had it). Measured after the restart: GTT 97,2 → 81,1 GB, available RAM
  31 → 45 GB, `n_slots = 1`, decode 34,5 t/s on a 512-token probe. The reason
  is the crash of 2026-10-21: with an f16 cache the window alone reserved
  ~45 GB, and a prompt-checkpoint copy then failed with `Not enough memory for
  command submission`, taking the Vulkan device and the engine with it.

- **The image generator tops out at 1536 × 1536.** Measured with `ornith`
  loaded: a 1536 render returns in 138.8 s with a 6.9 MB image, while
  2048 × 2048 never returns — after 385 s the connection drops with no image
  and `sd-server` restarts, on a machine with 91 GB free, so it is the
  resolution and not memory. `IMAGE_PEAK_2K_GB=32` stays in the switch as a
  declared value that was never measured; the README no longer promises 2K.

- **Flash has vision again.** The STRIX_LEAN quant ships no projector, so the
  profile starts text-only; `superfast-switch vision on` now copies
  `deploy/profiles/superfast-flash-vk.service.vision.conf` into the unit, which
  adds `--mmproj /models/mmproj-Flash-Next-F16.gguf` (from
  `unsloth/Qwen3.8-Flash-Next-GGUF`, 904 MB) and restarts it. Verified on a real
  screenshot: the model read the panel menu labels back. The downloader fetches
  the projector with the flash weights and the installer stages the drop-in.

- **The profile can follow the client's `model` field, when and only when the
  engine is idle.** `superfast-switch mode auto` — also in the TUI and in the
  GNOME panel — makes the gateway read the request body, map the id to a
  profile with an alias table in the switch, and switch only from an idle
  engine: on halogen `busy:false` and `queued:0`, on llama.cpp no slot with
  `is_processing`. While a request is running it answers `409` with `active`,
  `requested`, `state` and `retry_after` and touches nothing, because a switch
  mid-session costs a full reload and drops the prompt cache. `pinned` is the
  default, and a manual `use` returns to it. Checked against a stub engine and
  a stub switch: 11 cases, including busy, queued, an unknown model (forwarded,
  not switched), the request that names the loaded profile, and a bad key.

### Changed

- **The two container images live in the project's package.** They are pushed
  as `ghcr.io/graphene-lab/ryzen-ai-max-395-superfast:flash-vk-1` (2.41 GB) and
  `:image-1` (552 MB), next to the runtime's `:llama-rocmfpx-1`, so every
  artifact of this repository sits under one name. The package is public, and
  both tags were pulled after a `podman logout` to prove it needs no
  credentials. The installer pulls them and tags them as
  `localhost/superfast-flash-vk:1` and `localhost/superfast-image:1`, building
  only when the pull fails.

- **The flash profile runs on llama.cpp Vulkan with the PLE table on disk.**
  Measured head to head on the same 512-token prompt: 33.0 t/s warm against
  31.93 for halogen, with a peak of 50.3 GB instead of 98.2 GiB resident. The
  GGUF ships no vision projector, so flash is text only; halogen and its vision
  drop-in are kept as `.halogen` for rollback, and the vision toggle no longer
  lists flash. The installer still ships halogen until the Vulkan image can be
  built from the repository.

- **The flash pool is 655360 positions, one step below the largest that starts**
  (it was 786432 until today). The pool is the only part of the engine's footprint
  a host can give back — the 68.0 GiB of pinned weights and the 12.3 GiB of
  working memory are fixed — and at 786432 the engine left the rest of the system
  about 13 GiB to live on. A host that had been running for a few hours then
  filled its page cache and its zram swap, the pool reservation consumed the last
  of the engine's contiguous 2 MiB blocks (59–80 left, 120–160 MiB), and the
  engine stalled for minutes at a time while a request was in flight. The
  container's 180 s watchdog reads that stall as a dead engine, so it killed the
  process, systemd restarted it, and the restart began with less room than the one
  before: 28 kills and 33 starts in one day, with the machine serving almost
  nothing while it looped. Measured with the pool one step down, same machine:
  footprint 101.8 → 98.2 GiB, contiguous blocks left after the reservation
  5559–5604 (11.1 GiB) → 8442 (16.5 GiB), memory left for everything else
  13.5 → 16.9 GiB, and a chat answered in 1.3 s. Changed in the flash unit and in
  its vision drop-in, which mirrors the same ExecStart.

- **The prompt cache keeps 32 conversations, not 64.** Each entry is ~111 MiB, so
  64 was 7.2 GiB of the host's headroom and 32 is 3.5 GiB. At startup the
  footprint is identical either way — the entries are not preallocated, which was
  measured — but the allowance is what a fleet of conversations can claim under
  load, and on a machine holding 98.2 GiB of 124 the difference decides what the
  host has left. The value was 64 in this release for resume speed; the pool
  change above pays for that same headroom, so the two are back in balance. The
  unit, its vision drop-in (which mirrors the same ExecStart), `docs/FLAGS.md` and
  `deploy/profiles/README.md` all carry 32.

- **Vision is now on by default.** The setup installs the vision drop-in active
  for `flash` and `gemma`, so a fresh machine comes up able to read images for
  the models that carry an encoder. Set `VISION_DEFAULT=0` at setup for the old
  text-only default. `superfast-switch vision on|off` still changes it per
  profile, and the rollback when the engine cannot come back with the tower is
  unchanged. The README client-config example now shows `"vision": true` (with
  `"agent": true`) so a Qwen Code client sends image content to the model
  directly.

- **Flash prompt-cache allowance raised from 32 to 64 entries.** A live read of
  `/cache` on the host showed the cache working (≈80% hit rate, 922M prompt
  tokens saved) but cycling hard — `evicted` ≈ `stores` — so a conversation
  resumed after a pause often found its entry already evicted by other
  conversations/subagents and re-prefilled its whole history: the multi-minute
  latency on resume. The cache is LRU and never time-expiring, so there is no
  idle timeout to lengthen; the lever is the entry count. 64 keeps ~12
  conversations resident instead of ~6, at ~7.2 GiB (111 MiB each), inside the
  host's headroom. Applied in the flash unit, the vision drop-in, and the docs.

### Added

- **`tools/superfast-recover.sh`, and `superfast-switch recover`.** When the
  engine stalls because the host has no contiguous memory left, this hands it back
  without rebooting: it stops the profile, drops the page cache and compacts
  memory — the two things the kernel needs to give the 2 MiB blocks back — starts
  the profile again, and reports the headroom the engine then finds. Measured on
  the reference host: the free 2 MiB blocks went from 16 to 537 before the restart,
  and the engine came up with `0 compaction stalls` and served. It says so plainly
  if the engine still does not come up, in which case the answer is a host reboot.
  The installer puts it in `~/.local/bin` (the profiles phase refreshes it), and it
  is listed in the README's recovery section.

- **`tools/superfast-reclaim.sh`, the root helper that makes `recover`
  passwordless.** The two writes `recover` needs are under `/proc/sys/vm`, so
  they need root. The setup now installs a root-owned script that does exactly
  those two writes and takes no arguments, plus a sudoers rule
  (`/etc/sudoers.d/superfast-reclaim`) that allows that one script and nothing
  else. Arguments are forbidden with `""`, because a rule that let them through
  would be a rule that can run anything. The rule is validated with `visudo -c`
  before it is installed, since a broken file in `/etc/sudoers.d` can lock
  everyone out of sudo. If either step fails, the setup carries on: `recover`
  still works, it just asks for the password.

- **Vision, as an opt-in per-profile toggle.** The flash and gemma models can
  read images: the Flash-Next engine carries a vision tower
  (`HALOGEN_VISION_TOWER`) and the gemma runtime takes a projector
  (`--mmproj`). Both files are now downloaded at setup with the profile
  (verified against the Hugging Face SHA-256), but **not loaded by default** —
  the machine still comes up text-only. `superfast-switch vision on|off`
  activates or removes a systemd drop-in (staged in
  `~/.config/superfast/vision/`, moved into the unit's `.d/override.conf`)
  and restarts that profile; `vision on` verifies the engine came back healthy
  with the encoder and rolls back to text-only if it did not, so a tower that
  will not fit the tight flash allocator never leaves the machine down. The
  dense and deepseek profiles have no encoder in their repositories, so the
  toggle is unavailable for them. The GNOME panel menu exposes the same
  control: a switch that is greyed out and off on the text-only profiles,
  on/off on flash and gemma, and insensitive while a restart is in flight.
  Toggling restarts the profile and drops its prompt cache, so it is meant to
  be used between conversations; the cache is keyed on the token prefix, so a
  vision request and a concurrent text chat keep separate entries and do not
  collide, and the text-only bitwise guarantees are unaffected. The gateway is
  unchanged — it relays bytes untouched, so a remote client sends `image_url`
  content through :8741 with the bearer key exactly as it would any request.

- **`docs/VISION.md`, a dedicated vision guide, linked from the README.** It
  explains how the encoder loads at startup, why the memory cost is *not*
  cumulative across profiles, the automatic rollback when the engine cannot
  come back with the tower, the API request format and its `max_pixels` /
  `size_multiple` limits, and how vision behaves with the prompt cache while a
  text chat is in progress — all as measured on the prepared host.

- **README: where the cache is visible, and the two mistakes an OpenAI-compatible client makes
  here.** The prompt-cache section now names the two places the cache is measurable — `GET /cache`
  (counters, `prompt_tokens_saved` first) and the engine's per-request journal line
  (`prompt 6276 (4791 cached), prefill 2.37s`) — and records that the API response carries
  `prompt_tokens_details.cached_tokens` only when the cache served part of the prompt. The
  client-configuration section warns about the two things that stop such a client: `response_format`
  is not implemented and a request carrying it is refused with 400 (`/health` already lists it
  under `not_implemented`), and with a large tool catalog the model sometimes calls a tool class
  by a name that does not exist (`ExcelTool`, `XlsxTool`), which costs one round trip rather than
  the task.

- **`docs/REMOTE-DESKTOP.md`, and an "Accessory tools" section in the README.**
  The second accessory guide configures GNOME Remote Desktop over RDP so the
  graphical desktop is reachable from anywhere, and it records the three facts
  that decide the design: the Funnel cannot carry RDP (it serves only 443, 8443
  and 10000, for clients that speak TLS first, while RDP opens with a plain-text
  negotiation), SSH port forwarding is not available on Fedora (SELinux denies
  the session process every outgoing connection, so `ssh -L` fails on the local
  network too), and the tailnet needs neither. It therefore sets up Remote Login
  — the system instance, which creates a session when you connect and needs
  nobody at the console — gives the service a certificate and its credentials,
  and puts the tailscale interface in a firewall zone of its own so RDP answers
  tailnet members and not the local network. It carries the step that stops
  people (the certificate and key must belong to the user `gnome-remote-desktop`,
  or the daemon starts and never listens, logging `RDP TLS certificate and key
  not yet configured properly`), the checks to run on the machine, and the note
  that a desktop costs GPU time on the same integrated GPU the model uses.
  The README gains an "Accessory tools" section with one short paragraph per
  guide, and the client-configuration section now points at it instead of
  repeating the description. The guide also states what to expect when
  connecting, because the mode authenticates **twice** by design: the
  system-wide password, then the login screen where the user signs in. A client
  that saves the first password therefore still asks for the second, and worse,
  it answers the NLA challenge of the handover instance automatically, which
  refuses credentials it does not have and closes the session as soon as it
  opens — with the `cmdkey /delete` that recovers from it, and the alternative
  that does give a single authentication (autologin on the console plus the
  per-session mode). It records as well why single-user headless is not that
  alternative: its configuration is accepted, but the daemon never opens the
  port without a headless graphical session already running for that user.
- **`docs/REMOTE-ACCESS.md`, a step-by-step guide to reaching the machine from
  outside the network.** The case it covers is the common one: the machine has
  no public IP, because it sits behind a phone hotspot or a router you cannot
  configure, so no port can be forwarded to it and a DNS name has nothing to
  point at. It is written as a general procedure, with placeholders instead of
  any real machine, tailnet or address, and the steps are in the order that
  works the first time: install Tailscale, join the tailnet with a hostname that
  gives a stable address, enable HTTPS certificates in the console, add the
  `funnel` attribute to the policy, expose **only** the key-protected gateway,
  and point a client at `https://<machine>.<tailnet>.ts.net/v1`. It also carries
  the verification that matters (the machine resolves its own name through
  MagicDNS, so the public path has to be tested with `--resolve`) and a short
  section for the three things that can still stop it: a Funnel command that
  prints its reason and then waits, a public DNS record that is not published
  yet, and a network that rewrites DNS answers. The README links to it from the
  client-configuration section, described as an accessory rather than part of
  the local setup.
- **An encrypted-DNS recipe in that guide, and SSH over the same Funnel.** A
  network that intercepts DNS can answer for the Funnel name with something
  wrong, so the guide gives the commands that put the connecting computer on
  DNS-over-HTTPS (Cloudflare for Families, with the `add encryption` lines
  Windows needs for those addresses, `udpfallback=no` so nothing falls back to a
  plain query), the captive-portal exception, how to check the result and how to
  undo it. The guide also documents SSH through the same tunnel: port 22 cannot
  be exposed and a plain SSH client cannot connect, so the machine maps it with
  `--tls-terminated-tcp` — not `--tcp`, which looks right and does not work —
  and the client wraps SSH in TLS with `openssl s_client`, which Git for Windows
  already ships. It closes with the security shape all of this creates: the
  address is public, the API key is the lock, and an SSH mapping should be
  key-only and removed when it is not needed.
- **The README's client section records how to reach a profile two ways.** One
  entry per network, and the remote one needs a distinct `id`: entries are
  identified by `id` and `baseUrl`, while `-m` selects by `id` alone and would
  always find the first, leaving the picker as the only way to the second. The
  engine does not check the model name it receives, which is what makes a
  distinct `id` safe.
- **`UNATTENDED=1` (and `AUTO_REBOOT=1`) for `deploy/setup-fedora.sh`.** The
  installer already had no prompts, but two steps needed a human: the sudo
  password, and the reboot that the kernel memory parameters require — the
  reboot is also what makes the GPU groups effective. Unattended mode refuses
  to wait for anything: it requires passwordless sudo and says how to grant it,
  requires the script to be a file on disk, and when the kernel parameters are
  in place it installs a one-shot system unit
  (`superfast-setup-resume.service`), reboots after 15 s and continues the
  remaining phases at boot (weights, image, engine, profile units, tools),
  disabling itself at the end. `AUTO_REBOOT=1` is the same reboot handling
  without the rest of unattended mode. The script also enables the GNOME
  extension itself when there is a session to talk to, and points at the
  command to re-run when there is not.
- **`SKIP_WEIGHTS=1` and `SKIP_IMAGE=1`**, so a run on a machine that will not
  serve every profile does not fetch 275 GB of checkpoints or pull images it
  cannot use. The downloaders are still installed and enabled, and a skipped
  image is reported rather than silently missing. Both were added to run the
  installer on a Fedora 44 machine with no GPU (inside WSL on the development
  PC), which is what produced the fixes below.
- A **Quick install** section and a badge row at the top of the README, so the
  installer is the first thing a visitor sees.
- **A report path for a stopped installer.** `.github/ISSUE_TEMPLATE/` gains a
  form that asks for the three things that make a report fixable — the phase it
  stopped in, the error under it, and whether it was the half before or after
  the reboot — plus the `installer` label so those reports group together, and
  a `config.yml` that points everything else at the README. The script prints
  the prefilled URL itself from an `ERR` trap when a phase fails, while the log
  is still on screen. The README says plainly what is and is not validated: the
  guided path was run on the reference machine, the unattended path has not had
  its first fresh-host run, and installer breakage is treated as the top
  priority.
- **`superfast-monitor.py`, and the timer that runs it every 30 seconds.** The
  setup script installs it from `tools/`, with the two units in
  `deploy/profiles/`. It reads the engine's loopback `/health` and `/cache`,
  the GPU counters and the memory, and appends one line per sample to
  `~/.local/share/superfast-monitor/samples.jsonl`; `--report 24` prints what
  it collected. It exists because the engine's log says how long each request
  took but not how many were waiting, which is the difference between a slow
  answer and a queued one: `/health`'s `queued` is the field that separates the
  two, and reading its depth over time is what says whether the queue is the
  pool or the profile's slots. Read-only, no API key, and it exits 0
  with a message when no profile is serving, so an idle machine collects no
  failed units.
- **`tools/bench-concurrent.py`, and the measurements behind the shipped pool
  size.** `bench-serving.py` answers which drafter is faster and runs one
  request at a time; it cannot see what happens when several agents share the
  machine, which is the question this box gets asked. The new instrument fires
  N clients at once in two shapes — one whose reservations all fit any pool (so
  only slots can make a client wait) and one that asks for more positions than
  the image-default pool holds — and reports each request's wall clock next to
  the engine's own numbers for it. Making its own requests identifiable in a
  live engine's log took three attempts: counting log-tail lines attributes
  live agents' requests to the benchmark, and tagging with the non-speculative
  `serial` drafter hides the ledger lines entirely, so it fingerprints on a
  distinctive `max_tokens` plus the prompt length each client reports. The
  tables it produced, and the startup measurements they led to, are in the
  README under "Many agents at once".

### Changed

- **The recommended flash answer budget is 16,384, not 32,768.** This is the
  one client value that has to follow the server, and it follows from the pool:
  each request reserves `prompt + max_tokens` positions, so the answer budget
  decides how many long conversations stay resident. Four agents carrying
  150,000 tokens each reserve 665,536 positions with this budget and 731,072
  with 32,768, against a pool of 786,432. The client table, the JSON example
  and the derivation of the two timeout values were all built on the larger
  figure, so all three are updated. The timeouts themselves do not change: a
  smaller budget only makes their worst case smaller, and they are deliberately
  generous.
- **The pool's size is measured now, not argued.** The eight-client runs could
  not settle it: with eight clients against four slots both pools are exceeded
  at once and the slots decide. The shape that separates them is four clients at
  163,199 tokens each — 656K positions of reservations, above the fitted pool
  (524288) and below the shipped one (786432), with four clients against four
  slots so only the pool can matter. Measured 2026-09-13: 57.7 t/s aggregate
  with a warm cache on 786432 against 15.5 t/s on 524288, and the smaller pool
  had to re-prefill two of the four conversations from zero (the requests that
  lost their state paid 130 s of history again, and the four clients' wall
  clocks spread by 155 s instead of being identical). The pool does not show up
  as requests waiting for admission — `queued` never rose above zero in either
  arm — it shows up as conversations that lose their prompt cache, which is
  worth knowing before reading a `queued` of zero as spare capacity.
- **A start that does not complete now says why, in the installer and in the
  switch.** Both wait for `/health`, and both used to give up with one line that
  named a different failure ("engine not healthy in time") and left the cause to
  be worked out from the journal. The cause that matters here is not a slow load:
  after `model ready` the engine can livelock while it reserves its serving
  slots and spin at 80-90% of a core forever without ever listening, and no error
  is ever printed. When the wait expires, both tools now look for exactly that
  signature — `model ready` with no `prompt cache ON` after it — and print it
  with the engine's CPU, the pool the unit asks for, and the two remedies
  (lower `HALOGEN_KV_POOL_POSITIONS`, or reboot for unfragmented memory).

  There is a second way to hang, measured the same night after many profile
  restarts: the engine loads completely — `model ready`, `prompt cache ON`,
  uvicorn's `Started server process` — and then answers nothing while serving.
  The container's own watchdog catches that one (`this is a wedged engine and
  not a slow one`), kills it at 180 s and systemd restarts it, so it recovers —
  possibly into a loop. Both tools now recognise that case too and say what it
  is, because the remedies differ: the livelock never recovers by itself, and a
  reboot is what clears the host state the two have in common. The installer
  also verifies the opposite silent case after a successful start: it
  reads `/health` and compares the pool the engine armed with the pool the unit
  asks for, because `HALOGEN_KV_POOL_FIT=1` may fit it smaller — a request for
  1048576 came up as 524288 — and a machine quietly holding half the
  conversations its unit promises is a slow machine with no explanation.
- **The flash profile ships a 786,432-position KV pool instead of
  1,048,576.** With 1,048,576 and `HALOGEN_KV_POOL_FIT=0` — what this project
  shipped until tonight — the engine **stops starting** on a host that has been
  running for a while: it reaches `model ready`, prints `reserving 3 more
  serving slot(s)`, and then spins at 80-90% of a core forever without ever
  listening, with no error for anyone to report. Three attempts, three hangs;
  the startup log shows only 140-312 MiB of the engine's contiguous 2 MiB
  blocks left for three slots that want ~333 MiB, and the engine livelocks in
  the allocator instead of failing, so `Restart=on-failure` never fires and the
  machine simply stops serving. 786,432 started on all three attempts with the
  same arena and cache that ship beside it, and it holds four 150K-token
  conversations with a 16K answer budget — the shape an agent actually has.
- **Four slots stay four, and the pool is no longer described as a speed knob.**
  Measured with eight concurrent clients: halving the pool (786432 → 524288)
  changed nothing (33.8 against 35.5 t/s aggregate), because with more clients
  than slots it is the slots that decide. Eight slots raise aggregate
  throughput 20% (72.2 → 86.5 t/s) and lower every individual client's rate by
  20% (13.53 → 10.84 t/s), so the profile keeps four: an agent feels its own
  latency, not the fleet's aggregate.

### Fixed

- **The sampler cancelled `/cache` on a busy engine.** Its 15-second timeout
  was shorter than the time the endpoint can take while the engine is decoding
  — the handler waits behind the decoders — so every sample missed during a busy
  period made the engine log a `CancelledError` traceback for a request the
  client had already given up on. `/health` gets 60 s and `/cache` 120 s now,
  and a sample that still fails is recorded as missing rather than as an error.
- **The dense unit was the one unit `ONLY=profiles` did not refresh.** It was
  written by a heredoc in the engine phase, so the documented upgrade path —
  re-run the profiles phase to pick up changed engine settings — rewrote the
  flash, gemma, deepseek and orchestrator units and left `superfast.service`
  alone. A machine that followed that documentation kept a dense unit with no
  `HALOGEN_QUEUE_TIMEOUT` and no `HALOGEN_MAX_TOKENS_CAP` in it, while the
  text of the same documentation said those two are shipped explicitly; the
  reference host was in exactly that state. The dense unit now lives in
  `deploy/profiles/dense.service` and both phases install it from there, which
  also means a unit file is never generated by the shell that installs it —
  the same class of accident that once pasted a `superfast-switch status`
  listing into this unit's comments.
- **A machine could look installed and then fail with `cudaMalloc failed: out of
  memory`.** Phase 5 writes the shared-memory kernel parameters and cannot know
  whether they are in the running kernel; nothing checked afterwards, and the
  failure that follows looks like a GPU problem rather than a missing boot
  parameter. Every run now ends with the state in one line: ACTIVE, "written,
  not active yet (the next boot applies them)", or MISSING with the command to
  fix it. Verified on both machines: ACTIVE on the reference host, and
  "written, not active yet" on a kernel that never had them applied.
- **The dense unit the installer wrote was corrupted by the installer itself.**
  The heredoc that writes `superfast.service` is unquoted, and one of its
  comment lines contained `` `superfast-switch status` `` — a command
  substitution, which ran at install time and pasted its output into the file.
  On the reference machine that is how the dense unit came to carry a
  `superfast-switch status` listing in the middle of its comments, with two
  comment lines destroyed; systemd ignores the unknown keys, so it worked, and
  nobody noticed. The backticks are escaped now, and the trap below writes to
  stderr so a failing substitution can never be captured into a generated file.
  Found by running the installer on a machine without the switch on PATH.
- **The `ERR` trap that prints the report URL never fired.** Bash does not
  inherit an `ERR` trap into shell functions unless `-E` is set, and every phase
  is a function: the first real failure printed nothing. `set -eEuo pipefail`
  now.
- **A machine without `firewalld` stopped the install dead.** `firewall-cmd`
  missing (a container image, the WSL image) meant phase 3 exited and nothing
  else ran. The firewall rules are now attempted through a helper that warns
  clearly and continues — the rules matter, but they should not abort a run
  that can still configure everything else.
- **`video` and `render` missing made `usermod` fail.** Minimal images may not
  have the groups Fedora Workstation ships; phase 4 creates what is missing.
- **`SKIP_IMAGE` did not cover the GGUF runtime image**, so a run that meant to
  pull nothing sat downloading 3.7 GB in phase 9. It does now.
- **`superfast-switch use <profile>` did not enable the profile it started.**
  The setup script enables the dense unit and installs every other profile
  disabled, and it says so: "installed (disabled until 'superfast-switch use
  flash')". But `use` only stopped the others and started the one asked for, so
  the profile you picked served until the next reboot and then the machine came
  up on the profile that was still enabled — or, with two enabled, on whichever
  won the race for port 8731. `use` enables the profile it activates and
  disables its siblings now, so the choice survives a reboot.
- **Engine settings were documented, and shipped in `docker-compose.yml`,
  under a name no image reads.** The engines take `HALOGEN_*`; `SUPERFAST_*`
  appears nowhere in either image, so a value set that way is read by nobody
  and the engine silently keeps its default. The consequence was not cosmetic:
  `docker-compose.yml` set `SUPERFAST_BIND: 0.0.0.0`, so the engine bound
  `127.0.0.1` inside its own network namespace and the `api` container could
  never reach it — the two-container topology could not work as written. The
  same prefix was wrong throughout `docs/FLAGS.md`, the README, the vendored
  `deploy/entrypoint.sh` and the EULA. Entries below this one that mention a
  `SUPERFAST_*` engine setting are written under the old prefix; the engine
  name is the same word with `HALOGEN_` in front of it.

### Changed

- **DeepSeek-V4-Flash tool calling was measured, and it does not work in
  practice.** Three budgets were tried — 1,024, 2,048 and 8,192 tokens — and
  the model spent each of them thinking: at 8,192 it had written 6,123
  reasoning tokens with no tool call when the attempt was stopped after 22
  minutes, with the generation down to about 0.4 tokens per second and the
  machine using 105 GB of its 124 GB. The README now says to treat that profile
  as a long-context text model rather than an agentic one, instead of leaving
  the question open.
- **Every timeout is now computed, not chosen.** The profile units carry
  explicit request policy (`HALOGEN_QUEUE_TIMEOUT` 6000 s dense / 3600 s flash,
  `HALOGEN_MAX_TOKENS_CAP` 65536), and the llama.cpp units raise their socket
  timeout (`--timeout`, 600 s by default) to 1800 s for gemma and 3600 s for
  deepseek, whose 507,904-token worst-case prompt is 3,116 s of prefill during
  which the server sends nothing at all — measured. The README derives each
  number from the measured prefill and decode rates, the largest prompt the
  profile serves and the wait behind other requests, and the client entries use
  the results: `streamIdleTimeoutMs` and `timeout` per profile, up to
  8,400,000 ms and 10,800,000 ms on deepseek. Qwen Code's defaults are 4
  minutes of silence and 2 minutes per request, which cut every long turn on
  this machine.
- **The Flash-Next unit now sizes the KV pool for parallel agents.** A coding
  agent that opens subagents runs several conversations at once, and the image
  defaults hold two full-length conversations and eight resumable ones. The
  unit ships `HALOGEN_KV_POOL_POSITIONS=1048576`, `HALOGEN_KV_POOL_FIT=0`,
  `HALOGEN_MAX_TOK=16384` (the prefill arena: the pool only fits with it
  halved), `HALOGEN_KV_SLOTS=4`, `HALOGEN_CTX=262144` and
  `HALOGEN_CACHE_ENTRIES=32`.

  Measured on the reference host with four agents asking **at the same time**,
  each at 139,541 tokens of history: 560,000 positions of KV against the
  524,288 the image's pool holds. On the image defaults the follow-up turn
  takes 229.5 s — two of the four agents are served from cache (139,534 tokens,
  0.44 s) and the other two re-prefill their whole history (119.53 s and
  108.53 s). With this unit all four are served from cache and the whole turn
  takes 2.2 s. The pool is larger than the default by design; the README says
  what it costs in memory and how to step back to the image defaults or to a
  786432-position pool.

### Docs

- The README has a **Many agents at once** section: how the prefix cache
  behaves when several agents share the machine, why there is no cache key to
  send (`prompt_cache_key` is accepted and ignored, because the cache keys on
  the prefix), the measured before/after, and why the disk snapshot
  (`HALOGEN_CACHE_FILE`) is not the lever on unified memory. It opens with a
  plain-words explanation of what the engine remembers and what the minute-long
  pause was, and `docs/PLAIN-GUIDE.md` says the same in its own words under
  "Several helpers working at once".
- The README's setup steps now say how a machine installed before 2026-09-11
  picks these engine settings up: re-run the profiles phase.
- Two drafter files are documented with what was measured on 2026-09-11: the
  Gemma-4 MTP head fails to initialize (`Gemma4Assistant requires ctx_other to
  be set`) even though the runtime now has `--spec-draft-model` and
  `--spec-type draft-mtp`, and the DeepSeek DSpark drafter is still refused
  (`unknown model architecture`). The plain guide no longer says the Gemma
  profile can read images: every profile is text only, as the README said.
- `docs/FLAGS.md` now separates the engines' `HALOGEN_*` settings from this
  project's own `SUPERFAST_*` tooling variables, names which image honours
  each one, and documents the pool, its constraints (at least the context, a
  multiple of 256, at most 16777216) and the prompt-cache entries.
- The client configuration section now gives the values **per profile** in one
  table (`id`, context window, answer budget, `temperature`, `extra_body`)
  instead of asking the reader to derive them. It also says why the dense
  budget is smaller than the flash one: the budget and the client's 15-minute
  stream limit interact, and 32,768 tokens at dense speed takes longer than
  that limit allows. The Gemma and DeepSeek entries in a client need
  `temperature: 0`, because those two profiles declare no sampling default of
  their own.

## 0.1.3

A serving bug-fix release. **The kernels, the checkpoint format and the weights
are unchanged**, so every performance and quality number still stands and your
weights do not need re-downloading. Upgrading is a container pull.

**Greedy output is unchanged**, and that was measured rather than assumed: the
golden fixtures produce byte-identical output on 0.1.3 and 0.1.2, same
filtered hashes and same token ids. If you run with `temperature: 0` — the
default — this release changes nothing about what the model says.

**Streamed replies do change, and that is the point of the second fix below.**
The leading blank line is gone. If you have a workaround that trims it, you
can drop it.

### Fixed

- **`/v1/completions` returned a 500 on every request — in 0.1.0, 0.1.1 and
  0.1.2, every release there has ever been.** The endpoint was listed in this
  README and reported by `/health` the whole time. Internally it read a set of
  sampling settings that had been added to the chat endpoint's request model
  and never to its own, so the first thing it touched raised an error and the
  request came back as an opaque "internal error". It now works, greedy and
  sampled, and rejects out-of-range values the same way the chat endpoint does.

  If you tried this route and concluded the server was broken, it was, and
  only for this route. `/v1/chat/completions` was unaffected.

- **A streamed reply and a non-streamed reply to the same prompt came back
  slightly different.** Asking with `"stream": true` returned the answer with a
  leading blank line the non-streamed form did not have, and the reasoning
  differed by leading or trailing whitespace. The model generated exactly the
  same tokens either way; the two response builders disagreed about tidying
  them, and only one of them was trimming.

  One case was more than cosmetic: on a turn where the model called a tool and
  said nothing else, the non-streamed `content` was `""` and the streamed
  `content` was a blank line, so a client testing "did the model say anything
  as well as calling the tool" got different answers depending only on how it
  had asked.

- **The engine accepted no new connections while it was serving.** It handles
  one client at a time by design — the API front-end opens a single socket and
  multiplexes every request over it — but that meant once the front-end
  connected, nothing else was ever accepted. The kernel completes a few extra
  connections into a backlog without the engine's involvement, and that backlog
  was four, so a handful of connection attempts succeeded and every one after
  them hung for the life of the process.

  Measured on 0.1.2 with a session held: connections one to five succeed, six
  onward time out, and the engine never recovers. The engine now accepts and
  queues connections while a session is running — including during a long
  generation, which on the default serial path can be over an hour — and serves
  the queue before asking for a new connection.

  If you healthcheck the engine port directly, or run anything else that opens
  a second connection to it, this is the fix for it. The `docker-compose.yml`
  in this repository does not healthcheck that port, so a stock deployment
  would not have shown a symptom.

- **A cancelled request that had not started yet was not actually cancelled.**
  Cancellation searched the requests that were running but never the queue, so
  a client that disconnected before its request began still had it generated in
  full, into a slot nobody was reading. This only applies with
  `SUPERFAST_KV_SLOTS` above 1, where a queue exists. It now costs nothing.

- **The front-end could open several connections to the engine at once, and
  strand the requests already using the old one.** It reopens the connection
  when it closes, every request checks that condition, and the reopen was not
  serialised — so a connection that dropped with work in flight raced all of
  the waiting callers into opening their own. Measured: six concurrent callers,
  six connections. Each extra one leaked the previous socket, started a second
  reader on the same stream, and replaced the table of in-flight requests
  underneath requests still using them.

### Added

- **`/health` now lists the endpoints the running build serves**, generated
  from the routing table so it cannot name a route that is not there. This
  exists because of the first fix above: nothing anywhere listed which routes
  were supposed to work, so a published route could be dead for three releases
  with nothing to notice it. The release gate now reads that list and probes
  every route on it, and fails on a route it has no probe for.

## 0.1.2

A sampler bug-fix release. **The kernels, the checkpoint format and the weights
are unchanged**, so every performance and quality number still stands and your
weights do not need re-downloading. Upgrading is a container pull.

**Greedy output is byte-identical to 0.1.1.** If you run with `temperature: 0`
— the default — nothing about this release changes what you get. Every fix
below is on the sampled path, and each one changes sampled output for the
better, so a sampled request will not reproduce a 0.1.1 result even with the
same seed.

### Fixed

- **`top_p` very close to 1.0 silently kept every token.** At about `0.9998` or
  higher the nucleus cut never triggered, so the request was served as though
  no `top_p` had been set at all — a 200, with the setting quietly doing
  nothing. Values further from 1.0 were unaffected, which is why this went
  unnoticed: our own test cases stopped at `0.99`.
- **`presence_penalty`, `frequency_penalty` and `logit_bias` were ignored when
  speculative decoding was active.** That is the default configuration, so in
  practice these three settings did nothing on most sampled requests. The
  request returned 200 with no indication the setting had been dropped. They
  now apply on every path, including mid-round: a token penalized by something
  the model just emitted is penalized before the next tokens are scored.
- **A rounding gap in the sampler could repeat the previous token.** In rare
  cases a draw landed in a gap that belonged to no candidate, and the token
  that came out was the one before it. This was most visible as an occasional
  stutter in sampled output.

### Changed

- `/health` reports the sampler's behavior under `sampling`, including which
  fields are implemented and which are rejected rather than ignored.

### If you used sampling on 0.1.1

Requests that set `top_p` above ~0.9998, or that set `presence_penalty`,
`frequency_penalty` or `logit_bias`, were served with those settings partly or
wholly inactive. They were not errors and nothing in the response said so, so
output that looked insufficiently constrained or unusually repetitive was
likely this rather than your configuration. There is no workaround on 0.1.1
for the penalty fields under the default drafter; pull 0.1.2.

## 0.1.1

A bug-fix release. **The engine is unchanged**: no kernel, no checkpoint, no
format change, so every performance and quality number below still stands and
**your weights do not need re-downloading**. The image carries no weights and
the mount layout is the same, so upgrading is a container pull and nothing else.

### Fixed

- **A default request could come back empty.** `max_tokens` defaulted to 512
  while the chat template defaults `reasoning_effort` to `xhigh`, and reasoning
  tokens count against the budget. A request that ran out before the model
  finished thinking returned `finish_reason: "length"` with an **empty
  `content`** and the whole reply in `reasoning_content`, which most OpenAI
  clients do not display. The default is now **8192**.
- **`max_completion_tokens` and `max_output_tokens` were silently ignored.**
  They were not declared, so a client using the current OpenAI Chat Completions
  field name had it dropped without an error and got the default no matter what
  it asked for. The budget was reachable only under the deprecated `max_tokens`.
  All three names are now accepted and mean the same thing. Send one, or send
  several as long as they agree; two different values is a 400 rather than a
  guess.

### Changed

- `SUPERFAST_MAX_TOKENS_CAP` **16384 to 65536**, so a long reasoning problem is
  not cut off by server policy. `SUPERFAST_QUEUE_TIMEOUT` **2400 to 7200** with
  it: the two are coupled, and a cap that outlasts the timeout makes one long
  request 503 everyone queued behind it. At the xhigh decode rate a full-length
  request is about 109 minutes, which is where 7200 comes from.
- `/health` now reports `max_tokens_default` and `token_budget_aliases`, so a
  client can read which spellings this server accepts instead of guessing.

### If you saw poor output on 0.1.0

Check `finish_reason` on a reply that looked wrong. `"length"` with an empty or
truncated `content` was this bug, and it was not your configuration. Either pull
0.1.1, or stay on 0.1.0 and pass `"max_tokens": 8192` explicitly, which is the
only spelling 0.1.0 reads.

## 0.1.0


First public release. Container image only; the engine is closed source.

### Fixed
- **The quickstart commands now say `podman run`, not `docker run`.** They
  always carried `--group-add keep-groups`, which is a Podman keyword: Podman
  intercepts it and keeps the caller's supplementary groups, while Docker
  resolves `--group-add` names against the container's `/etc/group` and fails
  with `unable to find group keep-groups`. Every command in this project is
  tested under Podman, so the published `docker run` form had never been run.
  The README and `docker-compose.yml` now show the Podman form and give the
  Docker substitution (`--group-add video --group-add render`, or
  `group_add: ["video", "render"]`).

### Added
- OpenAI-compatible endpoint: `/v1/chat/completions`, `/v1/completions`,
  streaming, tool calling, sampling with seeds, reasoning-effort control.
- Native 262,144-token context.
- Three selectable drafters — `dflash2` (default), `mtp`, `serial` — all
  producing byte-identical output.
- Prompt cache: ~20x time-to-first-token on a follow-up turn at 32K, and warm
  answers are byte-identical to cold ones by construction.
- Batched decode: 8 concurrent sequences, 4.87x aggregate, each byte-identical
  to running alone. OFF by default (`SUPERFAST_KV_SLOTS=1`), and currently
  mutually exclusive with speculative decoding — a single user is better off
  with the default.
- `bench` and `sweep` modes in the image, so throughput claims can be checked
  without our cooperation and without any fixture download.

### Measured
- Prefill: 620 t/s (pp512), 710 (pp2048), 566 (pp32768), all over HTTP with
  the bundled `sweep`.
- Decode over HTTP, ten prompt shapes, greedy: dflash2 31.71 t/s mean
  (20.8-44.2), serial 10.58.
- Ships full W4A4 promotion (all 400 i4l planes): +8.96% pp32K measured ABBA
  on the shipped checkpoint, decode unharmed, against about -0.45 pt top-1
  aggregate. This is the one default whose emitted tokens differ from the
  engine's built-in default; it does not affect spec-equals-serial,
  warm-equals-cold or batched-equals-solo. One env var rolls it back.
- Batch-1 decode runs at 249 GB/s against a measured 240 GB/s ceiling — the
  hardware wall, not a tuning target.

### Known limits
- gfx1151 only, by construction. The build rejects every other architecture.
- Text only; the model's vision encoder is not used.
- Unassisted (non-speculative) decode is slower than lower-precision engines,
  which is a deliberate precision choice — see `docs/QUANT.md`.
- A genuinely cold 262K prompt is a multi-minute prefill. The prompt cache
  makes the second turn fast, not the first.
- Speculation and batching cannot currently be used together. Enabling slots
  raises aggregate throughput but drops each stream to serial speed.
- Configuration is by environment variable only; there is no config file.
