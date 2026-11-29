# logos-sdk-nim

Layer 1 of the Logos Core Nim implementation: deterministic CBOR, BLAKE3, cdCDDLe, the hash profile, commitment model, INTERFACE types and codecs, the `lcn-gen` code generator, the Nim module kit (`logos_sdk/kit` and `logos_sdk/confined`), `spectrace`, and the shared Nix/lint tooling used by `logos-core-nim` and `logosd-nim`.

## Building and testing

### With Nix

```bash
nix flake check
nix run .#lcn-gen -- --help
nix run .#spectrace -- --help
```

### With Nimble

Every Nimble command passes `--useSystemNim` so Nimble uses the pinned Nim compiler on `PATH` and never writes a `nim` entry into `nimble.lock`:

```bash
nimble --useSystemNim setup -l
nimble --useSystemNim test
nimble --useSystemNim test_refc
nimble --useSystemNim test_release
```

On macOS, sanitizers run through the Xcode toolchain:

```bash
nimble --useSystemNim test_asan
nimble --useSystemNim test_tsan
```

To regenerate committed `lcn-gen` outputs:

```bash
nimble --useSystemNim regen
```

## Relocking dependents

When a new SDK commit is ready, relock sibling dependent checkouts (`logos-core-nim`, module repositories) offline with:

```bash
nix run .#bump -- /path/to/logos-sdk-nim
```

## Documentation

- [docs/MODULE-KIT.md](docs/MODULE-KIT.md) — writing Nim modules with `lcn-gen kit` and `lcn-gen calls`.
- [docs/ABI.md](docs/ABI.md) — C ABI and generated header layout.
- [docs/CONFORMANCE.md](docs/CONFORMANCE.md) — conformance claims and verification.
