# Concord core (third party)

This app embeds the Concord proxy core as an in-process, app-local proxy
(127.0.0.1 mixed/socks listener only; no system VPN/TUN).

- Upstream: https://github.com/concord-net/concord
  - version 0.1.0, commit `597a1daa411e65fbe7f4f1d2610ea8c276a20956`
    (checked out 2026-12-20)
  - license: GPL-3.0-or-later. The upstream `LICENSE` file has been copied
    next to this README (`LICENSE` in this directory).
- Embedding reference: https://github.com/concord-net/FlClash
  - commit `75e06dad8d33cb9967868e1c9e45e313b7fc7b99` (2026-12-17), GPL-3.0.
  - The Kotlin/JNI glue in this app follows FlClash's Android embedding
    approach (JNI library linking `libconcord.so`, JSON-RPC session over
    `concord_open_callback`/`concord_send`/`concord_close`) and is
    reimplemented for this app; no FlClash source files are copied.

## Native libraries (arm64-v8a, in `android/app/src/main/jniLibs/arm64-v8a/`)

- `libconcord.so` — built from the concord checkout above with the Android
  NDK (28.2.13676358) and the Rust toolchain pinned by the repo
  (`rust-toolchain.toml`, channel 1.100.0), target `aarch64-linux-android`,
  package `concord-android`, release profile, limited parallelism
  (`cargo build -j2`) because of the build machine's memory. One deviation
  from the upstream release profile: fat LTO was disabled for this build
  via `CARGO_PROFILE_RELEASE_LTO=false` (all other release settings kept),
  because the build machine had only ~1 GiB available memory plus ~0.6 GiB
  swap and a fat-LTO link would very likely OOM; no upstream source files
  were modified. The resulting `libconcord.so` is therefore larger than an
  upstream fat-LTO build. The NDK clang
  must be wired as linker/CC/CXX/AR for the target and BoringSSL linked
  against the static C++ runtime (`BORING_BSSL_RUST_CPPLIB=c++_static`), as
  the upstream embedding docs describe. Tailscale (`tsnet`) is not required
  by this app; if the build produces a separate tsnet library it is not
  shipped, and `tailscale` outbounds will simply be unavailable.
- `libguo_concord_jni.so` — this app's JNI glue
  (`android/app/src/main/cpp/guo_concord_jni.c`), built by
  `build_glue.sh` in this directory against the `libconcord.so` above.

## Runtime shape

- `JNI_OnLoad` of the glue calls `concord_start` once per process with a
  hook attaching core threads to the JVM.
- Kotlin (`android/app/src/main/kotlin/com/guoapp/vpn/`) opens one JSON-RPC
  session (`core.hello`, `core.init` with home = `filesDir/concord`),
  applies the subscription through a Concord recipe that disables the
  profile's own inbounds/system effects and patches in the local
  `mixed-port`, then `engine.start` / `engine.stop` for start/stop.
