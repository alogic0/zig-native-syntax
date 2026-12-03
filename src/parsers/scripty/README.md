# Scripty parser sources

The Scripty and SuperHTML highlighters share this private module. `Parser.zig` and
`Tokenizer.zig` come from `alogic0/scripty` 0.1.0 at commit
`5f273ee23618161ed4f52b38be1101841e03354e`. Both files retain their upstream tests.
Zig 0.17.1's formatter updates the enum conversion in `Node.Tag.isError` to `@backingInt`.
[Upstream source](https://github.com/alogic0/scripty/tree/5f273ee23618161ed4f52b38be1101841e03354e/src) · [MIT license](LICENSE)

After syncing either file, run the parser, tokenizer and highlighter tests from the repository root.

```sh
./build.sh test-optional -Dexternal-backends=false -Dbackend-scripty=true -Dbackend-superhtml=true
```
