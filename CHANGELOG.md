# Changelog

## [Unreleased Changes]

### Features
- Support multiline prompt pastes ([#260](https://github.com/christianhelle/puny/pull/260)) ([@christianhelle](https://github.com/christianhelle/))
- Ask user which format they want the PRD in (markdown, html, both) ([#259](https://github.com/christianhelle/puny/pull/259)) ([@christianhelle](https://github.com/christianhelle/))
- Show elapsed time in thinking indicator ([#258](https://github.com/christianhelle/puny/pull/258)) ([@christianhelle](https://github.com/christianhelle/))
- Add a repeat guard for looping tool calls ([#257](https://github.com/christianhelle/puny/pull/257)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.6.2](https://github.com/christianhelle/puny/releases/tag/v0.6.2) (2026-12-03)

### Features
- Fix rate accuracy and footer width follow-ups from #255 ([#256](https://github.com/christianhelle/puny/pull/256)) ([@christianhelle](https://github.com/christianhelle/))
- Show average tokens per second on the token footer line ([#255](https://github.com/christianhelle/puny/pull/255)) ([@christianhelle](https://github.com/christianhelle/))
- Improve startup time ([#253](https://github.com/christianhelle/puny/pull/253)) ([@christianhelle](https://github.com/christianhelle/))
- Remove the /review and /orchestrate commands ([#252](https://github.com/christianhelle/puny/pull/252)) ([@christianhelle](https://github.com/christianhelle/))
- Drop unwind tables from size-optimized builds ([#251](https://github.com/christianhelle/puny/pull/251)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.6.1](https://github.com/christianhelle/puny/releases/tag/v0.6.1) (2026-11-28)

### Features
- Render resumed sessions like the live session ([#250](https://github.com/christianhelle/puny/pull/250)) ([@christianhelle](https://github.com/christianhelle/))
- Fix install.sh failing on macOS bash 3.2 ([#249](https://github.com/christianhelle/puny/pull/249)) ([@christianhelle](https://github.com/christianhelle/))
- Add slash command and skill autocomplete to the prompt ([#248](https://github.com/christianhelle/puny/pull/248)) ([@christianhelle](https://github.com/christianhelle/))
- Open the plan in the default browser once planning saves it ([#247](https://github.com/christianhelle/puny/pull/247)) ([@christianhelle](https://github.com/christianhelle/))
- Harden bound loops and buffers, assertions, atomic saves ([#246](https://github.com/christianhelle/puny/pull/246)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.6.0](https://github.com/christianhelle/puny/releases/tag/v0.6.0) (2026-11-19)

### Features
- Add /edit command to remove or rewind conversation messages ([#245](https://github.com/christianhelle/puny/pull/245)) ([@christianhelle](https://github.com/christianhelle/))
- Show OpenCode Zen session costs in USD ([#244](https://github.com/christianhelle/puny/pull/244)) ([@christianhelle](https://github.com/christianhelle/))
- Stop pickers leaving blank lines behind ([#243](https://github.com/christianhelle/puny/pull/243)) ([@christianhelle](https://github.com/christianhelle/))
- Show syntax-highlighted diffs for file edits ([#242](https://github.com/christianhelle/puny/pull/242)) ([@christianhelle](https://github.com/christianhelle/))
- Exclude puny's own debug logs from grep_search ([#241](https://github.com/christianhelle/puny/pull/241)) ([@christianhelle](https://github.com/christianhelle/))
- Raise SSE line and event limits to fix SseLineTooLong ([#240](https://github.com/christianhelle/puny/pull/240)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.5.1](https://github.com/christianhelle/puny/releases/tag/v0.5.1) (2026-11-10)

### Features
- Upgrade to Zig 0.17.1 ([#239](https://github.com/christianhelle/puny/pull/239)) ([@christianhelle](https://github.com/christianhelle/))
- Add support to enqueue messages while a chat loop is running ([#238](https://github.com/christianhelle/puny/pull/238)) ([@christianhelle](https://github.com/christianhelle/))
- Show council members live in WezTerm split panes ([#237](https://github.com/christianhelle/puny/pull/237)) ([@christianhelle](https://github.com/christianhelle/))
- Keep credentials off cross-origin redirects ([#236](https://github.com/christianhelle/puny/pull/236)) ([@christianhelle](https://github.com/christianhelle/))
- Update openapi2zig to v0.6.1 ([#235](https://github.com/christianhelle/puny/pull/235)) ([@christianhelle](https://github.com/christianhelle/))
- Send LM Studio a single leading system message ([#234](https://github.com/christianhelle/puny/pull/234)) ([@christianhelle](https://github.com/christianhelle/))
- Show Copilot AI credits on the line after each turn ([#233](https://github.com/christianhelle/puny/pull/233)) ([@christianhelle](https://github.com/christianhelle/))
- Show GitHub Copilot AI Credits in session stats ([#232](https://github.com/christianhelle/puny/pull/232)) ([@christianhelle](https://github.com/christianhelle/))
- Skip model list validation at startup for faster LM Studio launch ([#231](https://github.com/christianhelle/puny/pull/231)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.5.0](https://github.com/christianhelle/puny/releases/tag/v0.5.0) (2026-10-26)

### Features
- Stop width and scrub functions from crashing on a cut-off UTF-8 character ([#230](https://github.com/christianhelle/puny/pull/230)) ([@christianhelle](https://github.com/christianhelle/))
- Pick answers to multiple choice questions from a list ([#228](https://github.com/christianhelle/puny/pull/228)) ([@christianhelle](https://github.com/christianhelle/))
- Drop the planning instructions when switching to build mode ([#227](https://github.com/christianhelle/puny/pull/227)) ([@christianhelle](https://github.com/christianhelle/))
- Branded --help header and combined-flag examples ([#226](https://github.com/christianhelle/puny/pull/226)) ([@christianhelle](https://github.com/christianhelle/))
- Upgrade to Zig 0.17.0 ([#224](https://github.com/christianhelle/puny/pull/224)) ([@christianhelle](https://github.com/christianhelle/))
- Show the local time after the thought duration ([#225](https://github.com/christianhelle/puny/pull/225)) ([@christianhelle](https://github.com/christianhelle/))

### Closed Issues
- displayWidth and ansiVisibleWidth panic on text that ends mid UTF-8 character ([#229](https://github.com/christianhelle/puny/issues/229)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.4.2](https://github.com/christianhelle/puny/releases/tag/v0.4.2) (2026-10-06)

### Features
- Replace minimal reasoning effort with max ([#219](https://github.com/christianhelle/puny/pull/219)) ([@christianhelle](https://github.com/christianhelle/))
- Choose and show GitHub Copilot context sizes during model selection ([#223](https://github.com/christianhelle/puny/pull/223)) ([@christianhelle](https://github.com/christianhelle/))
- Set the context budget from each provider's reported window ([#221](https://github.com/christianhelle/puny/pull/221)) ([@christianhelle](https://github.com/christianhelle/))
- Show a context breakdown in /context ([#220](https://github.com/christianhelle/puny/pull/220)) ([@christianhelle](https://github.com/christianhelle/))
- Fix MissingGithubToken after resetting a Copilot conversation ([#218](https://github.com/christianhelle/puny/pull/218)) ([@christianhelle](https://github.com/christianhelle/))
- Show cached share of input tokens and count Anthropic cache tokens as input ([#217](https://github.com/christianhelle/puny/pull/217)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.4.1](https://github.com/christianhelle/puny/releases/tag/v0.4.1) (2026-09-27)

### Features
- Support GitHub Copilot models served only over the Responses API ([#216](https://github.com/christianhelle/puny/pull/216)) ([@christianhelle](https://github.com/christianhelle/))
- Add --system-prompt CLI flag ([#215](https://github.com/christianhelle/puny/pull/215)) ([@christianhelle](https://github.com/christianhelle/))
- Suspend with Ctrl+Z on Linux and macOS ([#214](https://github.com/christianhelle/puny/pull/214)) ([@christianhelle](https://github.com/christianhelle/))
- Retry transient HTTP responses with a ten attempt budget ([#212](https://github.com/christianhelle/puny/pull/212)) ([@christianhelle](https://github.com/christianhelle/))
- Readline-style prompt editing ([#209](https://github.com/christianhelle/puny/pull/209)) ([@christianhelle](https://github.com/christianhelle/))
- Add Ollama and Ollama Cloud as model providers ([#211](https://github.com/christianhelle/puny/pull/211)) ([@christianhelle](https://github.com/christianhelle/))
- Never print more than one blank line between chat output blocks ([#210](https://github.com/christianhelle/puny/pull/210)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.4.0](https://github.com/christianhelle/puny/releases/tag/v0.4.0) (2026-09-16)

### Features
- Add auto context compaction, /compact, and a max context length ([#208](https://github.com/christianhelle/puny/pull/208)) ([@christianhelle](https://github.com/christianhelle/))
- Fix reconfigure prompts freezing in Warp ([#207](https://github.com/christianhelle/puny/pull/207)) ([@christianhelle](https://github.com/christianhelle/))
- Add Unsloth Studio as a model provider ([#205](https://github.com/christianhelle/puny/pull/205)) ([@christianhelle](https://github.com/christianhelle/))
- Embed the application icon in Windows executables ([#206](https://github.com/christianhelle/puny/pull/206)) ([@christianhelle](https://github.com/christianhelle/))
- Recover the conversation after a failed turn ([#202](https://github.com/christianhelle/puny/pull/202)) ([@christianhelle](https://github.com/christianhelle/))
- Run council members in parallel by default ([#204](https://github.com/christianhelle/puny/pull/204)) ([@christianhelle](https://github.com/christianhelle/))
- Add branch-compare mode to council ([#203](https://github.com/christianhelle/puny/pull/203)) ([@christianhelle](https://github.com/christianhelle/))
- Add an AI council: adversarial multi-model review scripts ([#201](https://github.com/christianhelle/puny/pull/201)) ([@christianhelle](https://github.com/christianhelle/))
- Add --effort flag to control reasoning effort ([#200](https://github.com/christianhelle/puny/pull/200)) ([@christianhelle](https://github.com/christianhelle/))
- Color PASSED and FAILED output in regression and integration test results ([#199](https://github.com/christianhelle/puny/pull/199)) ([@christianhelle](https://github.com/christianhelle/))
- Edit file tool ([#198](https://github.com/christianhelle/puny/pull/198)) ([@christianhelle](https://github.com/christianhelle/))
- Collect crash reports and offer to file them as GitHub issues ([#195](https://github.com/christianhelle/puny/pull/195)) ([@christianhelle](https://github.com/christianhelle/))
- Stop rescanning every session directory on exit ([#197](https://github.com/christianhelle/puny/pull/197)) ([@christianhelle](https://github.com/christianhelle/))
- Sweep orphaned staging files left by interrupted atomic writes ([#196](https://github.com/christianhelle/puny/pull/196)) ([@christianhelle](https://github.com/christianhelle/))
- Make session stats numbers human friendly ([#194](https://github.com/christianhelle/puny/pull/194)) ([@christianhelle](https://github.com/christianhelle/))
- Fix streamed reasoning breaking one line per delta ([#193](https://github.com/christianhelle/puny/pull/193)) ([@christianhelle](https://github.com/christianhelle/))
- Use shared computeDelay backoff for chat and model-list retries ([#192](https://github.com/christianhelle/puny/pull/192)) ([@christianhelle](https://github.com/christianhelle/))
- Improve documentation correctness and usage ([#189](https://github.com/christianhelle/puny/pull/189)) ([@christianhelle](https://github.com/christianhelle/))
- send full session id in the x-opencode-session header ([#191](https://github.com/christianhelle/puny/pull/191)) ([@christianhelle](https://github.com/christianhelle/))
- Include the User-Agent header in the debug HTTP log ([#190](https://github.com/christianhelle/puny/pull/190)) ([@christianhelle](https://github.com/christianhelle/))
- Generate provider clients via the openapi2zig library instead of the CLI ([#188](https://github.com/christianhelle/puny/pull/188)) ([@christianhelle](https://github.com/christianhelle/))
- Send the OpenCode session header and a puny user agent ([#187](https://github.com/christianhelle/puny/pull/187)) ([@christianhelle](https://github.com/christianhelle/))
- Fix help text column alignment ([#186](https://github.com/christianhelle/puny/pull/186)) ([@christianhelle](https://github.com/christianhelle/))
- Auto-download openapi2zig for regenerate-providers step ([#185](https://github.com/christianhelle/puny/pull/185)) ([@christianhelle](https://github.com/christianhelle/))
- Remove dead and unused code ([#184](https://github.com/christianhelle/puny/pull/184)) ([@christianhelle](https://github.com/christianhelle/))
- Move the orchestrate loop into the binary ([#183](https://github.com/christianhelle/puny/pull/183)) ([@christianhelle](https://github.com/christianhelle/))
- Handle HttpConnectionClosing as transient error ([#182](https://github.com/christianhelle/puny/pull/182)) ([@christianhelle](https://github.com/christianhelle/))
- Add external orchestrate scripts with interactive planning phase ([#180](https://github.com/christianhelle/puny/pull/180)) ([@christianhelle](https://github.com/christianhelle/))
- Always enable HTTP logging for debug builds ([#181](https://github.com/christianhelle/puny/pull/181)) ([@christianhelle](https://github.com/christianhelle/))
- Autonomous branch review mode with merge-worthiness verdict ([#170](https://github.com/christianhelle/puny/pull/170)) ([@christianhelle](https://github.com/christianhelle/))
- Support muse-spark, grok and gpt via Responses API (/v1/responses) ([#177](https://github.com/christianhelle/puny/pull/177)) ([@christianhelle](https://github.com/christianhelle/))
- Port lenient two-phase SseResponse parse with per-candidate catch continue  ([#176](https://github.com/christianhelle/puny/pull/176)) ([@christianhelle](https://github.com/christianhelle/))
- Use generated OpenAPI contracts in Google provider (Muse Spark 1.2) ([#173](https://github.com/christianhelle/puny/pull/173)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.3.5](https://github.com/christianhelle/puny/releases/tag/v0.3.5) (2026-08-30)

### Features
- Move provider streaming error handling out of generated clients ([#167](https://github.com/christianhelle/puny/pull/167)) ([@christianhelle](https://github.com/christianhelle/))
- Add mock reasoning keyword to verify --show-thinking ([#168](https://github.com/christianhelle/puny/pull/168)) ([@christianhelle](https://github.com/christianhelle/))
- Improve HTTP chat error reporting and debug logging ([#166](https://github.com/christianhelle/puny/pull/166)) ([@christianhelle](https://github.com/christianhelle/))
- Remove dead and unused code ([#165](https://github.com/christianhelle/puny/pull/165)) ([@christianhelle](https://github.com/christianhelle/))
- Fix model picker overflow with a column-major multi-column grid ([#164](https://github.com/christianhelle/puny/pull/164)) ([@christianhelle](https://github.com/christianhelle/))
- Use generated Anthropic client with Messages filtering ([#163](https://github.com/christianhelle/puny/pull/163)) ([@christianhelle](https://github.com/christianhelle/))
- Filter generated providers to only include used OpenAPI tags ([#162](https://github.com/christianhelle/puny/pull/162)) ([@christianhelle](https://github.com/christianhelle/))
- Use generated OpenAPI clients for LM Studio and OpenAI (hybrid) ([#161](https://github.com/christianhelle/puny/pull/161)) ([@christianhelle](https://github.com/christianhelle/))
- Quiet provider test output in failure-path checks ([#156](https://github.com/christianhelle/puny/pull/156)) ([@christianhelle](https://github.com/christianhelle/))
- Refactor opencode_zen.zig and helpers.zig into smaller modules ([#155](https://github.com/christianhelle/puny/pull/155)) ([@christianhelle](https://github.com/christianhelle/))
- Add code coverage collection for Codecov ([#154](https://github.com/christianhelle/puny/pull/154)) ([@christianhelle](https://github.com/christianhelle/))
- add test suite and zcov/Codecov integration ([#153](https://github.com/christianhelle/puny/pull/153)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.3.4](https://github.com/christianhelle/puny/releases/tag/v0.3.4) (2026-08-16)

### Features
- Fix regression test warning output ([#152](https://github.com/christianhelle/puny/pull/152)) ([@christianhelle](https://github.com/christianhelle/))
- Extract test runner into its own module and register dead dispatch tests ([#149](https://github.com/christianhelle/puny/pull/149)) ([@christianhelle](https://github.com/christianhelle/))
- Highlight attached @file mentions in the prompt ([#151](https://github.com/christianhelle/puny/pull/151)) ([@christianhelle](https://github.com/christianhelle/))
- Refactor sessions and CLI command modules into smaller files ([#148](https://github.com/christianhelle/puny/pull/148)) ([@christianhelle](https://github.com/christianhelle/))
- Refactor chat, skills, and upgrade into smaller modules ([#146](https://github.com/christianhelle/puny/pull/146)) ([@christianhelle](https://github.com/christianhelle/))
- Refactor config into schema and persistence layers ([#145](https://github.com/christianhelle/puny/pull/145)) ([@christianhelle](https://github.com/christianhelle/))
- Refactor session.zig into display and session persistence modules ([#147](https://github.com/christianhelle/puny/pull/147)) ([@christianhelle](https://github.com/christianhelle/))
- Extract chat command handlers into session_commands.zig ([#144](https://github.com/christianhelle/puny/pull/144)) ([@christianhelle](https://github.com/christianhelle/))
- Extract smaller modules from debug_log and openai modules ([#143](https://github.com/christianhelle/puny/pull/143)) ([@christianhelle](https://github.com/christianhelle/))
- Add @ file mentions to attach files to prompts ([#141](https://github.com/christianhelle/puny/pull/141)) ([@christianhelle](https://github.com/christianhelle/))
- Extract atomic file writes into a shared module ([#142](https://github.com/christianhelle/puny/pull/142)) ([@christianhelle](https://github.com/christianhelle/))
- Skip welcome commands when a prompt is supplied ([#139](https://github.com/christianhelle/puny/pull/139)) ([@christianhelle](https://github.com/christianhelle/))
- Refactor markdown.zig into width and table modules ([#140](https://github.com/christianhelle/puny/pull/140)) ([@christianhelle](https://github.com/christianhelle/))
- Fix reasoning token count stuck at 0 in stats ([#135](https://github.com/christianhelle/puny/pull/135)) ([@christianhelle](https://github.com/christianhelle/))
- Fix and improve the README documentation ([#138](https://github.com/christianhelle/puny/pull/138)) ([@christianhelle](https://github.com/christianhelle/))
- Split OpenCode Zen Gemini streaming into its own module ([#134](https://github.com/christianhelle/puny/pull/134)) ([@christianhelle](https://github.com/christianhelle/))
- Extract git repo root discovery into core/git_root.zig ([#133](https://github.com/christianhelle/puny/pull/133)) ([@christianhelle](https://github.com/christianhelle/))
- Extract the session stats tracker into stats.zig ([#132](https://github.com/christianhelle/puny/pull/132)) ([@christianhelle](https://github.com/christianhelle/))
- Extract provider resolution helpers into resolve.zig ([#131](https://github.com/christianhelle/puny/pull/131)) ([@christianhelle](https://github.com/christianhelle/))
- Add debug_log.zig with the http debug logger and its tests ([#130](https://github.com/christianhelle/puny/pull/130)) ([@christianhelle](https://github.com/christianhelle/))
- Refactor and move LineEditor to its own module ([#129](https://github.com/christianhelle/puny/pull/129)) ([@christianhelle](https://github.com/christianhelle/))
- Multi-line prompt support with line editor ([#128](https://github.com/christianhelle/puny/pull/128)) ([@christianhelle](https://github.com/christianhelle/))
- Show token stats footer after each response ([#127](https://github.com/christianhelle/puny/pull/127)) ([@christianhelle](https://github.com/christianhelle/))
- Fix slow startup caused by spawning git twice at launch ([#126](https://github.com/christianhelle/puny/pull/126)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.3.3](https://github.com/christianhelle/puny/releases/tag/v0.3.3) (2026-08-11)

### Features
- Fix release workflow changelog job failing on push ([#124](https://github.com/christianhelle/puny/pull/124)) ([@christianhelle](https://github.com/christianhelle/))
- Fix exit screen rendering on fresh Windows consoles ([#125](https://github.com/christianhelle/puny/pull/125)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.3.2](https://github.com/christianhelle/puny/releases/tag/v0.3.2) (2026-08-11)

### Features
- Enable ANSI escape processing on legacy Windows consoles ([#123](https://github.com/christianhelle/puny/pull/123)) ([@christianhelle](https://github.com/christianhelle/))
- Isolate mock sessions from session history in test-regression ([#122](https://github.com/christianhelle/puny/pull/122)) ([@christianhelle](https://github.com/christianhelle/))
- Remove the --check-update CLI flag ([#121](https://github.com/christianhelle/puny/pull/121)) ([@christianhelle](https://github.com/christianhelle/))
- Add install-release-safe, install-release-fast, and install-debug build steps ([#120](https://github.com/christianhelle/puny/pull/120)) ([@christianhelle](https://github.com/christianhelle/))
- Add non-blocking update check with exit notice ([#119](https://github.com/christianhelle/puny/pull/119)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.3.1](https://github.com/christianhelle/puny/releases/tag/v0.3.1) (2026-08-10)

### Features
- Split slow tests into regression suite for fast zig build test ([#118](https://github.com/christianhelle/puny/pull/118)) ([@christianhelle](https://github.com/christianhelle/))
- Add /thinking command to change reasoning effort mid-session ([#117](https://github.com/christianhelle/puny/pull/117)) ([@christianhelle](https://github.com/christianhelle/))
- Add --no-skills flag to disable skills entirely ([#116](https://github.com/christianhelle/puny/pull/116)) ([@christianhelle](https://github.com/christianhelle/))
- Change prompt text to `>` ([#115](https://github.com/christianhelle/puny/pull/115)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.3.0](https://github.com/christianhelle/puny/releases/tag/v0.3.0) (2026-08-10)

### Features
- Protect API keys at rest with XChaCha20-Poly1305 encryption ([#113](https://github.com/christianhelle/puny/pull/113)) ([@christianhelle](https://github.com/christianhelle/))
- Improve test coverage across the codebase ([#112](https://github.com/christianhelle/puny/pull/112)) ([@christianhelle](https://github.com/christianhelle/))
- Case insensitive commands ([#111](https://github.com/christianhelle/puny/pull/111)) ([@christianhelle](https://github.com/christianhelle/))
- Vim style commands ([#110](https://github.com/christianhelle/puny/pull/110)) ([@christianhelle](https://github.com/christianhelle/))
- Introduce help command ([#109](https://github.com/christianhelle/puny/pull/109)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.2.7](https://github.com/christianhelle/puny/releases/tag/v0.2.7) (2026-08-08)

### Features
- Harden sessions index handling and fix review findings ([#107](https://github.com/christianhelle/puny/pull/107)) ([@christianhelle](https://github.com/christianhelle/))
- Include diagrams in PRD files using mermaid charts ([#108](https://github.com/christianhelle/puny/pull/108)) ([@christianhelle](https://github.com/christianhelle/))
- Introduce sessions.json index for fast session listing ([#106](https://github.com/christianhelle/puny/pull/106)) ([@christianhelle](https://github.com/christianhelle/))
- Add /new command to create new session ([#105](https://github.com/christianhelle/puny/pull/105)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.2.6](https://github.com/christianhelle/puny/releases/tag/v0.2.6) (2026-08-07)

### Features
- Bound session metadata memory in listSessions ([#104](https://github.com/christianhelle/puny/pull/104)) ([@christianhelle](https://github.com/christianhelle/))
- fix `/sessions` crash on oversized session meta files ([#103](https://github.com/christianhelle/puny/pull/103)) ([@christianhelle](https://github.com/christianhelle/))
- Send skill content to the model on bare skill load ([#102](https://github.com/christianhelle/puny/pull/102)) ([@christianhelle](https://github.com/christianhelle/))
- Remove auto-commit instructions from system prompt ([#101](https://github.com/christianhelle/puny/pull/101)) ([@christianhelle](https://github.com/christianhelle/))
- Add timeouts to tool execution so a hung command or fetch cannot stall the agent ([#100](https://github.com/christianhelle/puny/pull/100)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.2.5](https://github.com/christianhelle/puny/releases/tag/v0.2.5) (2026-08-06)

### Features
- Store /file command in prompt history for prompt-file prompts ([#99](https://github.com/christianhelle/puny/pull/99)) ([@christianhelle](https://github.com/christianhelle/))
- Add --prompt-file flag and /file command to load prompts from files and URLs ([#98](https://github.com/christianhelle/puny/pull/98)) ([@christianhelle](https://github.com/christianhelle/))
- Update system and planning prompts for concise output ([#97](https://github.com/christianhelle/puny/pull/97)) ([@christianhelle](https://github.com/christianhelle/))
- Fix welcome screen available commands ([#96](https://github.com/christianhelle/puny/pull/96)) ([@christianhelle](https://github.com/christianhelle/))
- Remove Dockerfile and generate on demand instead ([#95](https://github.com/christianhelle/puny/pull/95)) ([@christianhelle](https://github.com/christianhelle/))
- Add zig build install-release step ([#94](https://github.com/christianhelle/puny/pull/94)) ([@christianhelle](https://github.com/christianhelle/))
- Fix session statistics accuracy and request provider usage ([#93](https://github.com/christianhelle/puny/pull/93)) ([@christianhelle](https://github.com/christianhelle/))
- Format JSON in debug log output ([#92](https://github.com/christianhelle/puny/pull/92)) ([@christianhelle](https://github.com/christianhelle/))
- Upgrade regression tests uses temp dir instead of repo root ([#91](https://github.com/christianhelle/puny/pull/91)) ([@christianhelle](https://github.com/christianhelle/))
- Resume the most recent session without creating a new session id ([#90](https://github.com/christianhelle/puny/pull/90)) ([@christianhelle](https://github.com/christianhelle/))
- Remove empty sessions on exit so empty session folders don't accumulate ([#87](https://github.com/christianhelle/puny/pull/87)) ([@christianhelle](https://github.com/christianhelle/))
- Add real-time markdown rendering ([#85](https://github.com/christianhelle/puny/pull/85)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.2.4](https://github.com/christianhelle/puny/releases/tag/v0.2.4) (2026-07-31)

### Features
- Fix incorrect startup time measurement ([#84](https://github.com/christianhelle/puny/pull/84)) ([@christianhelle](https://github.com/christianhelle/))
- Show session load time in restored session header ([#83](https://github.com/christianhelle/puny/pull/83)) ([@christianhelle](https://github.com/christianhelle/))
- Extract upgrade logic into a dedicated upgrade module ([#82](https://github.com/christianhelle/puny/pull/82)) ([@christianhelle](https://github.com/christianhelle/))
- Generate HTML plan with system theme awareness (dark and light mode) ([#81](https://github.com/christianhelle/puny/pull/81)) ([@christianhelle](https://github.com/christianhelle/))
- Improve MacOS/Linux upgrade experience ([#80](https://github.com/christianhelle/puny/pull/80)) ([@christianhelle](https://github.com/christianhelle/))
- Fix release binary version and install.sh cleanup trap ([#79](https://github.com/christianhelle/puny/pull/79)) ([@christianhelle](https://github.com/christianhelle/))
- Add retry logic and validation to Windows self-upgrade pipeline ([#78](https://github.com/christianhelle/puny/pull/78)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.2.3](https://github.com/christianhelle/puny/releases/tag/v0.2.3) (2026-07-31)

### Features
- Reduce excessive whitespace and staircase effect in terminal output ([#76](https://github.com/christianhelle/puny/pull/76)) ([@christianhelle](https://github.com/christianhelle/))
- Use OpenAI Compatible endpoints for all LM Studio models ([#77](https://github.com/christianhelle/puny/pull/77)) ([@christianhelle](https://github.com/christianhelle/))
- Add circular navigation to list picker ([#75](https://github.com/christianhelle/puny/pull/75)) ([@christianhelle](https://github.com/christianhelle/))
- Fix list picker layout and arrow key navigation on Unix ([#74](https://github.com/christianhelle/puny/pull/74)) ([@christianhelle](https://github.com/christianhelle/))
- Change reasoning efforts to default, none, minimal, low, medium, high, and xhigh ([#73](https://github.com/christianhelle/puny/pull/73)) ([@christianhelle](https://github.com/christianhelle/))
- Add reasoning effort selection to /model command ([#72](https://github.com/christianhelle/puny/pull/72)) ([@christianhelle](https://github.com/christianhelle/))
- Add coding agent instruction file support ([#71](https://github.com/christianhelle/puny/pull/71)) ([@christianhelle](https://github.com/christianhelle/))
- Native self-upgrade for --upgrade (fixes Windows Defender false positive) ([#70](https://github.com/christianhelle/puny/pull/70)) ([@christianhelle](https://github.com/christianhelle/))

### Closed Issues
- Thread blocked - running `puny --upgrade` blocked by Windows ([#69](https://github.com/christianhelle/puny/issues/69)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.2.2](https://github.com/christianhelle/puny/releases/tag/v0.2.2) (2026-07-29)

### Features
- Auto-trigger reconfigure on first launch when config file missing ([#68](https://github.com/christianhelle/puny/pull/68)) ([@christianhelle](https://github.com/christianhelle/))
- Show startup time metrics on Welcome Screen ([#67](https://github.com/christianhelle/puny/pull/67)) ([@christianhelle](https://github.com/christianhelle/))
- Add --chat-log CLI flag for conversation logging ([#65](https://github.com/christianhelle/puny/pull/65)) ([@christianhelle](https://github.com/christianhelle/))
- Allow models to load skills via tool call ([#64](https://github.com/christianhelle/puny/pull/64)) ([@christianhelle](https://github.com/christianhelle/))
- Add markdown table rendering integration and regression tests ([#62](https://github.com/christianhelle/puny/pull/62)) ([@christianhelle](https://github.com/christianhelle/))
- Fix app crashes when using --provider CLI argument ([#63](https://github.com/christianhelle/puny/pull/63)) ([@christianhelle](https://github.com/christianhelle/))
- Improve markdown table renderer ([#61](https://github.com/christianhelle/puny/pull/61)) ([@christianhelle](https://github.com/christianhelle/))
- Add integration tests for OpenCode Zen and LM Studio ([#60](https://github.com/christianhelle/puny/pull/60)) ([@christianhelle](https://github.com/christianhelle/))
- Disable mock provider from interactive picker ([#59](https://github.com/christianhelle/puny/pull/59)) ([@christianhelle](https://github.com/christianhelle/))
- Show navigation instructions in list picker ([#58](https://github.com/christianhelle/puny/pull/58)) ([@christianhelle](https://github.com/christianhelle/))
- Custom model and provider list pickers ([#57](https://github.com/christianhelle/puny/pull/57)) ([@christianhelle](https://github.com/christianhelle/))
- Add integration tests against OpenCode Go ([#56](https://github.com/christianhelle/puny/pull/56)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.2.1](https://github.com/christianhelle/puny/releases/tag/v0.2.1) (2026-07-26)

### Features
- Add --prune CLI flag for session pruning ([#55](https://github.com/christianhelle/puny/pull/55)) ([@christianhelle](https://github.com/christianhelle/))
- Add support for restoring Sessions ([#54](https://github.com/christianhelle/puny/pull/54)) ([@christianhelle](https://github.com/christianhelle/))
- Make --upgrade fire-and-forget to avoid upgrade failure when binary is in use ([#50](https://github.com/christianhelle/puny/pull/50)) ([@christianhelle](https://github.com/christianhelle/))
- Introduce Sessions and update Planning Mode to create a PRD in HTML and Markdown formats ([#53](https://github.com/christianhelle/puny/pull/53)) ([@christianhelle](https://github.com/christianhelle/))
- Extract ClientConfig for provider dispatch ([#52](https://github.com/christianhelle/puny/pull/52)) ([@christianhelle](https://github.com/christianhelle/))
- Extract chat loop from main.zig into ChatSession module ([#51](https://github.com/christianhelle/puny/pull/51)) ([@christianhelle](https://github.com/christianhelle/))
- Add support for Windows ARM64 ([#49](https://github.com/christianhelle/puny/pull/49)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.2.0](https://github.com/christianhelle/puny/releases/tag/v0.2.0) (2026-07-24)

### Features
- Allow /skills in one-shot mode ([#48](https://github.com/christianhelle/puny/pull/48)) ([@christianhelle](https://github.com/christianhelle/))
- Setup Snapcraft distribution ([#47](https://github.com/christianhelle/puny/pull/47)) ([@christianhelle](https://github.com/christianhelle/))
- Add install scripts, docs site, GitHub Pages, and --upgrade flag ([#46](https://github.com/christianhelle/puny/pull/46)) ([@christianhelle](https://github.com/christianhelle/))
- Add support for skills ([#45](https://github.com/christianhelle/puny/pull/45)) ([@christianhelle](https://github.com/christianhelle/))
- Fix reasoning line tracking, Anthropic thinking field, and Google thinkingConfig ([#44](https://github.com/christianhelle/puny/pull/44)) ([@christianhelle](https://github.com/christianhelle/))
- Suppress reasoning/thinking output by default and add --show-thinking to allow it ([#43](https://github.com/christianhelle/puny/pull/43)) ([@christianhelle](https://github.com/christianhelle/))
- Refactor Config: per-provider apiKey, model, and URL ([#42](https://github.com/christianhelle/puny/pull/42)) ([@christianhelle](https://github.com/christianhelle/))
- Migrate from deprecated API's ([#41](https://github.com/christianhelle/puny/pull/41)) ([@christianhelle](https://github.com/christianhelle/))
- Generate Tool Schemas at Comptime ([#40](https://github.com/christianhelle/puny/pull/40)) ([@christianhelle](https://github.com/christianhelle/))
- Memory and Resource usage Optimization ([#39](https://github.com/christianhelle/puny/pull/39)) ([@christianhelle](https://github.com/christianhelle/))
- Show app memory usage in /stats ([#38](https://github.com/christianhelle/puny/pull/38)) ([@christianhelle](https://github.com/christianhelle/))
- Changelog generator workflow ([#28](https://github.com/christianhelle/puny/pull/28)) ([@christianhelle](https://github.com/christianhelle/))
- Improve --mock mode ([#34](https://github.com/christianhelle/puny/pull/34)) ([@christianhelle](https://github.com/christianhelle/))
- Add OpenCode Go as a provider ([#37](https://github.com/christianhelle/puny/pull/37)) ([@christianhelle](https://github.com/christianhelle/))
- Clear app state and free memory usage upon /reset ([#36](https://github.com/christianhelle/puny/pull/36)) ([@christianhelle](https://github.com/christianhelle/))
- Introduce /provider command for switching provider 
 ([#35](https://github.com/christianhelle/puny/pull/35)) ([@christianhelle](https://github.com/christianhelle/))
- Provider Picker widget ([#33](https://github.com/christianhelle/puny/pull/33)) ([@christianhelle](https://github.com/christianhelle/))
- HTTP Debug Logging to File ([#32](https://github.com/christianhelle/puny/pull/32)) ([@christianhelle](https://github.com/christianhelle/))
- Add --debug HTTP request/response logging for all providers ([#31](https://github.com/christianhelle/puny/pull/31)) ([@christianhelle](https://github.com/christianhelle/))
- Decouple providers from generated lmstudio.zig ([#30](https://github.com/christianhelle/puny/pull/30)) ([@christianhelle](https://github.com/christianhelle/))
- Filter Copilot models to the CLI's picker-enabled chat-completions set ([#29](https://github.com/christianhelle/puny/pull/29)) ([@christianhelle](https://github.com/christianhelle/))
- Add GitHub Copilot model provider ([#27](https://github.com/christianhelle/puny/pull/27)) ([@christianhelle](https://github.com/christianhelle/))
- Fix Gemini tool-calling across turns ([#26](https://github.com/christianhelle/puny/pull/26)) ([@christianhelle](https://github.com/christianhelle/))
- Add Google (Gemini) support to the OpenCode Zen provider ([#25](https://github.com/christianhelle/puny/pull/25)) ([@christianhelle](https://github.com/christianhelle/))
- Show a sensible welcome hint when --prompt prefills the first message ([#24](https://github.com/christianhelle/puny/pull/24)) ([@christianhelle](https://github.com/christianhelle/))
- Replace regression script with zig build test-regression ([#23](https://github.com/christianhelle/puny/pull/23)) ([@christianhelle](https://github.com/christianhelle/))
- Include git commit sha in version information ([#22](https://github.com/christianhelle/puny/pull/22)) ([@christianhelle](https://github.com/christianhelle/))
- Docker support ([#21](https://github.com/christianhelle/puny/pull/21)) ([@christianhelle](https://github.com/christianhelle/))


## [v0.1.0](https://github.com/christianhelle/puny/releases/tag/v0.1.0) (2026-07-17)

### Features
- Show token statistics using /stats and upon exit ([#3](https://github.com/christianhelle/puny/pull/3)) ([@christianhelle](https://github.com/christianhelle/))
- Build for all platforms in regression test script ([#6](https://github.com/christianhelle/puny/pull/6)) ([@christianhelle](https://github.com/christianhelle/))
- Enable Claude, GPT, and Qwen models from OpenCode Zen ([#20](https://github.com/christianhelle/puny/pull/20)) ([@christianhelle](https://github.com/christianhelle/))
- Add GitHub Workflows ([#19](https://github.com/christianhelle/puny/pull/19)) ([@christianhelle](https://github.com/christianhelle/))
- Add OpenCode Zen as a model provider ([#18](https://github.com/christianhelle/puny/pull/18)) ([@christianhelle](https://github.com/christianhelle/))
- LM Studio Authorization support ([#17](https://github.com/christianhelle/puny/pull/17)) ([@christianhelle](https://github.com/christianhelle/))
- Restructure code into multiple folders by logical groups ([#16](https://github.com/christianhelle/puny/pull/16)) ([@christianhelle](https://github.com/christianhelle/))
- Silent auto-retry on request failure ([#15](https://github.com/christianhelle/puny/pull/15)) ([@christianhelle](https://github.com/christianhelle/))
- Prompt History ([#14](https://github.com/christianhelle/puny/pull/14)) ([@christianhelle](https://github.com/christianhelle/))
- Improve startup experience ([#13](https://github.com/christianhelle/puny/pull/13)) ([@christianhelle](https://github.com/christianhelle/))
- Multi-model Token Stats ([#12](https://github.com/christianhelle/puny/pull/12)) ([@christianhelle](https://github.com/christianhelle/))
- Improve tool call output ([#11](https://github.com/christianhelle/puny/pull/11)) ([@christianhelle](https://github.com/christianhelle/))
- Show reasoning duration for each prompt ([#10](https://github.com/christianhelle/puny/pull/10)) ([@christianhelle](https://github.com/christianhelle/))
- Increment stats in real time to support token stats for cancelled prompts ([#9](https://github.com/christianhelle/puny/pull/9)) ([@christianhelle](https://github.com/christianhelle/))
- Introduce persisted configuration state ([#8](https://github.com/christianhelle/puny/pull/8)) ([@christianhelle](https://github.com/christianhelle/))
- Improve prompt cancellation ([#7](https://github.com/christianhelle/puny/pull/7)) ([@christianhelle](https://github.com/christianhelle/))
- Fix Linux build ([#5](https://github.com/christianhelle/puny/pull/5)) ([@christianhelle](https://github.com/christianhelle/))
- Add support to Cancel a prompt ([#4](https://github.com/christianhelle/puny/pull/4)) ([@christianhelle](https://github.com/christianhelle/))
- Introduce /model command to change model mid session ([#2](https://github.com/christianhelle/puny/pull/2)) ([@christianhelle](https://github.com/christianhelle/))
- Introduce --mock flag for testing ([#1](https://github.com/christianhelle/puny/pull/1)) ([@christianhelle](https://github.com/christianhelle/))


---
***This changelog was generated with [chlogr](https://github.com/christianhelle/chlogr). Any changes to this file will be overwritten.***