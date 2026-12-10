# Repository Guidelines

## Project Overview

**Super Connectify for Android** — Companion Android app for Project Super Connectify. Connects phones to computers over local network, USB cable, or internet (via iroh P2P relay). Features: file transfer, clipboard sync, virtual webcam/microphone, second display (sidecar), remote terminal, screen mirroring with control, notifications mirroring, media remote, and more.

**Architecture**: Flutter (Dart) frontend + Rust bridge (`flutter_rust_bridge`) wrapping `linksy-core` (core protocol logic in Rust, shared with desktop). Android platform channels (Kotlin) for OS integrations (notifications, USB, battery, storage, etc.).

**Package name**: `org.kde.superconnectify` (formerly `app.linksy.mg`). Distributed as sideloaded APK (not Play Store).

## Architecture & Data Flow

```
┌─────────────────────────────────────────────────────────────────┐
│                         Flutter App (Dart)                       │
│  ┌─────────────┐  ┌─────────────┐  ┌─────────────┐              │
│  │    UI       │  │ Controller  │  │  Platform   │              │
│  │ (features/) │◄─┤LinksyController│◄─┤ LinksyPlatform│             │
│  └─────────────┘  └──────┬──────┘  └──────┬──────┘              │
│                         │                  │                     │
│         ┌───────────────┴──────────────────┴───────────────┐    │
│         │           LinksyNode (abstract interface)          │    │
│         │  ┌─────────────────┐      ┌─────────────────┐     │    │
│         │  │   DemoNode      │      │    RustNode     │     │    │
│         │  │ (--dart-define) │      │ (flutter_rust_  │     │    │
│         │  └─────────────────┘      │  bridge)        │     │    │
│         └───────────────────────────┬──────────────────┘     │    │
└─────────────────────────────────────│──────────────────────────┘
                                      │ FFI (flutter_rust_bridge)
                                      ▼
┌─────────────────────────────────────────────────────────────────┐
│                      Rust Bridge (linksy_bridge)                 │
│  ┌─────────────────────────────────────────────────────────┐    │
│  │  api::node.rs — wraps linksy_core::Node, exposes to Dart │    │
│  └─────────────────────────────────────────────────────────┘    │
└─────────────────────────────────────────────────────────────────┘
                                      │
                                      ▼
┌─────────────────────────────────────────────────────────────────┐
│                      linksy-core (Rust)                          │
│  Protocol, discovery, pairing, QUIC transport, all features     │
└─────────────────────────────────────────────────────────────────┘
                                      │
                                      ▼
┌─────────────────────────────────────────────────────────────────┐
│                    Android Platform (Kotlin)                     │
│  MainActivity, NotificationListenerService, USB accessory,      │
│  MediaProjection, Camera2, AudioRecord, Storage Access          │
└─────────────────────────────────────────────────────────────────┘
```

**Key data flow**:
- `LinksyController` holds app state (device list, activity, settings) and bridges `LinksyNode` events → UI via `ChangeNotifier`
- `LinksyNode` abstract interface (Dart) implemented by `RustNode` (production) or `DemoNode` (UI dev)
- Events flow: `linksy-core` → Rust bridge → Dart `LinksyNode.events` stream → `LinksyController` → UI
- Platform channels: `MethodChannel('org.kde.superconnectify/platform')` for Android-only APIs

## Key Directories

| Directory | Purpose |
|-----------|---------|
| `lib/app/` | App entry, controller, platform channel, logging, update check |
| `lib/core/` | Shared models, node interface, deck, invites, demo/rust nodes, JSON serialization |
| `lib/features/` | Feature screens (device, pairing, settings, transfer, terminal, sharing, etc.) |
| `lib/ui/` | Reusable UI components, formatting, icons, localization, responsive layout |
| `lib/l10n/` | Generated localizations (11 languages) from `.arb` files |
| `rust/src/api/` | `flutter_rust_bridge` API surface (Dart-facing) |
| `rust/src/*.rs` | Bridge modules: commands, files, gallery, heartbeats, media, preflight, sessions, cable |
| `android/app/src/main/kotlin/` | Platform channels, services, USB accessory, media projection, notifications |
| `tool/` | Build scripts: `build_rust.sh`, `build_apk.sh`, `release.sh` |
| `test/` | Widget/unit tests (32 files) |

## Development Commands

```bash
# Get dependencies
flutter pub get

# Generate Rust→Dart bindings (after rust/src/api changes)
flutter_rust_bridge_codegen generate

# Build Rust bridge for Android (arm64-v8a, armeabi-v7a, x86_64)
./tool/build_rust.sh

# Run Flutter analyze (lints)
flutter analyze

# Run tests
flutter test

# Build debug APK
flutter build apk --debug

# Build release APK (single ABI, arm64)
flutter build apk --target-platform android-arm64 --release

# Build universal release APK (all ABIs)
flutter build apk --release --split-per-abi -P force-version-code-ignoring-abi=true

# Full release (tags, signs, publishes)
./tool/release.sh
```

**Requirements**: Flutter SDK, Rust (with `aarch64-linux-android`, `armv7-linux-androideabi`, `x86_64-linux-android` targets), `cargo-ndk`, `flutter_rust_bridge_codegen@2.13.0`, Android NDK r28, `ANDROID_HOME`/`ANDROID_NDK_HOME` set.

## Code Conventions & Common Patterns

### Dart
- **Formatting**: `flutter format .` (standard Dart style)
- **Linting**: `analysis_options.yaml` extends `package:flutter_lints/flutter.yaml`
- **Null safety**: Fully enabled (SDK `>=3.12.0 <4.0.0`)
- **Async**: `Future`/`Stream` throughout; `StreamController.broadcast()` for multi-listener events
- **State management**: `ChangeNotifier` (`LinksyController`) + `ValueNotifier` for reactive fields (`locale`, `themeMode`, `reduceMotion`)
- **Dependency injection**: Manual via constructor (`LinksyController` takes `LinksyNode`, `ActivityStore`, `ServiceInfoStore`, `AppUpdate`)
- **Error handling**: Custom `LinksyException` with `kind` (core error code) + user-facing `message`; `TerminalRefused` for terminal-specific declines
- **Platform channel**: `LinksyPlatform._call<T>(method, args)` wraps `MethodChannel.invokeMethod`, returns `null` on `MissingPluginException` (tests)
- **Localization**: `tr` extension (from `ui/l10n.dart`), keys in `lib/l10n/app_*.arb`
- **Sealed classes**: Used for `SharedIn`, `LinksyEvent`, `DeviceKind`, `Presence` — enables exhaustive `switch`
- **Constants**: `const` constructors for data classes; top-level `const` for feature lists, ports, limits

### Rust
- **Edition**: 2024
- **Bridge**: `flutter_rust_bridge = "=2.13.0"` (pinned)
- **Core dependency**: `linksy-core` via local path (`../../Project Super Connectify/3rdparty/linksy-desktop/crates/linksy-core`)
- **Opaque types**: `#[frb(opaque)] pub struct LinksyNode { node: Node }`
- **Init**: `#[frb(init)] pub fn init_app()` sets up `tracing-subscriber` + `paranoid-android` (logcat)
- **Error mapping**: `kind(e: Error) -> String` maps core errors to `kind:message` strings for Dart
- **Serialization**: Core types cross as JSON (`serde_json`); Dart parses same shapes as desktop IPC
- **Runtime**: Dedicated `tokio::Runtime` (multi-thread) via `rt()`; `run()` helper spawns and maps errors
- **Android deps**: `paranoid-android` (logcat), `jni` (USB cable encoder handoff)

### Project-Specific Patterns
- **Feature flags**: `--dart-define=LINKSY_DEMO=true` enables `DemoNode` (no Rust/core)
- **Directories**: App-private storage for node data (`dataDir/node`), downloads (`Received/`), logs, decks, peer pictures
- **Preferences**: `SharedPreferences`-backed `Map<String, String>` via `LinksyPlatform.prefs()` / `setPref()`
- **Background**: Foreground service (`connectedDevice` type) + partial wake lock for heartbeats, transfers, USB
- **Pairing schemes**: `kdeconnectify://`, `connectify://`, `linksy://` (all handled)

## Important Files

| File | Role |
|------|------|
| `lib/main.dart` | App entry; platform init, node startup, controller creation, `runApp` |
| `lib/app/linksy_controller.dart` | Central state (3800+ lines): devices, activity, settings, prompts, sessions |
| `lib/core/linksy_node.dart` | `LinksyNode` abstract interface (300+ lines, 90+ methods) |
| `lib/core/rust_node.dart` | `RustNode` impl via `flutter_rust_bridge` generated code |
| `lib/core/demo_node.dart` | `DemoNode` for UI development (`--dart-define=LINKSY_DEMO=true`) |
| `lib/core/models.dart` | All data models: `DeviceInfo`, `DeviceView`, `NodeSettings`, `LinksyEvent` hierarchy, `Battery`, `TransferRequest`, etc. |
| `lib/app/platform.dart` | Android platform channel (`MethodChannel`), all native calls/streams |
| `rust/src/api/node.rs` | Rust bridge API: `start_node`, `LinksyNode` methods → `linksy_core::Node` |
| `flutter_rust_bridge.yaml` | Codegen config: `rust_input: crate::api`, `dart_output: lib/src/rust` |
| `android/app/build.gradle.kts` | Android config: namespace `org.kde.superconnectify`, minSdk/targetSdk from Flutter, signing, R8 shrink |
| `tool/build_rust.sh` | Builds Rust bridge for 3 ABIs → `android/app/src/main/jniLibs/` |
| `tool/release.sh` | Full release pipeline: analyze, test, build_rust, build APKs, tag, GitHub release, publish |

## Runtime/Tooling Preferences

- **Flutter**: Stable channel, Dart SDK `>=3.12.0`
- **Rust**: `rustup` with Android targets; `cargo-ndk` for NDK integration
- **Package manager**: `flutter pub` (pub.dev); `cargo` for Rust
- **Codegen**: `flutter_rust_bridge_codegen@2.13.0` (version pinned in `pubspec.yaml` + `Cargo.toml`)
- **Android**: NDK r28 (28.2.13676358), compileSdk/targetSdk from Flutter, Java 17, Kotlin JVM target 17
- **Signing**: Release key in `android/key.properties` (gitignored); v1+v2+v3 signing
- **Obfuscation**: R8 (`isMinifyEnabled = true`, `isShrinkResources = true`) + `--obfuscate --split-debug-info` for release

## Testing & QA

```bash
# Run all tests
flutter test

# Run specific test file
flutter test test/app_test.dart

# Run with coverage
flutter test --coverage
# Then: genhtml coverage/lcov.info -o coverage/html
```

**Test structure** (32 files in `test/`):
- Widget tests using `flutter_test` + `WidgetTester`
- `DemoNode` for deterministic UI tests (no Rust/core needed)
- Helper `frames(tester)` pumps 10×50ms for animations
- Tests cover: home screen, device page, incoming files, terminal resize, transfer bubble, share sheet

**Key test files**:
- `app_test.dart` — main app flows (home, device page, incoming files, terminal, transfers, share)
- `resume_test.dart` / `resume_flow_test.dart` — app resume/background handling
- `doctor_test.dart` — connection doctor checks
- `terminal_test.dart` / `terminal_keys_test.dart` — terminal input/keys
- `*_test.dart` per feature (deck, invite, battery, updates, etc.)

**No integration/e2e tests** — unit/widget only. Manual testing on device/emulator for USB, camera, microphone, display features.

---

**Reference**: `docs/android-app.md` — complete feature matrix, protocol compliance, limitations (§3), and changelog.