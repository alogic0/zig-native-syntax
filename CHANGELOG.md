# Changelog

This file records notable user-visible changes for each `zig-native-syntax`
release. Changes are grouped as Added, Changed, Deprecated, Removed, Fixed, or
Security when those categories apply. Breaking changes include migration notes
and follow the package [versioning policy](docs/versioning.md).

## [Unreleased]

## [0.2.3] - 2026-12-03

### Changed

- Bundle the parser and tokenizer used by Scripty and SuperHTML highlighting.
  Both backends now build without fetching Scripty or its Tracy profiler.

## [0.2.2] - 2026-12-03

### Changed

- Bundle the Ziggy 0.3.0 document and schema tokenizers and recovering schema
  parser. Both highlighting backends keep their existing APIs and build options.
  Consumers no longer fetch the Ziggy package or its tool dependencies.

## [0.2.1] - 2026-12-03

### Changed

- Source the HTML, XML, CSS and SuperHTML template tokenizers from the
  dependency-free `alogic0/zig-html-tokenizer` package. The existing backend
  options and highlighting APIs remain available.

## [0.2.0] - 2026-12-03

### Changed

- Consumers now need Zig 0.17.1. The Ziggy adapter handles version 0.3.0's
  string, integer and invalid-control tokens. The markup adapters use
  SuperHTML 0.7.1 and the Scripty fork built with Zig 0.17.1.
- Aligned the Markdown backend with `zig-markdown-parser` 0.2.0 so consumers
  can use one parser package identity throughout their dependency graph.

## [0.1.0] - 2026-08-29

### Added

- Source-preserving capture primitives, checked half-open byte ranges, shared
  scopes, backend metadata, embedded-language composition, and safe HTML
  rendering.
- A generated configured registry containing 95 quality-verified languages:
  65 structural and 30 lexical backends.
- Package-owned canonical language names and common aliases, with escaped
  plain-text fallback for unknown or experimental languages.
- Selectable external Ziggy, Ziggy Schema, Scripty, HTML, XML, CSS, SuperHTML,
  and Markdown backends.
- Compatibility documentation, representative corpora, preview tools, seeded
  registry properties, allocation-failure checks, and non-gating performance
  baselines.
- CI gates for the pinned Zig version, formatting, exhaustive Debug tests,
  consolidated ReleaseSafe tests, and all optional backends together and in
  isolation.

### Fixed

- Valid UTF-8 captures are rejected when they split a code-point boundary,
  while malformed byte input retains its documented arbitrary-byte behavior.
- Bash and other byte-oriented scanners preserve complete Unicode scalars.
- Ziggy Schema parser allocations are contained so failed upstream AST
  construction cannot leak adapter-owned memory.

[Unreleased]: https://github.com/alogic0/zig-native-syntax/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/alogic0/zig-native-syntax/releases/tag/v0.1.0
