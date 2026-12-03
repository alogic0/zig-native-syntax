# Ziggy parser sources

The optional Ziggy document and schema highlighters share this private module.
Both tokenizer files are verbatim copies from Ziggy 0.3.0 at commit
`7fc62a537ba3e3a84287025b5b794e0cfaadef2f`. The schema AST retains the parser,
scope tracking, diagnostics and recovery used to identify declarations and
fields in incomplete documents. Its tests retain the upstream parsing assertions.

When updating the sources, run `./build.sh test-optional -Dexternal-backends=false
-Dbackend-ziggy=true -Dbackend-ziggy-schema=true` from the repository root.
It runs the tokenizer and parser tests together with the highlighter tests.

Copyright 2024 Loris Cro. [Upstream sources](https://github.com/kristoff-it/ziggy/tree/7fc62a537ba3e3a84287025b5b794e0cfaadef2f/src) · [MIT license](LICENSE)
