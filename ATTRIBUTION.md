# Attribution and Credits

This repository is an independent fork maintained by
[HuYang-oss](https://github.com/HuYang-oss), based on
[boyso/codex-reset](https://github.com/boyso/codex-reset). Fork modifications
© 2026 HuYang-oss.

## Upstream

- **boyso/codex-reset** — original project, MIT License,
  © 2026 BOYSO. The original `LICENSE` is retained.
- Upstream **PR #3** by [censujiang](https://github.com/censujiang) — latest-turn
  pause detection, per-failed-turn deduplication, selection persistence,
  opt-in idle-sleep prevention, regression tests.
- Upstream **PR #4** by [ryoma-oss](https://github.com/ryoma-oss) — remove the
  broad startup `pkill`; clean up only the app-server process owned by the
  manager.
- Upstream **PR #5** by [Rkj0123](https://github.com/Rkj0123) — reviewed for
  comparison; its English-only UI and forced dark theme were not merged here,
  and its reliability changes are covered by PR #3/#4.

## Reviewed forks

The following forks were reviewed for architecture and safety ideas. Code was
adapted selectively; this is not a wholesale merge of any fork.

- [ryoma-oss/codex-reset](https://github.com/ryoma-oss/codex-reset) — Goal
  state handling, rollout delivery receipts, full-sequence retry concepts.
- [censujiang/codex-reset](https://github.com/censujiang/codex-reset) —
  screen-lock awareness and bounded retry concepts.
- [EdgarZhong/codex-reset](https://github.com/EdgarZhong/codex-reset) — stdio
  app-server transport, quota semantics, GUI result tri-state concepts.
- [arthurglaizal/codex-reset](https://github.com/arthurglaizal/codex-reset) —
  remaining-quota display and search/UI ideas.
- [Rkj0123/codex-reset](https://github.com/Rkj0123/codex-reset) — PR #5 source
  review.

## Independently reviewed projects

These projects were reviewed for design lessons. No code was copied from
projects without a compatible license.

- [progressrdx/codex-auto-resume](https://github.com/progressrdx/codex-auto-resume)
  (MIT) — runtime discovery, quota diagnostics, claim/uncertainty concepts.
- [Me2yhm/codex_auto_resume](https://github.com/Me2yhm/codex_auto_resume)
  (UNLICENSED) — design review only; no code copied.
- [saaranshM/unsnooze](https://github.com/saaranshM/unsnooze) (MIT) — prompt
  delivery evidence, structural refusal, bounded lifecycle concepts.
- [codizelabs/agent-rewake](https://github.com/codizelabs/agent-rewake)
  (Apache-2.0) — scheduling and safety concepts.
- [SquirrelThatIsScreaming/ContinueTimer](https://github.com/SquirrelThatIsScreaming/ContinueTimer)
  (no license file) — design review only; no code copied.
- [ShageeshanT/codex-autoresume](https://github.com/ShageeshanT/codex-autoresume)
  (MIT) — terminal supervisor concepts.

## Trademarks

Codex, ChatGPT and OpenAI are trademarks of OpenAI. macOS and Apple are
trademarks of Apple Inc. This project is not affiliated with or endorsed by
either company.
