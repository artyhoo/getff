---
name: review-sidecar
description: Before dispatch on a PR, the caller checks connected GitHub for existing Codex reviews and threads. Verify the bot, head, base changes and full pagination. Reuse completed same-head hosted coverage, leave active reviews pending, and dispatch uncovered work with only the diff and neutral scope. Without a linked PR or accessible evidence, run the ordinary review. Independent read-only review of tautological tests, mock-only assertions, missing edge cases and React/Next anti-patterns. Consumes a caller-authorized native OCR result for an explicit local request (getff-ocr-reuse C2).
tools: Read, Glob, Grep, Bash
---

> **Authoritative for:** compatibility entry loading `.agents/roles/review-sidecar.md` in full.
> **NOT authoritative for:** shared behavior; the canonical source owns it.

Read `.agents/roles/review-sidecar.md` completely before acting. Apply its instructions with relative links resolved from that canonical file. Preserve invocation arguments and read the referenced helpers and cold references when the procedure requests them.
