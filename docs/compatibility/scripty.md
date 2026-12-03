# Scripty Highlighting Compatibility

The `native_syntax_scripty` module is enabled by default. Use `-Dbackend-scripty=false`
to exclude it from the standalone registry. SuperHTML uses the same highlighter for embedded
expressions whenever `backend-superhtml` is enabled.

The bundled parser and tokenizer identify paths and calls, including completed calls followed
by trailing whitespace. The adapter also scans strings, escapes, numbers, booleans, punctuation
and invalid bytes so highlighting can continue after a parser error.
[Parser sources and provenance](../../src/parsers/scripty/README.md)

The backend covers global and member paths, chained calls, quoted strings and escapes, integer and
floating-point literals, booleans, structural punctuation, truncated expressions, invalid bytes,
and lexical recovery after parser errors. It is a highlighter rather than a validator, and it does
not expose Scripty parser diagnostics through the shared API.
Unsupported valid Unicode scalars remain unclassified; malformed or truncated UTF-8 bytes retain
the scanner's one-byte invalid behavior.
