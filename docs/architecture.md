# PassFort — Architecture

**Status:** Living specification. M0–M3, M5 (sync) and M6 (the CLI on Linux and WSL2) are built, M4 was scaled back; `docs/runbooks/README.md` tracks each milestone.
**Revision:** 25 (2026-12-08). What changed in each revision: [Appendix A](#appendix-a--revision-history).

---

## 1. What this is

PassFort is a macOS-first password manager — with an iPhone client from M7 (§12) — with:

- a **C++ crypto core** that owns key derivation, the key hierarchy, authenticated encryption and the manifest MAC — and nothing else;
- a **Swift layer** that owns storage, the record model, sync and the SwiftUI presentation;
- **direct Swift↔C++ interoperability** across a deliberately tiny, byte-oriented seam — about a dozen functions, no Objective-C++ shim, no C wrapper library;
- **encryption at rest** as a hard requirement from day one, and **encryption in transit** (optional cloud sync) as a later phase;
- an **optional Azure backend** (§10) that only ever holds ciphertext, and a **portable CLI** (§11) that reuses the same vault format and the same crypto core on Linux, and later Windows, where the apps can't be installed.

### 1.1 Goals

1. A working GUI with CRUD over a database of `Account` records.
2. The local database is unreadable without the master password — including its metadata.
3. Optional sync where the server/cloud provider learns nothing but ciphertext sizes and timestamps.
4. **Learning goal:** understand, and be able to justify in writing, every cryptographic choice in §5 and §9. The ADRs in `docs/adr/` exist for that.
5. **Learning goal:** exercise Swift↔C++ interop on a seam small enough to get right and real enough to be worth doing.
6. **Learning goal:** stand up a minimal, cheap Azure backend — Functions + Table Storage + Static Web Apps, provisioned as code — that holds only ciphertext and costs approximately nothing at rest (§10).
7. ~~**Learning goal:** run the *same* crypto core in a browser via WebAssembly, and be able to explain exactly what end-to-end encryption in a web app does and does not buy you.~~ → **Withdrawn (rev 17, ADR-0010):** no web client. What it would have shown is written up in ADR-0006 and §11.1.

### 1.2 Non-goals (for now)

- **iPadOS-specific UI, App Store / TestFlight distribution, and anything else that needs the paid Apple Developer Program.** An **iPhone app is in scope as M7** (rev 11): a second native client, sideloaded with a free Personal Team (§14.19), that *joins* an existing vault over sync. The two apps share the core and an app-logic layer (`PassFortAppCore`, §4) — not views.
- **Browser extension, page autofill, OS credential-provider integration.** A hosted **web vault UI** was planned (rev 4–16) and is withdrawn (ADR-0010): on a machine without the apps, use the portable CLI (§11). An extension that reads other pages' DOM is a different, larger trust boundary and stays out.
- Multi-user vaults, sharing, or team features.
- Defending against an attacker who already has code execution as your user while the vault is unlocked (see §3).

### 1.3 Honesty clause

This is a learning project. Don't make it your primary password store until, at minimum, M8 (§12) is complete and you have a tested, verified backup/restore path. Rolling your own vault format is a good way to learn cryptography and a bad way to guarantee you can still read your data in five years. **Export-to-plaintext-under-explicit-confirmation is a security feature**, not a wart — build it in M2, not as a hardening-phase afterthought.

---

## 2. Layering

```mermaid
flowchart TB
    subgraph SwiftUI["Presentation — Swift"]
        UI["SwiftUI views — per platform (macOS, iOS from M7)<br/>Unlock · VaultList · AccountDetail · Settings"]
        VM["PassFortAppCore — shared by both apps<br/>lock-state machine · observable view models (@MainActor)"]
    end
    subgraph Vault["PassFortVault — Swift, no interop flag"]
        Repo["VaultRepository<br/>CRUD · search · tombstones"]
        DB["GRDB / SQLite<br/>schema · migrations · WAL"]
        Model["Account · SealedRecord · HLC"]
        Plat["URLSession sync client · SPKI-pinned transport<br/>(no Keychain — §14.18)"]
    end
    subgraph Bridge["PassFortCrypto — Swift, interop mode: Cxx"]
        Session["actor VaultSession<br/>throwing · Sendable · off-MainActor"]
    end
    subgraph Seam["The seam — ~12 noexcept functions, bytes only"]
        Facade["PFCrypto public headers<br/>opaque handles + free functions"]
    end
    subgraph Cxx["PFCrypto — C++, owns every key"]
        Keyring["Keyring<br/>Argon2id · HKDF · DEK wrap"]
        AEAD["Record AEAD<br/>XChaCha20-Poly1305 + AAD"]
        Mac["Manifest MAC<br/>streaming HMAC-SHA-256"]
        Botan["Botan 3 (static, amalgamated)"]
    end

    UI --> VM --> Repo
    Repo --> DB
    Repo --> Model
    Repo --> Session
    VM -.-> Plat
    Session --> Facade --> Keyring
    Facade --> AEAD
    Facade --> Mac
    Keyring --> Botan
    AEAD --> Botan
    Mac --> Botan
```

**The load-bearing rule:** **key material never leaves C++.** The KEK, the DEK, and every HKDF subkey live in `Botan::secure_vector` inside an opaque session handle and are zeroized when the session closes. Swift can ask the session to seal or open bytes; it can never ask it for a key.

**What does cross the seam, in both directions, is plaintext.** The master password goes in; decrypted record payloads come out. That is the deliberate trade made in ADR-0004, and §3.4 states what it costs.

---

## 3. Threat model

Write this down before writing code; every later decision points back here.

### 3.1 Assets

| Asset | Sensitivity |
|---|---|
| Account passwords, TOTP seeds, secure notes, security answers, memorable words | Critical — the whole point |
| Account titles, usernames, URLs | High — metadata leak is a real leak |
| Master password | Critical — compromise is total |
| DEK / KEK / subkeys | Critical |
| Vault header (KDF params, salt, wrapped DEK) — now also stored server-side for device bootstrap | Low-but-nonzero — an offline cracking target if the master password is weak, exactly as a stolen local vault file already is (A1) |
| Record count, sizes, modification times | Low-but-nonzero — accepted leak |

### 3.2 Adversaries in scope

| # | Adversary | Capability | Our defence |
|---|---|---|---|
| A1 | Device thief, vault locked | Full read of disk, Time Machine / iPhone backups | Argon2id-derived KEK; nothing decryptable without the master password |
| A2 | Cloud/sync operator (Azure, plus whoever runs the deploy) | Reads and modifies everything stored server-side; serves no client code (ADR-0010) | E2EE payloads; the server's only credential is `SHA-256(k_auth)`, nothing to crack (ADR-0009); every pulled record must `pf_open`, and a `seq` below the client's cursor is refused (§10.5); no client depends on server-delivered code (§11.4) |
| A3 | Passive network attacker | Reads traffic | TLS 1.3 + ATS; payloads already ciphertext |
| A4 | Active network attacker (MITM) | Substitutes certs, replays | Cert validation, optional pinning, AEAD + per-record versioning |
| A5 | Another local app, non-root, no debugger | Reads our files, our clipboard | File perms + sandbox; concealed pasteboard type; auto-lock; Quick Access's open-and-fill only *promises* each value and hands it over on paste, so the password isn't on the clipboard until it is pasted. In WSL2, `passfort-cli copy` / `fill` mark the Windows copy to stay out of clipboard history and the cloud clipboard (not yet checked on Windows, `m6-portable-cli.md` Phase 7) |
| A6 | Us, six months from now | Ships a format change that bricks the vault | Versioned format, forward-compatible migrations, tested restore |
| A7 | ~~Web supply chain~~ | — | Withdrawn with the web client (rev 17, ADR-0010). Dependency review for the CLI and the backend is the pinned lockfiles of §13.2 |

### 3.3 Out of scope (say so explicitly)

- Compromised OS/kernel, root-level malware, hardware implants.
- Keyloggers or screen recorders while you type the master password.
- Attacker with a debugger attached to the running, **unlocked** process. (Hardened runtime + no `get-task-allow` in Release raises the bar; it doesn't close it.)
- Rubber-hose / coercion.
- Side channels beyond what Botan's constant-time primitives already give us.

### 3.4 Accepted limitations

This section grew when the boundary moved (ADR-0004). Be precise about what was traded, because "we use C++ for security" is not a security property — *which bytes live where* is.

- **Decrypted record payloads live in Swift `Data`, which cannot be reliably zeroized.** Copy-on-write and ARC mean copies may exist that you don't control. Mitigations, in order of value: decrypt on demand rather than en masse; keep decrypted values scoped to a single view's lifetime; `resetBytes(in:)` on buffers you own before dropping them (best-effort, not a guarantee); auto-lock aggressively and tear down the whole object graph on lock.
- **The master password reaches C++ as bytes from a Swift `String`** typed into a `SecureField`. That `String` is unwipeable. Unavoidable in any Swift GUI, including one with no C++ at all.
- **The unlocked in-memory index holds decrypted titles/usernames in Swift** so the list view can search and sort (§8.3). This is the single largest concession versus the rev-1 design where C++ held the index. It is bounded — it holds titles, not passwords — and it is discarded on lock.
- Keys are still never in Swift. A memory dump of the unlocked process yields plaintext records; it does not yield the DEK, so it does not yield the *file*.
- `mlock` (via Botan's locking allocator) is best-effort. Botan locks one pool at startup, at most 512 KiB (`BOTAN_MLOCK_POOL_SIZE` lowers it) and capped by `RLIMIT_MEMLOCK`, and serves only allocations of 16–256 bytes from it. That covers every key and subkey. Anything larger, such as Argon2id's working memory, or anything past a full pool or a zero limit, falls back to ordinary memory without an error: still zeroized on free, but pageable. The module was missing from the vendored build until rev 18, so earlier builds locked nothing. macOS encrypts swap by default, which helps.
- Sync metadata (record count, ciphertext sizes bucketed to 256 B, update timestamps, HLC device ids, per-vault write frequency) is visible to the Azure Storage account.
- **A hostile sync server can withhold or delay other devices' writes.** It cannot forge, alter, roll back below a device's cursor, or replay a version a device has already seen (§10.5), but freshness is not provable through an untrusted relay.
- **The old master password keeps opening the server's copy until the DEK is rotated.** A password change or recovery only re-wraps the DEK, and DEK rotation is deferred past M5 (§9.5, open decision 20). A device that hasn't adopted the new header also keeps accepting the old password locally until its next unlock with the new one.
- **A re-registered device can resurrect a deleted record.** On a full resync (§10.5) a device re-uploads anything the server lacks rather than deleting on the server's word — a record deleted elsewhere while it was unregistered may reappear. Deliberate: the alternative lets a server delete your passwords.
- **The sync cursor lives in the vault file.** It inherits the file's rollback protection (`vault_version` vs `<db>.hw`), but an attacker who can edit the file in place *and* controls the server could lower it and hide a server rollback.
- **The certificate pins ship with the app.** If Azure moves the site to a CA outside the pinned keys (§9.4), sync stops with an explicit pinning error until the app is rebuilt with new pins. An availability cost, never a confidentiality one: the local vault keeps working.
- **The iPhone app's signature expires every ~7 days** (free Personal Team, §14.19). After that it won't launch until reinstalled from the Mac (`scripts/install_ios.sh`); the vault and sync cursor survive the reinstall. This is an availability cost, never a confidentiality one — the Mac app, and the CLI (M6) on any machine holding a copy of the vault, are the fallback when it lapses away from the Mac.
- **The portable CLI (M6) shows plaintext wherever it runs.** A secret printed on request lands in terminal scrollback, and a Linux or WSL machine you don't control sees every value you open on it, the same exposure as the Mac app on a borrowed Mac. Ubuntu's default `RLIMIT_MEMLOCK` (8 MiB) and WSL2's (64 MiB) both hold Botan's whole locked pool (`m6-portable-cli.md` 0.4, 0.7). Its TLS checks pins but not revocation: OpenSSL's default verification fetches no CRLs or OCSP, where the Mac uses the system's revocation policy (ADR-0010, ADR-0011, §11.4). In WSL2, `copy` and `fill` put values on the Windows clipboard, which can't tell the CLI when they are pasted: each one stays until Enter, the timeout or Ctrl-C, and clearing empties the clipboard even if something else was copied since.

---

## 4. Project layout

One Xcode project. The core lives in a **local Swift package** inside it, which is still "one project you open" but gets us: interop settings declared in `Package.swift` instead of fiddled into build settings, a `swift build` / `swift test` loop that's ~10× faster than Xcode for core work, and a natural home for a headless CLI.

```
PassFortApp/
├── PassFort.xcodeproj                    # at the repo root, next to Packages/
├── PassFort/                             # macOS app target sources (plain Swift; the .xcodeproj's synchronized group)
│   ├── PassFortApp.swift
│   ├── Features/{Unlock,VaultList,AccountDetail,Settings}/
│   └── Resources/  (Assets, PassFort.entitlements; Info.plist is generated — GENERATE_INFOPLIST_FILE)
├── PassFortiOS/                          # M7 — iPhone app target sources (plain Swift; synchronized group)
│   ├── PassFortiOSApp.swift
│   ├── Features/{Join,Unlock,VaultList,AccountDetail,AccountForm,PasswordGenerator,Settings}/
│   ├── Lifecycle/                        # scene-phase locking, app-switcher privacy cover
│   └── Support/                          # pasteboard (.localOnly + expiry), vault paths, signature expiry
├── Packages/
│   └── PassFortKit/                      # local SwiftPM package
│       ├── Package.swift
│       ├── Sources/
│       │   ├── PFCrypto/                 # ── C++ — keys and nothing else ──
│       │   │   ├── include/PFCrypto/     # PUBLIC boundary headers ONLY
│       │   │   │   ├── PFStatus.hpp
│       │   │   │   ├── PFBytes.hpp
│       │   │   │   ├── PFSession.hpp
│       │   │   │   └── PFManifest.hpp
│       │   │   ├── boundary/             # noexcept facade impl (catches everything)
│       │   │   ├── keyring/              # argon2id, hkdf, dek wrap, header codec
│       │   │   ├── aead/                 # record seal/open, AAD construction
│       │   │   ├── util/                 # secure memory, zeroize, canonical encoding
│       │   │   └── vendor/botan/         # <target>/botan_all.{h,cpp} + #if wrappers (NOT in include/)
│       │   ├── PassFortCrypto/           # ── Swift wrapper — the ONLY interop module ──
│       │   │   ├── VaultSession.swift    # actor; owns the C++ session handle
│       │   │   ├── KdfParameters.swift
│       │   │   ├── ManifestBuilder.swift
│       │   │   └── PassFortError.swift
│       │   └── PassFortVault/            # ── Swift — storage, model, sync (no interop) ──
│       │       ├── Database.swift        # GRDB setup, WAL, pragmas
│       │       ├── Migrations/
│       │       ├── Account.swift         # Codable payload + Sendable value types
│       │       ├── VaultRepository.swift # CRUD, search, tombstones
│       │       ├── VaultManifest.swift   # streams rows through PassFortCrypto
│       │       └── Sync/                 # M5 — HTTP sync client against the Azure API (§10.3)
│       │   └── PassFortAppCore/          # ── M7 — app logic shared by the macOS and iOS apps ──
│       │       ├── AppModel.swift        # lock-state machine (moved out of PassFort/Model/)
│       │       └── AutoLockPolicy.swift  # idle / grace rules; the platform observers stay in each app
│       └── Tests/{PFCryptoBoundaryTests,PassFortVaultTests,PassFortAppCoreTests}/
├── Tools/passfort-cli/                   # Swift executable: unlock, CRUD, dump, bench, sync; builds on Linux from M6 (§11)
├── native-tests/                         # CMake + Catch2 over PFCrypto internals
├── SyncAPI/                              # the sync contract: openapi.yaml + DTO fixtures (§10.3); one source of truth for every client and the server
├── scripts/{bootstrap.sh,build_botan.sh,calibrate_kdf.sh,install_app.sh,install_ios.sh}
└── docs/{architecture.md,adr/}
```

The Azure backend (§10) is not in this tree. Since rev 15 it lives in a separate private repository, `PassFortCloud` (`api/`, `infra/`, `site/`, its own CI and deploy workflow), which checks this repository out as a pinned `app/` submodule and reads the contract from `SyncAPI/`. The dependency runs one way: this repository builds and tests the client against the contract and `FakeSyncServer`, never against the server's code.

Six things to notice:

1. **Botan lives under `vendor/`, not `include/`.** SwiftPM exports only `include/` to dependents, so Botan's headers never reach Swift. The Swift compiler never parses 10 MB of template-heavy C++, and no Botan type can accidentally appear in the boundary.
2. **`PassFortCrypto` is the only module compiled with `.interoperabilityMode(.Cxx)`.** Not the app, and — new in rev 2 — not `PassFortVault` either. The interop surface is one small module of wrapper code.
3. **`PassFortVault` cannot import `PFCrypto`.** It has no interop flag, so a layering violation is a compile error rather than a code-review catch.
4. **`Tools/passfort-cli` is a Swift executable**, so it exercises the seam from M1 onward. The interop risk is retired in the first milestone, not discovered in the third.
5. **`Cloud/` contains no cryptography** — the Functions API moves sealed blobs and enforces auth, versioning and rate limits, nothing more (§10.3). **There is no `Web/`** (ADR-0010): the vault format has exactly one implementation of its crypto, the C++ core, hosted by Swift in the apps and in the CLI.
6. **`PassFortAppCore` (M7) is the only thing the two app targets share.** It holds app logic — the lock-state machine, auto-lock policy, view-model state — and imports no UI framework and has no interop flag. Views, pasteboard, lifecycle observers and file-location policy stay in each app target; a shared view layer full of `#if os(iOS)` is the thing this avoids. The iOS target is a *joining* client: vault creation, recovery, export and backup stay on the Mac.

```swift
// Package.swift — the shape that matters
.target(name: "PFCrypto"),                                    // no interop flag needed here
.target(name: "PassFortCrypto", dependencies: ["PFCrypto"],
        swiftSettings: [.interoperabilityMode(.Cxx)]),
.target(name: "PassFortVault", dependencies: ["PassFortCrypto",
                                              .product(name: "GRDB", package: "GRDB.swift")]),
.target(name: "PassFortAppCore", dependencies: ["PassFortVault", "PassFortCrypto"]),  // M7 — no interop, no UI
// platforms: [.macOS(.v14), .iOS(.v17)] from M7
```

### 4.1 Toolchain (verified on this machine, 2026-08-24)

| Component | Version | Note |
|---|---|---|
| Xcode | 26.6 (17F113) | ⚠️ `xcode-select -p` points at CommandLineTools — run `sudo xcode-select -s /Applications/Xcode.app` |
| Swift | 6.3.3 | C++ interop is stable here |
| clang | 21.0.0 | |
| Botan | 3.13.0 (Homebrew) | dev/prototyping only — ship the amalgamation (ADR-0001, amended 2026-08-30) |
| CMake | 4.4.2 | native tests + Botan build only, not in the app build graph |

Confirmed available by direct probe against Botan 3.12.0 (unchanged in 3.13.0; re-probe pending): `Argon2id`, `HKDF(SHA-256)`, `AES-256/GCM`, and `ChaCha20Poly1305` **with a 24-byte nonce** (i.e. XChaCha20-Poly1305 — valid nonce lengths reported: 8, 12, 24). Note Botan 3 exposes concrete algorithms through generic factory headers (`aead.h`, `kdf.h`, `pwdhash.h`), so write to `AEAD_Mode::create(...)` / `PasswordHashFamily::create(...)`, not to per-algorithm headers.

**iOS (M7)** needs no new tool: Xcode 26.6 ships the iOS SDK and Simulator, and `xcrun devicectl` installs to a paired iPhone. It does need an iPhone in Developer Mode and a free Personal Team signing identity (§14.19).

**Cloud toolchain (M5) and Linux toolchain (M6) — pin each version at first use.** Since rev 13 only Node is installed on the dev Mac; the rest runs in CI or in Azure Cloud Shell, never locally.

| Component | For |
|---|---|
| Node.js LTS | Azure Functions runtime — the backend has no second language |
| Swift toolchain on Linux | the M6 CLI build and tests, in CI (a pinned Swift container on a Linux runner) and in WSL2; the version is pinned in the M6 runbook |
| Azure CLI + Bicep | infrastructure as code; `az bicep` ships inside the CLI, no separate binary or state backend — **Cloud Shell and the deploy workflow only** |
| Azurite | Table emulator — **CI only**, as the `mcr.microsoft.com/azure-storage/azurite` service container; never an npm dependency |
| ~~Functions Core Tools, SWA CLI~~ | dropped (rev 13): the API's handlers run locally under a `node:http` dev server; real HTTP is tested against the dev resource group |

---

## 5. Cryptographic design (at rest)

Everything in this section lives in C++ and is unchanged by ADR-0004. The format is a property of the bytes, not of the language that writes them.

### 5.1 Key hierarchy

```mermaid
flowchart TB
    MP["Master password<br/>(crosses the seam once, as bytes)"]
    A["Argon2id<br/>salt 16B · m≈512 MiB · t=3 · p=4<br/>→ 64 bytes"]
    KEK["KEK (32B)<br/>wraps the DEK"]
    DEK["DEK (32B) — random<br/>stored wrapped in the vault header"]
    KR["k_record<br/>record AEAD"]
    KI["k_index<br/>blind indexes (deferred)"]
    KM["k_manifest<br/>anti-rollback MAC"]
    KA["k_auth (32B)<br/>sync login — ADR-0009"]

    MP --> A
    A -->|HKDF-Expand info='kek'| KEK
    KEK -->|AEAD unwrap| DEK
    DEK -->|HKDF info='rec'| KR
    DEK -->|HKDF info='idx'| KI
    DEK -->|HKDF info='mft'| KM
    DEK -->|HKDF info='sync-auth'| KA
```

Everything below `MP` in that diagram exists only inside the C++ session handle — with one deliberate exception: `k_auth` is copied out (`pf_session_auth_key`) because showing it to the sync server is its whole purpose (ADR-0009).

Why a DEK at all, rather than encrypting records straight with the KEK? Because **changing the master password must not mean re-encrypting the whole vault** — it only re-wraps 32 bytes. Same reason the industry does it. This is envelope encryption, and it's the single most useful pattern in the whole design.

Why is the sync credential derived from the **DEK** and not from the password? (rev 12, ADR-0009; up to rev 11 it was a second output of the Argon2 run.) A password-derived credential makes whatever the server stores an offline-cracking target at Argon2 cost — only a PAKE (OPAQUE/SRP) avoids that — and it changes with every password change or recovery, which then needs a credential-rotation flow. `k_auth` is a 256-bit key derived from a random DEK: the server keeps `SHA-256(k_auth)`, which is useless to crack; it survives password changes and recovery because they only re-wrap the DEK; and a device can only compute it after a successful unwrap, so a forged header yields nothing. It is domain-separated from `k_record` / `k_manifest` by HKDF and reveals nothing about them. The cost: it is a bearer credential that only a DEK rotation replaces.

### 5.2 KDF parameters

Argon2id, calibrated on *this* machine to ~500–1000 ms, then **stored in the vault header**. Never hardcode — a vault written on a 2029 machine must still open on a 2019 one, and the only way that works is if the parameters travel with the data. `scripts/calibrate_kdf.sh` measures; the header records `m_kib`, `t`, `p`, `salt`.

Starting point: `m = 512 MiB, t = 3, p = 4`. Memory-hardness is what buys resistance to GPU/ASIC cracking, so prefer raising `m` over `t`.

### 5.3 Vault header (plaintext, versioned)

```
magic            "PFV\x01"           4B
format_version   u16                  (1)
vault_uuid       16B
kdf_id           u8   (1 = argon2id)
kdf_m_kib        u32
kdf_t            u32
kdf_p            u32
kdf_salt         16B
wrap_alg         u8   (1 = XChaCha20-Poly1305)
slot_count       u8   (1 = password only, 2 = password + recovery key)
slot[0]          wrap_nonce 24B ‖ wrapped_dek 32B ‖ tag 16B    — KEK from Argon2id(password)
slot[1]          wrap_nonce 24B ‖ wrapped_dek 32B ‖ tag 16B    — KEK from HKDF(recovery_key);
                                                                 present iff slot_count == 2
created_at       i64
```

**Every slot's DEK wrap uses the canonical bytes of every preceding field — through `slot_count` — as AAD.** That binds each wrapped DEK to the KDF parameters *and* to `slot_count`, so an attacker can neither hand you a header claiming `m = 8 KiB` to make cracking cheap nor strip `slot[1]` and rewrite `slot_count` to `1` — either edit fails the tag check. Parameter-downgrade and slot-stripping are the classic attacks on this structure; AAD is the classic defence. Both slots wrap the **identical** DEK, so a recovery-key session is byte-identical to a password session. The recovery slot ships in M2 (§5.6, ADR-0007); it was folded into format v1 rather than a v2 bump because no vault had shipped.

**C++ owns both the encoding and the decoding of this header**, and Swift treats it as an opaque blob stored in one `vault_meta` row. Swift never constructs canonical bytes that something else will authenticate — that's a footgun, and keeping it inside C++ costs exactly two boundary functions.

### 5.4 Record format

```
plaintext  = JSON/CBOR{ title, username, password, url, notes, totp_seed, tags, ... }   // full schema: §7.2
nonce      = 24 random bytes
aad        = vault_uuid ‖ record_uuid ‖ record_version(u64) ‖ schema_version(u16)
ciphertext = XChaCha20-Poly1305(k_record, nonce, plaintext, aad)
sealed     = nonce ‖ ciphertext ‖ tag        ← the single BLOB Swift stores
```

Swift serializes the payload (§14.5) and hands C++ the plaintext bytes plus the four AAD components as typed parameters. **C++ assembles the AAD**, so its canonical layout is defined in exactly one place and Swift cannot get it subtly wrong.

**Why XChaCha20-Poly1305 over AES-256-GCM**, given Apple silicon has AES hardware? Because of the nonce. With multiple devices writing after a sync, no single counter is authoritative, so nonces must be random. A random 96-bit GCM nonce has a birthday-bound problem you have to reason about; a random 192-bit XChaCha nonce does not — collision probability is negligible forever. We're trading a few microseconds per record for one entire class of catastrophic bug. AES-256-GCM stays in the format as `wrap_alg`/`rec_alg` value 2 so the choice is revisitable.

**Why the AAD binds identity and version:** without it, an attacker with file access can swap the ciphertext of your bank record onto your throwaway-forum record (both decrypt fine, both authenticate fine — AEAD only proves *this blob* is intact, not *where it belongs*), or restore last month's ciphertext for a rotated password. Binding `record_uuid` kills the swap; binding `record_version` kills the per-record rollback.

**Everything sensitive is encrypted, including the title, username and URL.** Plaintext columns are limited to `uuid`, `version`, the HLC (`updated_at` + counter + device), `is_deleted`, local sync bookkeeping (§8.1), and blind-index columns that stay `NULL` until a feature needs them (open decision 20).

### 5.5 What AEAD does *not* protect: the manifest

Per-record AEAD proves each record is intact. It says nothing about the *set* of records. An attacker with file access can delete a record wholesale, or restore an older copy of the entire database file, and every remaining record still verifies.

So the vault stores:

```
manifest_mac = HMAC-SHA-256(k_manifest,
                 vault_version(u64) ‖ Σ_sorted-by-uuid( uuid ‖ version ‖ SHA-256(ciphertext) ))
```

verified at unlock. Deletion, reordering, and whole-file rollback all become detectable.

Because `k_manifest` never leaves C++, Swift computes this by **streaming**: `mac_init` on the session, then `mac_update(uuid, version, sealed_bytes)` per row in UUID order, then `mac_finish`. Swift decides the iteration order; C++ does the hashing and holds the key. `vault_version` is a monotonic counter whose highest-seen value Swift caches outside the file, in the `<db>.hw` sidecar (§14.18), so a full-file rollback is caught even though the rolled-back file is internally consistent.

This is the part most hobby password managers get wrong, and it's the most instructive thing in the whole design.

### 5.6 Recovery

Losing the master password means losing everything — that is the design working correctly, and it is also how people lose their data. Provide, in M2:

- a **recovery key**: 256 random bits from the system CSPRNG, rendered **Crockford Base32** in `XXXX-XXXX-…` groups, which wraps a *second* copy of the DEK in header slot 1 (`slot_count = 2`; §5.3, ADR-0007). Its KEK comes straight from `HKDF-SHA-256(recovery_key, info="pf-rk-v1")` — no Argon2id, because 256 CSPRNG bits are already a full-strength key. Shown once at vault creation, never stored. Seam: `pf_recovery_wrap` / `pf_recovery_open` (§6.2).
- a **plaintext export** behind an explicit typed confirmation, so escaping the format is always possible.

---

## 6. The seam

About a dozen functions. This is the whole interop surface, and keeping it this small is the decision ADR-0004 records.

### 6.1 Rules

Derived from a spike run against this machine's toolchain (Swift 6.3.3); the pattern in §6.3 is **verified working end to end**.

1. **Nothing at the seam may throw.** C++ exceptions do not propagate into Swift; they trap the process. Botan throws on essentially every error path, including the one you hit most often in normal use — a wrong master password. Every boundary function is `noexcept` and wraps its body in `try { ... } catch (...) { return Status::Internal; }`.
2. **Return status codes.** `PFStatus` is a plain `enum class : int32_t`; `PassFortCrypto` translates it into a Swift `Error`.
3. **Opaque handles for owned memory.** Forward-declare in the header, define in the `.cpp`. Swift sees a pointer it can only touch through our functions.
4. **Free functions, not methods, for anything returning a pointer.** Swift 6 will not import a C++ member function returning a raw pointer — the member silently doesn't appear, with a confusing "has no member" error.
5. **Marshal bytes explicitly.** Don't rely on automatic STL bridging: in the spike, `Array(cxxVector)` and `std.string(swiftString)` both failed to compile, even with a named typealias. A `(pointer, size)` pair copied into `Data` is one `memcpy` instead of per-element bridging, and never surprises you across toolchain updates.
6. **POD only across the seam.** Fixed-width integers, raw pointers, and structs of those. No `std::string`, `std::vector`, `std::optional`, smart pointers, templates, or inheritance.
7. **Free through the seam, zeroizing on the way.** `pf_bytes_free` wipes before `delete`.
8. **`import PFCrypto` appears in exactly one Swift module.**

### 6.2 The surface

```
// session lifecycle — keys are born and die inside these
pf_kdf_calibrate(target_ms)                                   -> KdfParams
pf_vault_create(password*, len, KdfParams)                    -> BytesResult   // header blob
pf_session_open(header*, len, password*, len)                 -> SessionResult // opaque handle
pf_session_rewrap(Session*, new_password*, len)               -> BytesResult   // new header
pf_session_close(Session*)                                                     // zeroizes

// record crypto — AAD assembled inside
pf_seal(Session*, uuid16*, version, schema, plaintext*, len)  -> BytesResult
pf_open(Session*, uuid16*, version, schema, sealed*, len)     -> BytesResult

// manifest — streaming, because k_manifest can't leave
pf_mac_init(Session*)                                         -> MacResult
pf_mac_update(Mac*, uuid16*, version, sealed*, len)           -> Status
pf_mac_finish(Mac*)                                           -> BytesResult   // 32B
pf_mac_free(Mac*)

// buffers
pf_bytes_data(Bytes*) / pf_bytes_size(Bytes*) / pf_bytes_free(Bytes*)
```

Later additions, same shape: `pf_recovery_wrap` / `pf_recovery_open` (M2 — fill / read header slot 1, ADR-0007), `pf_session_vault_uuid` (M2 — copy out the plaintext §5.3 vault_uuid, for export and sync), `pf_session_auth_key` (M5 — copy out `k_auth`, ADR-0009). `pf_blind_index` is deferred until a feature reads a blind index (open decision 20).

Note what is *not* here: no record type, no query, no collection, no string. The seam speaks bytes and integers.

### 6.3 The validated pattern

```cpp
// include/PFCrypto/PFBytes.hpp
#pragma once
#include <cstdint>
#include <cstddef>

namespace pf {

enum class Status : int32_t {
  Ok = 0, BadInput = 1, Locked = 2, AuthFailed = 3,
  NotFound = 4, Unsupported = 5, Internal = 99
};

class Bytes;                                  // opaque; defined in the .cpp
struct BytesResult { Bytes* _Nullable handle; Status status; };

const uint8_t* _Nullable pf_bytes_data(const Bytes* _Nullable) noexcept;
size_t         pf_bytes_size(const Bytes* _Nullable) noexcept;
void           pf_bytes_free(Bytes* _Nullable) noexcept;   // zeroizes, then frees

}
```

```swift
// PassFortCrypto — the only module that knows C++ exists
import PFCrypto
import Foundation

@inlinable
func consume(_ r: pf.BytesResult) throws -> Data {
    guard r.status == pf.Status.Ok, let h = r.handle else { throw PassFortError(r.status) }
    defer { pf.pf_bytes_free(h) }
    return Data(bytes: pf.pf_bytes_data(h)!, count: pf.pf_bytes_size(h))
}
```

### 6.4 Concurrency

`VaultSession` is an `actor`. Argon2id at 512 MiB blocks for the better part of a second — it must never run on `@MainActor`. The C++ session is **not** thread-safe by design (one owner, no locks); the actor is what makes that safe, and it's cheaper to reason about than mutexes inside C++.

`PassFortVault` is a separate actor owning the database connection. Swift value types (`Account`, `SealedRecord`) are `Sendable` structs; the C++ handle never escapes `VaultSession`.

### 6.5 The seam on other hosts

The §6.1 rules are host-neutral: nothing throws across the boundary, status codes not exceptions, POD only, bytes as `(pointer, size)`, opaque handles. The Linux CLI (§11) reaches the core through the same Swift wrapper and the same C++ interop, so it needs no seam change. ADR-0006 planned a second host, `pfcrypto.wasm` for a browser; that was withdrawn in rev 17 (ADR-0010) and nothing in the seam was built for it.

---

## 7. Data models

Every record exists in three shapes, and most of the design depends on not confusing them:

- the **envelope** — the plaintext columns of a `records` row (§8.1). All that SQL can filter on, all that sync moves. It carries identity, ordering, and the sealed blob, and nothing §3.1 rates above "Low".
- the **payload** — the bytes inside `sealed`. Readable only by a live C++ session, and only for as long as `pf_open` takes to hand the plaintext back. Everything sensitive is here.
- the **domain object** — `Account`: the envelope and the decrypted payload merged, held in memory while the vault is unlocked, bound to by the SwiftUI layer.

```mermaid
flowchart LR
    subgraph Row["records row — SQL and sync see this"]
        Env["uuid · version · schema_version<br/>updated_at · is_deleted · blind indexes"]
        Blob["sealed<br/>nonce ‖ ciphertext ‖ tag"]
    end
    Payload["AccountPayload<br/>title · username · password<br/>totp · notes · security questions · …"]
    Acct["Account<br/>in memory, unlocked only"]
    Blob -->|pf_open| Payload
    Payload -->|pf_seal| Blob
    Env --> Acct
    Payload --> Acct
```

All model types are `Sendable` value types living in `PassFortVault` (§4). `Account` and `AccountPayload` never reach `PassFortCrypto` — it sees bytes and integers only (§6.2) — and `PassFortVault` never sees a key.

### 7.1 `SealedRecord` — the envelope

```swift
struct SealedRecord: Sendable, Identifiable {
    var id: UUID              // 16B, the records PRIMARY KEY — this is the account_id
    var version: UInt64       // monotonic per record; bound into the AEAD AAD (§5.4)
    var schemaVersion: UInt16 // payload schema; also in the AAD
    var sealed: Data          // nonce ‖ ciphertext ‖ tag — opaque, straight out of pf_seal
    var isDeleted: Bool       // tombstone; the row survives until every device has acked (§8.2)
    var updatedAt: HLC        // conflict clock (§9.3) — MUST stay plaintext
    var blindTitle: Data?     // idx_title — keyed blind index (k_index, §5.1); deferred, stays nil (open decision 20)
    var blindURL: Data?       // idx_url
}
```

**Why exactly these fields are plaintext and nothing else is.** Sync orders records by `updatedAt` and walks them by `id`/`version` without unlocking; the manifest MAC (§5.5) folds over `id ‖ version ‖ SHA-256(sealed)` in `id` order. None of that may need a key. Everything else a record knows — title, URL, all of it — is in the payload, per §5.4.

**`account_id` is the record UUID.** The payload carries no id of its own: identity is the envelope's job, and a second copy inside the ciphertext is just a thing that can drift.

**`schemaVersion`, for M2, is one vault-wide value** in the `schema_version` table rather than a per-row column. A format or schema change re-seals every record in a single migration — the same machinery as DEK rotation (§9.5) — and steps the global value. Promote it to a `records` column only if incremental re-seals ever become necessary.

### 7.2 `AccountPayload` — the sealed record

The `plaintext` of §5.4: a `Codable` struct, serialized to JSON for M2 (§14.5), padded to a length bucket (§14.7), then sealed. Never parsed in SQL, never crosses into `PassFortCrypto` as anything but bytes.

```swift
struct AccountPayload: Codable, Sendable {
    var schemaVersion: UInt16                 // mirrors the AAD value so a bare payload self-identifies

    // MARK: core credential
    var title: String                         // account_title — the one always-required field
    var username: String?
    var password: String?
    var email: String?                        // when the login identifier is an address, not a handle
    var urls: [URL]                            // urls[0] canonical; the rest match alternate login hosts
    var notes: String?                        // freeform, potentially long — the reason §14.7 padding exists

    // MARK: additional factors
    var totp: TOTPConfig?                      // supersedes the bare totp_seed sketched in §5.4
    var securityQuestions: [SecurityQuestion]
    var memorableWord: String?                // UK-bank "memorable word / memorable information"
    var pin: String?                          // a short secondary secret, separate from the password
    var recoveryCodes: [String]               // one-time 2FA fallback codes

    // MARK: lifecycle — encrypted metadata, deliberately not envelope columns
    var createdAt: Date                        // created_time
    var passwordChangedAt: Date?              // feeds the stale-password audit and rotation (§9.5)
    var passwordHistory: [PasswordHistoryEntry]   // last N old password *values*; still fully secret
    var revisionHistory: [RevisionEntry]     // last M edits: which field *names* changed, per version
    var usedAt: Date?                         // last autofill/copy — see the write-amplification note
    var expiresAt: Date?                      // credentials with a hard expiry

    // MARK: organisation / UX
    var category: AccountCategory             // .login for everything in M2
    var tags: [String]
    var favorite: Bool
    var iconHint: String?                     // a host or an SF Symbol name; cosmetic only

    // MARK: audit — computed client-side, cached in the record
    var strength: PasswordStrength?           // zxcvbn-style, recomputed on every edit
    var breach: BreachStatus                  // .unchecked until an explicit, opt-in HIBP lookup

    // MARK: extensibility
    var customFields: [CustomField]           // the escape hatch for whatever the fixed schema doesn't name
    var conflictOf: UUID?                     // set on the losing side of an HLC merge (§9.3)

    // MARK: forward-compat
    var unknown: [String: JSONValue]         // keys a newer schema wrote; preserved verbatim on re-seal
}
```

**Why the lifecycle timestamps sit in the payload, not in columns.** `updatedAt` has to be plaintext — sync needs it. `createdAt`, `passwordChangedAt` and the rest do not; nothing outside a live session reads them, so they stay encrypted. Creation and rotation dates are precisely the "metadata leak is a real leak" case from §3.1.

**`passwordHistory` and `revisionHistory` are written by `VaultRepository`, not the caller.** Every `update` diffs the pre- and post-mutation payload: a changed password pushes the *old value* onto `passwordHistory` and stamps `passwordChangedAt`; any change at all prepends a `RevisionEntry` naming the fields that moved (names only — no values, so the log stays small and doesn't scatter secrets). `create` seeds a `["created"]` entry, `delete` a `["deleted"]` one. Both arrays are newest-first and capped (24 password values, 50 revisions) so a script hammering one record can't unbound the sealed blob. This is the minimal version of §7.7's "per-field history" — deliberately not a full field-level audit log.

**The JSON keys are part of the on-disk format.** The wire form is snake_case (`memorable_word`, `security_questions`, `password_history`), pinned by an explicit `CodingKeys`. Renaming a Swift property costs nothing; renaming its key is a format change — schema bump, ADR, re-seal migration.

**The `unknown` bag is the defence against A6 (§3.2).** When a device one schema version behind opens a record, edits it, and re-seals, the fields the newer schema added must survive the round trip. The decoder gathers unrecognised keys into `unknown`; the encoder writes them back out. This is why the payload decoder is permissive, not strict. (`JSONValue` is a small enum over the JSON value space.)

**`usedAt` is a write-amplification trap.** Touching it on every clipboard copy turns a pure read into a new `version`, a fresh `sealed` blob, a manifest re-MAC, and a sync push. **Resolved (§14.11): M2 leaves `usedAt` `nil` and never writes it.** "Last used" moves to a local-only sidecar, outside the sealed payload, when the GUI in M3 first needs a recently-used list. The field stays in the schema so a future writer (or another host) can still populate it.

**Only `title` is required.** A record with a title and one note is a valid secure note; a record with only `totp` is a valid authenticator entry. `category` drives presentation, not validation.

**`Account` is the two halves joined.**

```swift
struct Account: Sendable, Identifiable {   // what VaultRepository hands the UI
    var id: UUID              // == SealedRecord.id, the account_id
    var version: UInt64
    var updatedAt: HLC
    var isDeleted: Bool
    var payload: AccountPayload            // the decrypted body
}
```

`VaultRepository` builds an `Account` by running `pf_open` on a `SealedRecord` and pairing the plaintext with the envelope's identity fields; a save runs the reverse — serialize `payload`, `pf_seal`, bump `version`, restamp `updatedAt`, re-MAC the manifest — as one transaction (§8.2).

### 7.3 Sub-models and enums

```swift
struct TOTPConfig: Codable, Sendable {
    var secret: Data                 // base32-decoded shared seed
    var algorithm: TOTPAlgorithm     // .sha1 by default; .sha256/.sha512 do turn up
    var digits: Int                  // usually 6, sometimes 7–8
    var period: Int                  // seconds; 30 by default
    var issuer: String?
    var label: String?
}

struct SecurityQuestion: Codable, Sendable {
    var question: String
    var answer: String               // a maiden name, a street, a school — exactly what to encrypt
    var caseSensitive: Bool          // default false; a few verifiers insist
}

struct PasswordHistoryEntry: Codable, Sendable {
    var password: String             // an old value, kept so an old backup stays openable
    var replacedAt: Date
}

struct RevisionEntry: Codable, Sendable {   // one line of the per-account change log (§7.2)
    var version: UInt64
    var at: Date
    var changed: [String]            // field *names* only — "password", "tags", "created", "deleted"
}

struct CustomField: Codable, Sendable, Identifiable {
    var id: UUID
    var label: String
    var value: String
    var kind: CustomFieldKind
    var concealed: Bool              // mask in the UI even while the record is open
}

struct PasswordStrength: Codable, Sendable {
    var score: Int                   // 0–4
    var guessesLog10: Double
}

enum AccountCategory: String, Codable, Sendable, CaseIterable {
    case login, bankAccount, paymentCard, identity, secureNote,
         wifi, softwareLicense, server, database, apiCredential, other
}

enum CustomFieldKind: String, Codable, Sendable {
    case text, secret, url, email, phone, date, otp, boolean
}

enum TOTPAlgorithm: String, Codable, Sendable { case sha1, sha256, sha512 }

enum BreachStatus: Codable, Sendable {
    case unchecked
    case clear(checkedAt: Date)
    case breached(count: Int, checkedAt: Date)
}
```

`AccountCategory` past `.login` is placeholders. Whether categories become real **item types**, each with its own field set (the 1Password model), or stay a label on one universal `AccountPayload`, is §14.10.

### 7.4 Vault-level models

```swift
struct HLC: Codable, Sendable, Comparable {          // §9.3
    var wallMillis: UInt64
    var counter: UInt32
    var deviceID: UUID
}

struct KdfParameters: Codable, Sendable, Equatable { // the Swift view of the header's kdf_* fields (§5.3)
    var kdfID: UInt8         // 1 = argon2id
    var memoryKiB: UInt32
    var iterations: UInt32   // t
    var parallelism: UInt32  // p
    var salt: Data           // 16B
}

struct ManifestState: Sendable {                     // §5.5
    var vaultVersion: UInt64
    var mac: Data            // 32B, from pf_mac_finish
}
```

`KdfParameters` is plain-old-data and is the one model type that crosses the seam — `pf_kdf_calibrate` returns it as the POD `KdfParams` (§6.2). Everything else in §7 stays inside `PassFortVault`.

The **vault header** (§5.3) gets no Swift model, on purpose: C++ owns its encode and decode, Swift keeps the bytes in one `vault_meta` row and never looks inside. `vault_meta` is a typed key/value table:

| key | value | written by |
|---|---|---|
| `header` | the §5.3 blob | `pf_vault_create`, `pf_session_rewrap` |
| `manifest_mac` | 32B | every write transaction (§8.2) |
| `vault_version` | u64, monotonic; high-water mark also mirrored to the `<db>.hw` sidecar (§5.5) | every write |
| `kdf_calibration` | last `pf_kdf_calibrate` result, kept for reuse at rewrap | Settings |
| `sync_config` *(M5)* | JSON `{ endpoint, vaultId, enabledAt }` — no secrets | enable / join / disable sync |
| `sync_cursor` *(M5)* | u64 — highest server `seq` fully ingested (§10.5) | every ingest commit |
| `sync_header_version` *(M5)* | u64 — server `headerVersion` the local header matches (§9.5) | header push / adopt |
| `header_dirty` *(M5)* | `0x01` while a local header change hasn't reached the server | recovery-key rotation, recovery |
| `pending_header` *(M5)* | `u64 headerVersion ‖ header` — a newer server header, adopted at the next unlock | pull |

### 7.5 Sync and derived models

```swift
struct SyncEnvelope: Sendable {          // one `rec_` entity on the server (§9.1, §10.2); the pull DTO
    var recordUUID: UUID                 // (the vault is the Table partition, not a field)
    var version: UInt64
    var hlc: HLC
    var sealed: Data                     // byte-identical to the local BLOB — sync adds no crypto
    var isDeleted: Bool
    var seq: Int64                       // server-assigned, per-vault, gap-free; the pull cursor (§10.5)
    var writer: UUID                     // device that wrote this version
}

struct PushRecord: Sendable {           // one element of a push batch (§10.3)
    var recordUUID: UUID
    var baseVersion: UInt64              // the version this edit started from; 0 = must not exist yet
    var version: UInt64                  // > baseVersion
    var hlc: HLC
    var sealed: Data
    var isDeleted: Bool
}

struct DeviceInfo: Codable, Sendable {   // one `dev_` entity: HLC identity + purge bookkeeping (§10.5)
    var deviceID: UUID                   // per install, stored outside the vault file
    var name: String                     // "MacBook Air"
    var platform: String                 // macos · ios · cli · web
    var lastSeq: Int64                   // highest seq this device has confirmed pulling
    var lastSeenAt: Date?
}
```

Two types are computed, never sealed, never stored in `records`:

```swift
struct AccountSummary: Sendable, Identifiable {   // the unlocked in-memory index of §3.4 / §8.3
    var id: UUID
    var title: String
    var username: String?
    var host: String?         // urls.first?.host — enough to draw a row, not the whole URL
    var tags: [String]
    var favorite: Bool
    var category: AccountCategory   // mirrors AccountPayload.category (§7.3) — drives sidebar grouping
    var isConflict: Bool
    var isDeleted: Bool
    var lastUpdated: Date     // the plaintext envelope updated_at — "deleted on" for a tombstone, recency sort
    var hasPassword: Bool     // presence only — lets a list row offer copy buttons without a decrypt
    var hasOneTimeCode: Bool
}

struct AuditFinding: Sendable {                   // computed on demand (PasswordHealth.swift), never stored
    enum Kind { case weak(score:), reused(count:), old(since:), expired(on:), expiringSoon(on:), insecureURL }
    var kind: Kind
    var account: UUID
}
```

`VaultRepository.audit` decrypts the vault **inside the actor** and returns only findings — account ids and what is wrong, never a password value. Strength is a rough offline estimate on zxcvbn's 0–4 scale, recomputed per audit rather than cached in `AccountPayload.strength` (caching would re-seal every record — the `usedAt` trap, §7.2). `breached` (an opt-in HIBP range query) waits for the network entitlement in M5; `missingTOTP` was dropped — without knowing which sites offer 2FA it flags nearly everything.

`AccountSummary` holds **no secret** — no password, no TOTP, no note, no security answer. That bound is the whole reason §3.4's "decrypted titles in Swift" concession is tolerable. The index is rebuilt on every unlock (one `pf_open` per record) and dropped with the repository on lock.

### 7.6 Recovery and export

```swift
struct RecoveryKey: Sendable {           // §5.6
    var raw: Data    // 32B CSPRNG; shown once at vault creation, Crockford Base32 in 4-char groups, never stored
}
```

Recovery is header **slot 1** (`slot_count = 2`, §5.3; ADR-0007) — not a record, not a Swift-side construct. C++ wraps and unwraps both slots; its KEK is `HKDF(raw)`, no Argon2id.

```swift
struct PlaintextExport: Codable {        // §1.3, §5.6 — behind a typed confirmation
    var schemaVersion: UInt16
    var exportedAt: Date
    var vaultUUID: UUID
    var accounts: [ExportedAccount]      // AccountPayload + { id, version, updatedAt }, decrypted
}
```

The export mirrors `AccountPayload` field-for-field plus the envelope identity. "Escaping the format is always possible" (§1.3) only holds if the escape hatch emits something a human, or a five-line import script, can actually read.

**Import** is the way in: `PasswordSafeImport` reads Password Safe's plain-text export (tab-separated, columns matched by name), maps what the model has — title and group, username, email, password, URL, notes, one-time code, created / password-changed / expiry dates, password history — and names every unmapped column that held a value rather than dropping it silently. The parsed `ImportPlan` is plaintext and lives only until the import is written. `VaultRepository.importAccounts` writes the whole batch in **one** transaction with one manifest re-MAC (§8.2), each record seeded with an `["imported"]` revision. Likely duplicates (same title or host, same username) are skipped by default. Other managers' formats are added when there is a real export to build against.

**Vault-to-vault import** copies accounts out of another PassFort vault (a dev vault into the everyday one). `VaultImport.plan` opens the source **read-only** — no migration, no rollback-mark write, and a recovery key opens it without consuming its slot — checks its manifest MAC, refuses a source with the target's `vault_uuid` (the vault itself or a copy of it) or a schema other than this build's, and decrypts its live accounts into the same `ImportPlan`. Each payload drops its `revisionHistory` and `conflictOf` (both refer to the source); password history and dates come across. `importAccounts` then re-seals them under the target's DEK with new ids: a sealed blob cannot move as is, since its AAD binds the source record's id and version (§5.4). The rollback check is skipped on the source — a rolled-back source only offers older accounts, and nothing in either vault is overwritten.

### 7.7 What isn't modeled yet

- **Attachments.** A record pointing at a separately-sealed blob (`attachmentUUID → sealed file`, its own row) is the obvious M5+ extension; `AccountPayload` gains `attachments: [AttachmentRef]`. Not before then — file handling is its own pile of problems.
- **Passkeys / WebAuthn.** A private key you sign with and never disclose is a different storage shape from a password. Parked with the browser-extension non-goal (§1.2).
- **Per-field history beyond the password.** `passwordHistory` (old password values) and `revisionHistory` (which field *names* changed, per version) exist and are written on every edit (§7.2). A *full* field-level audit log — old and new values for every field, every version — stays YAGNI: the name-only log answers "when did I last touch this?" without duplicating secrets across dozens of entries or unbounding the payload.

---

## 8. Storage (Swift)

GRDB over SQLite, in `PassFortVault`. GRDB gives explicit SQL, real migrations, and no opinion about our BLOB-shaped schema — SwiftData would fight us on all three. Raw `libsqlite3` via C interop is a viable zero-dependency alternative if you'd rather not take the dependency (§14.6).

### 8.1 Schema

```sql
CREATE TABLE records (
  uuid        BLOB PRIMARY KEY NOT NULL,   -- 16B
  version     INTEGER NOT NULL,            -- monotonic per record; in the AEAD's AAD
  sealed      BLOB NOT NULL,               -- nonce ‖ ciphertext ‖ tag, straight from pf_seal
  is_deleted  INTEGER NOT NULL DEFAULT 0,  -- tombstone, for sync
  updated_at  INTEGER NOT NULL,            -- HLC wall-clock millis
  idx_title   BLOB,                        -- blind index (deferred, stays NULL — open decision 20)
  idx_url     BLOB,
  -- migration v2 (M5): the rest of the HLC, and what the server has confirmed
  hlc_counter    INTEGER NOT NULL DEFAULT 0,
  hlc_device     BLOB    NOT NULL DEFAULT x'00000000000000000000000000000000',
  synced_version INTEGER,                  -- version the server last confirmed; NULL = never pushed
  synced_seq     INTEGER                   -- server seq of that version
);
CREATE TABLE vault_meta   (key TEXT PRIMARY KEY, value BLOB NOT NULL);  -- header, manifest_mac, vault_version, sync_* (§7.4)
CREATE TABLE schema_version(version INTEGER NOT NULL);
```

A row is **dirty** — waiting to be pushed — when `synced_version IS NULL OR synced_version != version`. Migration v2 is a GRDB schema migration, not a format change: no sealed byte changes, `schema_version` stays 1, and the manifest MAC (which covers `uuid`, `version`, `sealed`) is untouched. The sync columns sit outside the MAC and may be updated in a plain transaction; anything the MAC covers changes only through the §8.2 write path.

Swift never inspects `sealed`. It is opaque bytes that go to and from `pf_seal` / `pf_open`.

### 8.2 Invariants

- `PRAGMA journal_mode=WAL`, `PRAGMA synchronous=FULL`.
- **Every write is one transaction that updates the row *and* the manifest MAC.** They must never diverge — this is the main correctness risk the design introduces, and it needs a test that kills the process mid-write.
- Deletes are tombstones (needed for sync); `compact` purges them once all devices have acknowledged.
- Migrations are forward-only, numbered, and each is tested against a checked-in fixture vault. Any change to the *format* (§5.3, §5.4) gets an ADR; changes to the *schema* just get a migration.
- A vault is a package, `<Name>.pfvault`, holding `vault.sqlite` (`0600`) and its sidecars; the package's name is the vault's name. It lives in `~/Library/Application Support/PassFort/` or in a folder the user chose, and the app opens it where it is, switching between vaults without restarting. A new or joined vault is a separate package; what a restore or a move replaces is kept beside it as `<Name> (before … <time>).pfvault`. Backups are named `passfort-<Name>-<vault-uuid>-<UTC time>.sqlite`.
- A bare `vault.sqlite` from an earlier version stays valid for the CLI. The app converts it at its first unlock: copy, unlock the copy, switch, then move the old files to the Trash.

### 8.3 Search, and what it costs

Titles and usernames are inside the ciphertext, so they can't be queried in SQL. At unlock, `VaultRepository` opens every record and builds an in-memory index of `(uuid, title, username, url)` for the list view. Searching and sorting happen there.

That index is decrypted, in Swift, and unwipeable — the concession named in §3.4. It holds no passwords (those stay sealed until a detail view asks for one record). It is dropped on lock, along with the whole repository object.

At hobby scale — thousands of records, a few hundred KB — this is a millisecond of work. It would need rethinking at hundreds of thousands.

---

## 9. Sync and encryption in transit (M5)

### 9.1 Shape

The server stores opaque blobs. It never sees a key.

```
{ record_uuid, version, hlc, sealed, is_deleted, seq, writer }      per vault; §7.5 SyncEnvelope
```

`sealed` is byte-identical to the local BLOB — the sync layer moves exactly what storage holds, and needs no crypto of its own. `seq` is a per-vault, gap-free counter the server assigns on every record write; it is the **sync cursor** (a client pulls records with `seq > cursor`) and the server-side half of anti-rollback (§10.5). It is **not** the local `vault_version` (§5.5): that one counts commits on one device and is guarded by the `<db>.hw` sidecar; the cursor is stored in `vault_meta`, so every ingest commit protects it too. The **vault header** (§5.3) lives in the vault's control row with its own `headerVersion`, so a new device (the iPhone, or a CLI on another machine) can fetch it, run Argon2id, and bootstrap — and header changes propagate (§9.5).

A sync run, in order: open a session with `k_auth` (§10.4) → pull every page since the cursor, require each record to `pf_open`, reconcile (§9.3) and ingest each page as one §8.2 commit → push or fetch a changed header → push every dirty row (§8.1) in atomic batches → purge clean tombstones locally. Sync only runs while the vault is unlocked: it needs the session for `k_auth`, for `pf_open` and for the MAC. The step-by-step algorithm and every edge case are in `docs/runbooks/m5-sync.md` Part A.

The security of sync does **not** rest on TLS. TLS protects against A3/A4 (network attackers); the payload encryption protects against A2 (the operator). Understanding that these are two independent layers solving two different problems is the main lesson of this phase.

### 9.2 Backend choice

The **reference backend is a custom Azure deployment** — Functions + Table Storage + Static Web Apps, detailed in §10. It's chosen for the learning goal (§1.1), and because it keeps sync off Apple-only infrastructure: the same HTTP API serves the native apps, the portable CLI (§11) and any later non-Apple client, and it drops the CloudKit entitlement and the Apple Developer Program dependency for sync. The cost is that we now own auth, device registration, rate limiting and server ops — kept deliberately minimal (§10).

**CloudKit private database** remains a documented alternative: it removes all of that server-side work in exchange for Apple-platform lock-in, and stays the fallback in ADR-0005 if the custom backend ever costs more attention than it teaches. Either way the server holds only ciphertext — that property is the point, and it does not depend on which backend wins.

### 9.3 Conflicts

Hybrid Logical Clocks per record: `(wall_ms, counter, device_id)`. Last-writer-wins on the HLC, with the loser preserved as a conflict copy (`AccountPayload.conflictOf`, §7.2) rather than discarded — silently losing a password is worse than showing two.

The server's job here is only to *detect* a race: every pushed record carries the `baseVersion` it was edited from, and if the server's current version differs the whole batch is refused with `409` and the conflicting ids. The client then pulls, applies the rules below locally, and pushes again. The server never merges.

A conflict is "both sides changed since the common base" (local row dirty, remote `version` > the local `synced_version`). Then:

- payloads equal (ignoring history) → take the remote, no copy;
- remote HLC wins → local row becomes the remote; the local payload survives as a conflict copy if it was live;
- local HLC wins → re-seal the local payload at `remote.version + 1` (the AAD binds `version`, §5.4, so a version change is a re-seal) and push it; the remote payload survives as a conflict copy if it was live;
- a tombstone wins over a live edit → the delete stands **and** the edit survives as a conflict copy. An edit is never lost to a concurrent delete.

A conflict copy is a new record (new UUID, version 1) with `conflictOf` set; it syncs like any other row, and the GUI badges it until the user keeps one side or both.

### 9.4 Transport hardening

- TLS 1.3 only; App Transport Security left at its strict defaults (never add an ATS exception). Static Web Apps terminates TLS with a managed certificate, so there is no TLS config to write — only to verify.
- Certificate pinning from the native app: evaluate trust normally, then require an **SPKI** hash from the served chain to match a pin. Static Web Apps' certificate is Azure-managed and renewed on Azure's schedule, so pin the **CA keys** in the chain, not the leaf. The first deploys (rev 16) served leaf → "Microsoft TLS G2 RSA CA OCSP NN" → "Microsoft TLS RSA Root G2", with a different issuing CA on each site, so the durable pin is the root's key and the issuing CA is pinned alongside it, never alone. A pin failure stops sync with an explicit error — never a silent fallback. Pins are a bundled resource (`PassFort/Sync/SyncPins.txt`; for the CLI, `--pins` or `~/.config/passfort/pins`), so updating them needs no code change, only a rebuild. The web client cannot pin (the browser owns TLS) — another reason it is the lower-trust client.
- Understand and be able to explain: ECDHE forward secrecy, the AEAD ciphersuites TLS 1.3 kept and why it dropped CBC, chain validation, and why pinning is an availability risk as much as a security control.

### 9.5 Key rotation

Rotating the master password re-wraps the DEK only (`pf_session_rewrap`); so do recovery and recovery-key rotation. **With sync on, each is a header change**: the device sets `header_dirty` and pushes the header against its `sync_header_version` (`409` if another device changed it first). Other devices fetch it as a `pending_header` and adopt it at their next unlock — the typed password is tried against the pending header first, then the local one, with a banner if only the old one opened. `k_auth` doesn't change (it hangs off the DEK, ADR-0009), so sync never stops.

Rotating the *DEK* means re-sealing every record, and with sync it also means devices receiving records sealed under a key they don't have yet. Doing that safely needs a key-generation id in the header and the AAD — a **format change** with its own ADR and re-seal migration — and a re-registration of `SHA-256(k_auth')`. **Deferred past M5** (open decision 20). Until then the old master password plus the server's copy still opens every record (§3.4).

---

## 10. Cloud backend (Azure)

This is §9's sync backend made concrete. Its code lives in the private `PassFortCloud` repository (rev 15, §4); this section stays its specification, and `Cloud/…` paths below are that repository's `api/`, `infra/` and `site/`. The design rule for the whole section: **the server is a dumb, untrusted key/value store with a change feed.** It authenticates callers, assigns `seq`, enforces per-record version monotonicity, and rate-limits. It never holds a key and never opens `sealed`. Everything here is A2 by construction (§3.2).

### 10.1 Footprint and cost

Two required resources, plus an optional identity gate.

**What "Static Web Apps" means here.** It is the Azure resource that hosts the sync API, and nothing else. The Mac app, the iPhone app and `passfort-cli` all call the Functions under `/api/v1`; no client is served from it (ADR-0010). The `site/` folder in `PassFortCloud` is a one-line placeholder page plus `staticwebapp.config.json`. SWA is used because its Free tier bundles managed Functions, a managed TLS certificate and a stable hostname at $0 (ADR-0005). Read "SWA-hosted" anywhere in these docs as "the Azure Functions API endpoint".

| Resource | Tier | Role |
|---|---|---|
| Azure Static Web Apps | Free | hosts the managed Functions API, the only thing it serves; managed TLS and hostname; optionally gates the API behind a login |
| Storage account (Table + a little Blob) | Standard LRS, Hot | the vault store |
| Microsoft Entra ID | Free (optional) | coarse identity gate / DoS speed bump in front of the API |

| Line item | At personal scale | Monthly |
|---|---|---|
| Static Web Apps Free | 100 GB egress, managed certs, managed functions | $0 |
| Functions (Consumption or SWA-managed) | 1M executions + 400k GB-s free every month, far above a personal sync load | $0 |
| Table Storage | a few MB of data, thousands of transactions/mo | **< $0.10** |
| **Total** | | **rounds to $0** |

The only ways this costs real money are egress far past hobby scale or adding an always-on resource (App Service, Cosmos DB, AKS, a VM) — so don't. Set an **Azure budget alert at $5** anyway; a learning project must not be able to surprise you. Start on an Azure free account or Azure for Students credit.

The API runs as **SWA managed Functions**, which have no managed identity and no VNet integration: they reach Table Storage with a connection string that Bicep computes (`listKeys()`) and writes straight into the SWA app settings, so it never touches GitHub or a file. Besides that, the app settings hold exactly two secrets — the JWT signing key and the enrollment secret (§10.4) — supplied from GitHub secrets at deploy. Not provisioned on purpose: a standalone Function App, Key Vault (managed Functions can't reference it), Front Door, a custom domain. Optional App Insights stays off by default, behind a 0.1 GB daily cap when on — a logging pipeline is one more place a secret could leak (§13.1). The full resource list is `docs/runbooks/m5-sync.md` A.1.

**Region: `eastus2`** (rev 16). `westeurope` refused the first deployment outright (a capacity rule on newer subscriptions), and `eastus2` is the nearest Static Web Apps region that validated. It costs no confidentiality (the server holds sealed records and a key hash only) and about 0.1 s per request from Europe.

### 10.2 Storage model

Table Storage, one table `vaults`, **one partition per vault** (`PartitionKey = vaultId`):

```
RowKey "meta"          seq:Int64 (last assigned) · headerVersion:Int64 · header:Binary (§5.3)
                       authKeyHash:Binary(32) (SHA-256 of k_auth) · purgedThroughSeq:Int64
                       failedAuthCount:Int32 · lockedUntil:DateTime? · createdAt:DateTime
RowKey "rec_<uuid>"    version:Int64 · hlcWall:Int64 · hlcCounter:Int32 · hlcDevice:String
                       sealed:Binary · isDeleted:Bool · seq:Int64 · writer:String
RowKey "dev_<uuid>"    name:String · platform:String · lastSeq:Int64 · lastSeenAt:DateTime
```

- **Everything a vault owns shares a partition, so one Table transaction (≤ 100 operations, ≤ 4 MiB) updates records and the `meta` counter atomically.** A push of up to 99 records plus the `meta` update is all-or-nothing, and `seq` is gap-free and never reused.
- **ETags give optimistic concurrency:** the push reads `meta` and each target record, checks every `baseVersion`, then submits the transaction with `If-Match` on all of them; a racing writer makes it fail and the Function retries (bounded, then `503`). Clients never see or store ETags — `baseVersion` is the client-facing precondition (§9.3).
- **Size limits shape the format at the edge:** a Binary property is ≤ 64 KiB, so `sealed` is capped at 65,320 bytes (`40 + 256·255`, the largest padded size that fits, §5.4); a larger record is `413`. A sealed login record is ~0.5–4 KB.
- **Framing check** on every write: `len ≥ 296` and `(len − 40) % 256 == 0` (24-byte nonce ‖ 256·k ciphertext ‖ 16-byte tag). A client-bug tripwire, not a crypto check.
- "Changes since s" is a filtered scan of one partition (`seq gt s`, `rec_` prefix); personal scale keeps it one page. Blob Storage stays the alternative for attachments (§7.7, §14.12).

### 10.3 The sync API

Nine vault endpoints plus a health check. TypeScript Azure Functions under SWA's `/api` prefix (the local `npm run dev` server serves the same paths). The contract lives in `SyncAPI/openapi.yaml` and is the one source of truth for all three clients.

```
GET    /api/v1/health                                    no auth   -> { ok, apiVersion }
POST   /api/v1/vaults                                    enroll    { vaultId, header, authKey, device }      -> 201 { seq, headerVersion } | 409
POST   /api/v1/vaults/{id}/session                       body key  { authKey, device }                       -> { token, expiresAt, seq, headerVersion, purgedThroughSeq } | 401 | 429
GET    /api/v1/vaults/{id}/header                        no auth   -> { header, headerVersion }
PUT    /api/v1/vaults/{id}/header                        JWT       { header, baseHeaderVersion }             -> { headerVersion } | 409
GET    /api/v1/vaults/{id}/changes?since={seq}&limit=    JWT       -> { records[], seq, hasMore, headerVersion, purgedThroughSeq } | 410
POST   /api/v1/vaults/{id}/changes                       JWT       { records: [PushRecord] } (1–99, ≤ 3 MiB) -> { applied[], seq } | 409 { conflicts[] }
GET    /api/v1/vaults/{id}/devices                       JWT       -> { devices[] }
DELETE /api/v1/vaults/{id}/devices/{deviceId}            JWT       -> 204
DELETE /api/v1/vaults/{id}                               JWT       -> 204 (whole partition)
```

- **One write path for records:** the batch push (§10.2). A `409` writes nothing. A pull returns records ascending by `seq`, at most `limit` (≤ 500), with `hasMore`, and records the caller's `dev_.lastSeq = since`.
- The server never requires, accepts, or stores a key. Every request schema is closed (`additionalProperties: false`), so a body carrying `dek`, `password` or any unknown field is `400` — that closure *is* the guarantee, and a contract test asserts it.
- Errors are `{ error: <stable code>, message }`; messages never echo bodies. Logs carry method, route, status, latency and a vaultId prefix — never headers, bodies, `authKey`, tokens or `sealed`.
- Two runtime dependencies: `@azure/functions` and `@azure/data-tables` (rev 13: `jose` dropped). Node's built-in `crypto` hashes the auth key, compares in constant time and signs the HS256 session token — auth plumbing, not vault cryptography (§4 note 5).
- Endpoint-by-endpoint semantics, the push algorithm and the contract-test list: `docs/runbooks/m5-sync.md` A.3 and Phase 4.
- **Why not skip Functions?** Clients could hit Table Storage directly with short-lived SAS tokens — but you still need one compute endpoint to mint them, and SAS can't enforce `seq` monotonicity or rate limits. The thin API is worth the small complexity and is better Azure practice (§14.13).
- **Backend language: TypeScript**, not C#. It was chosen so the web client and the API would share a language; the web client is withdrawn (ADR-0010), but the API is built and tested, and one language, one set of DTOs generated from `openapi.yaml` and one toolchain (Node) still hold. The Azure learning value — the Functions programming model, Bicep, Storage, Static Web Apps — is identical either way.

### 10.4 Auth

**ADR-0009.** The credential is `k_auth = HKDF-Expand(DEK, "sync-auth")` (§5.1). No identity provider on the critical path, no password-derived value ever reaches the server.

1. **Create** (`POST /vaults`, once, when sync is enabled): the client sends the header and `k_auth`; the server stores `SHA-256(k_auth)` in `meta`. Creation requires the `X-PassFort-Enroll` header to match the enrollment secret in app settings, so the public endpoint can't be used to fill the storage account.
2. **Session** (`POST /vaults/{id}/session`): the client sends `k_auth` over TLS (SPKI-pinned, §9.4); the server hashes it and compares in constant time; success returns a 15-minute HS256 JWT bound to `{ vault, device }` and registers/updates the device row. The token travels in an `X-PassFort-Token` header, not `Authorization`: Static Web Apps replaces `Authorization` before a managed Function sees it (rev 16). The token lives in client memory only; on `401` the client opens a new session. No refresh or device tokens — sync runs only while unlocked, and an unlocked device can always re-derive `k_auth`.
3. **Abuse limits:** from the 5th consecutive failed session the vault backs off `2^(n−5)` minutes (capped at 1 h, `429 Retry-After`); a success resets it. A wrong key and an unknown vault get the same `401`.
4. **`GET /header` is unauthenticated** — a joining device needs the KDF salt before it has the DEK. The 122-bit random vaultId is the capability, and the header is the same offline target an A2 adversary already holds (§3.1).

What this buys: a full Azure breach yields `SHA-256` of a 256-bit key — nothing to crack; password changes, recovery and recovery-key rotation need no credential update (they only re-wrap the DEK); and a forged header can't harvest anything because `k_auth` only exists after a successful unwrap. What it costs: `k_auth` is a bearer credential replaced only by a DEK rotation (deferred, §9.5); whoever obtains it can read and overwrite sealed blobs, though never decrypt or forge one. Static Web Apps' built-in login can still sit in front of the API later as a coarse DoS gate — orthogonal to this.

### 10.5 Anti-rollback against a real server

`seq` is server-assigned. Each client keeps its **cursor** — the highest `seq` it has fully ingested — in `vault_meta['sync_cursor']`, written in the same commit as the records it covers, so the file's own rollback protection (`vault_version` vs the `<db>.hw` sidecar, §5.5) protects the cursor too. On every sync the native client:

- asserts the `seq` returned by the session and by every page is `≥ cursor`, or the server has rolled the vault back → sync stops with an explicit error;
- requires every pulled record to `pf_open` before anything from its page is applied — a forged or altered record rejects the page;
- ignores any record whose `version` is not above what it already holds — a replayed old version changes nothing;
- never deletes a local row because the server lacks it: a full resync re-uploads instead (below).

What the server *can* still do is withhold or delay other devices' writes — freshness is not provable through an untrusted relay (§3.4). **Caveat:** strict anti-rollback under genuinely concurrent multi-writer needs more thought; for the real usage here (you, a few devices, rarely simultaneous) HLC last-writer-wins plus the cursor floor is enough.

**Tombstones and resync.** At session open the server purges tombstones every registered device has pulled (`seq ≤ min(dev.lastSeq)`) and raises `purgedThroughSeq`; a client whose cursor is below that gets `410` and does a full resync: pull everything, reconcile, then push every local row the server lacks — re-upload, never delete (§3.4: a record deleted elsewhere can reappear on a long-absent device). Locally, a tombstone is purged once it is clean (the server has it).

### 10.6 Infrastructure as code, and the local loop

- **Bicep**, not Terraform: it ships inside `az`, needs no separate binary and no state backend, and practising Azure is the point. `Cloud/infra/main.bicep` provisions the Static Web App, the Storage account, and the budget alert (§14.14).
- **Local development spends nothing and installs nothing but Node** (rev 13). The handlers are plain functions over a `VaultStore`: locally they run under a zero-dependency `node:http` dev server on an in-memory store, and the tests drive them the same way. The Table-backed run happens in CI (Azurite service container); real HTTP and the managed Functions host are exercised in the dev resource group, behind the $5 budget. One-time Azure setup runs in Cloud Shell.
- One GitHub Actions workflow: `az deployment` for infra, the Static Web Apps deploy action for the API. It runs by hand from `main`, with the environment and git ref as inputs: `PassFortCloud` is private on GitHub Free, which gives it no deployment environments, so per-environment values are `_DEV` / `_PROD` repository secrets (rev 16). Teardown is `az group delete` — M5 is done only when teardown leaves no orphan resources.

---

## 11. Portable CLI

> Formerly "Web client". Withdrawn in rev 17 (ADR-0010); the browser design and its reasoning stay in ADR-0006, and the rev 16 text is in git history. The section number is kept so references hold.

The vault is reachable on a machine where the Mac and iPhone apps can't be installed by running `passfort-cli` there: Linux first, a Windows machine through WSL2 from the day the Linux build works, native Windows later and only if needed. It is the CLI that already exists (unlock, CRUD, export, backup and restore, `sync`) against the same SQLite vault, the same sync engine and the same API. No command, format, protocol or seam changes.

### 11.1 Why a CLI, not a web client

A web UI can't decrypt on the server without the server seeing plaintext, so the browser would have to run the core itself. Then the page's code is delivered by whoever operates the server, who could deliver code that captures the master password on the next unlock. Strict CSP, Subresource Integrity and pinned builds raise the cost without closing that. A CLI is code you built or installed yourself, so nothing the server sends can change what it does. It also avoids a second crypto host: Emscripten, a `Web/` tree, a browser anti-rollback cache the code-serving origin could wipe, and a three-core agreement suite.

### 11.2 What the port replaces

Built in M6 (`m6-portable-cli.md` Phases 2–7). Everything outside this table builds on Linux as it is. Apple platforms keep their side of each row, so the Mac build is unchanged.

| Apple platforms | Linux |
|---|---|
| SPKI pinning: `URLSession` with `PinnedTransport` (`Security`, `SecTrust`) | `CurlTransport` over the C target `CLinuxTLS`: libcurl with an OpenSSL verify callback, normal chain verification and then an SPKI pin anywhere in the verified chain. TLS 1.3 floor, no redirects, the same timeout. Fails closed on a wrong pin, on a pinned non-https request (before sending) and when libcurl isn't on OpenSSL (§9.4, ADR-0011). `HTTPSyncAPI` picks one through the `SyncTransport` protocol |
| `CryptoKit` SHA-256 (the pin hash) and HMAC (`OneTimeCode`) | libcrypto through `CLinuxTLS`, behind `PlatformCrypto` (ADR-0011) |
| `os` `OSAllocatedUnfairLock` | `Locked`, over `NSLock`, with the same `withLock` shape (`Synchronization.Mutex` needs macOS 15) |
| `URL.applicationSupportDirectory` | `PlatformPaths`: Foundation's lookup, the XDG data home. The CLI keeps its own files under `~/.config/passfort/` on both |
| the Botan amalgamation, configured for `--os=macos --cpu=arm64` | a second one from `build_botan.sh linux-x86_64`, committed under `vendor/botan/linux-x86_64/` next to `macos-arm64/` and picked by `#if` (ADR-0001 amendment, 2026-10-29). Arm64 Linux only if a machine needs it |
| the CLI's clipboard: `NSPasteboard`, concealed and promised | in WSL2, the Windows clipboard through `powershell.exe` and a .NET `DataObject` with the history and cloud exclusions; `explorer.exe` opens the site. Plain Linux has none: `copy` and `fill` refuse and point at `get` |
| `platforms: [.macOS(.v14)]` in `Package.swift` | unchanged; `CLinuxTLS` and the system libcurl, libssl and libcrypto are linked `.when(platforms: [.linux])`, and the target compiles to nothing on Apple platforms |
| GRDB | builds and passes against the system `libsqlite3`. Native Windows support is unverified |

### 11.3 Windows

WSL2 runs the Linux build, so a Windows machine is covered as soon as Linux is. It is also the only Linux environment the maintainer has (no native Linux machine), so WSL2 is the primary M6 target, not a convenience, and the M6 checkpoints run in it. The vault lives inside the WSL filesystem, not under `/mnt/c`. The spike (`m6-portable-cli.md` 0.7) found that WAL does work under `/mnt/c` for a single process, which this section expected it not to. It didn't test two processes on one vault, or a Windows program opening the file while the CLI holds it, and WSL's locks aren't promised to mean anything to Windows. That is the same reason the live vault never sits on a NAS (`m3-vault-management.md`), and nothing in the CLI needs a Windows path.

The CLI is built where it runs, with Swift installed through `swiftly` and the distribution's `-dev` packages (README, *The CLI on Linux and WSL2*). There is no copied binary: `--static-swift-stdlib` can't link a C++-interop target, and the static Linux SDK has no SQLite (`m6-portable-cli.md` 0.6).

A native Windows build is a separate, optional step, taken only if WSL2 is ever unavailable on a machine: its own Botan amalgamation, Swift with C++ interop on Windows, and a check that GRDB builds there. None of it is planned in detail.

### 11.4 Trust model

The CLI is the same trust tier as the native apps: it runs code you built or installed, and the server ships none of it. The anti-rollback mark is the same `<db>.hw` file next to the database, which the server cannot reach (§10.5). What it adds is exposure rather than a weaker guarantee, recorded in §3.4: secrets printed on request reach terminal scrollback, and a machine you don't control sees the plaintext of any vault you open on it.

### 11.5 Tests and CI

The package's suites run on Linux in the `linux` job (§13.2): the Apple-only suites drop out, and their Linux twins (`LinuxPinningTests`, `CurlTransportTests`) take their place; `CLinuxTLS`'s callers also run under ASan with leak checking. Fixture vaults written on macOS open on Linux, and a Linux-written vault opens on the Mac (`m6-portable-cli.md` 0.3); that replaces the "three cores agree" rule of ADR-0006. The two-device check runs by hand: the CLI in WSL2 and the Mac app, through `rg-passfort-dev` with pins (Phase 6).

---

## 12. Roadmap

| Milestone | Deliverable | Done when |
|---|---|---|
| **M0** Toolchain spike | Swift calls a `noexcept` C++ function; bytes round-trip via the §6.3 pattern | ✅ pattern already proven in a scratch package; port it into the repo |
| **M1** Crypto core + seam | Botan amalgamation builds; Argon2id calibrated; keyring, HKDF subkeys, seal/open, manifest MAC; `PassFortCrypto` actor over the full §6.2 surface | `passfort-cli seal` / `open` works **through Swift**; KATs + tamper tests green |
| **M2** Vault + storage | GRDB schema, migrations, repository, manifest wiring, **recovery key, plaintext export** | CLI does full CRUD; restore-from-backup verified |
| **M3** GUI | SwiftUI unlock, list, detail, edit; auto-lock; search over the in-memory index | GUI CRUD works against a real vault |
| **M4** Platform integration | Keychain + Touch ID unlock; hardened runtime; entitlements; concealed pasteboard; lock on sleep | Release build passes notarization dry-run |
| **M5** Sync (Azure) | `Cloud/infra` Bicep → Storage + SWA-hosted Functions; the §10.3 API; `k_auth` (ADR-0009); schema v2; native sync engine + CLI `sync`; HLC conflict copies; header propagation for recovery and recovery-key rotation; sync settings, join flow and conflict UI in the app (blind indexes and DEK rotation deferred — open decision 20) | Two machines converge through Azure; conflicts surface in the UI; `az group delete` leaves no orphans |
| **M6** Portable CLI | `passfort-cli` builds and passes the package suites on Linux; the Apple-only pinning, hash and lock code replaced; a second Botan amalgamation (ADR-0001 amendment); a `linux` CI job; runs on Windows through WSL2 (§11) | A Linux or WSL machine joins the dev vault, pulls it, reads and edits a record, and a Mac sees the edit; a macOS-written fixture vault opens on Linux and the reverse |
| **M7** iOS client | `PassFortKit` builds for iOS; shared `PassFortAppCore` (lock-state machine, view models) extracted from the macOS app; `PassFortiOS` target sideloaded with a free Personal Team; join an existing vault over sync; unlock / list / detail / edit / generator; lock on background + app-switcher privacy cover + Data Protection `.complete`; `scripts/install_ios.sh` weekly re-sign | The iPhone and a Mac converge through Azure; an edit on either appears on the other after sync; a re-sign keeps the vault and the sync cursor |
| **M8** Hardening | Fuzz the boundary and the header codec; zeroization audit of the core; threat-model review including **the iOS client and the Linux CLI**; release checklist | You'd trust it with your own passwords |

Four notes on sequencing:

- **The whole seam is built and exercised in M1**, through a Swift CLI. If interop is going to be a problem, you find out in week one rather than week eight. That's the main practical win from ADR-0004.
- **Build M1 and M2 entirely through `passfort-cli`.** Seconds-long iteration on crypto, and it forces the vault layer to be genuinely UI-independent.
- **Spike the Azure backend before M5 lands** (§15) — one Function + Table Storage on Azurite, `passfort-cli` pushing and pulling sealed blobs. Same move as M0: retire the "custom backend is a second project" fear early.
- **M7 depends on M5, not on M6.** The iPhone and the Linux CLI are independent consumers of the same API, so M7 can be built before M6 if the phone is wanted first. M7 changes nothing below the app layer — no format, seam or API change; if the phone needs the server to behave differently, that is an M5 bug.

### 12.1 Exit criterion for C++

Stated up front, while it's cheap to be honest: **if at the end of M1 more of your time went into the seam than into the cryptography, drop C++ and reimplement the crypto in Swift** (vendoring a C Argon2, since neither CryptoKit nor swift-crypto has one). The vault format in §5 is language-agnostic by construction, so that port is mechanical. You would keep everything learned about encryption and lose only the interop experiment — which will have answered its own question by then.

Since rev 17 (ADR-0010) only Swift hosts the core, in the apps and the CLI, so this criterion touches nothing else: there is no browser port to move with it.

---

## 13. Testing, CI, and release

### 13.1 Test matrix

| Layer | Approach |
|---|---|
| Crypto primitives | Known-answer tests from RFC 9106 (Argon2), RFC 8439 (ChaCha20-Poly1305), RFC 5869 (HKDF), in `native-tests/`. Never trust a wrapper you haven't KAT'd. |
| Vault format | Round-trip properties; **tamper tests** — flip one bit in nonce / ciphertext / tag / AAD input / header and assert `AuthFailed`, not a crash and not success |
| Seam | Fuzz every boundary function with null pointers, zero lengths, huge lengths, closed sessions, double frees — it must return `BadInput`, never trap |
| Anti-rollback | Delete a row behind the app's back → manifest check fails. Restore an old DB file → `vault_version` check fails. A simulated malicious server (`FakeSyncServer` adversarial modes) → rewound `seq` is refused, a flipped bit rejects the page with nothing applied, a replayed old version is ignored, a dropped record is re-uploaded on resync, a forged header fails the unwrap with no session call made. Never a silent acceptance, never a local deletion. |
| Sync API | Contract tests against `openapi.yaml`, run on the in-memory store locally and on Azurite in CI: `409` on a stale `baseVersion` with nothing written, gap-free `seq` under concurrent pushes, pagination, `410` after purge, wrong key / expired token / cross-vault token → `401`, lockout backoff, enrollment secret, closed request schemas (a key-shaped field is `400`), framing and size limits, a redacting logger. |
| Sync engine | `Reconciler` table tests (one per §9.3 rule), `SyncEngine` convergence against an in-memory `FakeSyncServer` (two repositories, offline edits on both, delete-vs-edit, paging, cancellation leaves both vaults verifying), header propagation, the schema v1 → v2 fixture. Plus a scripted two-device CLI drill against the local dev server and then the dev resource group, and a check of the Swift client's recorded requests against the shared DTO fixtures. |
| Backend ↔ client | `passfort-cli` and the apps push/pull against the local dev server, then the dev resource group; two clients converge; conflict copies appear on both. |
| Storage | Swift tests over `VaultRepository`: transaction atomicity, tombstones, mid-write kill test |
| Migrations | Checked-in fixture vaults per format version, opened by every later build |
| Swift layer | XCTest against `PassFortVault`; UI state machines (locked/unlocking/unlocked/error) |
| iOS client *(M7)* | `PassFortAppCoreTests` under `swift test` and on the iOS Simulator; the crypto + storage suites re-run on the Simulator; a join against a stub server serving a forged cheap-KDF header must fail the unwrap **before** any auth response is sent; vault directory is Data Protection `.complete`. By hand on a device: lock on background, app-switcher cover, conflict drill, re-sign survival. |
| Linux CLI *(M6)* | The package's suites on Linux (`PassFortVaultTests`, `PFCryptoBoundaryTests`, `PassFortCLITests`), with `LinuxPinningTests` and `CurlTransportTests` in place of the `SecTrust` and `URLSession` ones; the native KATs agree with macOS; fixture vaults written on macOS open on Linux and the reverse; the pinning replacement fails closed on a wrong pin (§9.4). By hand, in WSL2: the two-device check with the Mac app as the other device, a wrong pin, and the Windows clipboard |

Two rules worth stating up front: **a decrypt failure must be indistinguishable from a wrong password** (no error-message oracle — `pf_open` returns `AuthFailed` for both), and **no secret ever reaches a log or a crash report** — audit that deliberately, because the default behaviour of every logging system is to be helpful.

### 13.2 Continuous integration

**Status:** built through M5, plus `linux` from M6 — `.github/workflows/ci.yml` runs the `swift`, `native`, `linux`, `deps`, `lint` and `secrets` jobs on every push; `ios` and `web` join with their milestones (§13.4). The `cloud` job, the Bicep lint and the deploy workflow moved to `PassFortCloud` with the backend (rev 15). It follows from ADR-0001 and ADR-0005 rather than from an ADR of its own.

At this scale CI earns its keep by doing one thing well: **proving that a fresh checkout still builds and passes every check in §13.1 on a machine that is not yours.** A solo project accumulates "works because of something I installed months ago" faster than any other kind of rot, and a clean runner is what catches it.

**Provider: GitHub Actions**, already assumed by §10.6. One `ci.yml` for the per-push checks below, a separate tag-triggered `release.yml` for §13.3.

**Principles**

- **CI verifies, it never generates.** `scripts/build_botan.sh` (ADR-0001) and `scripts/calibrate_kdf.sh` (§5.2) are run by hand and their output committed. CI compiles the *committed* amalgamation and fails if it will not build; it never re-runs `configure.py`.
- **Runs on every push to `main` and every PR.** The git convention here is mainline-focused and solo, so routine work lands directly on `main` and the value of CI is the clean-machine signal, not a merge gate. A branch you might abandon (a risky refactor) gets a PR so its checks are visible before it merges.
- **macOS runner minutes are the budget.** GitHub-hosted macOS bills at 10× Linux against a finite monthly free tier. Keep the Swift and native-test jobs on `macos-15`; run everything under `Cloud/` on Linux; cache the slow inputs. Self-hosting the dev Mac is the fallback if minutes ever bind (§14, open decision 16).
- **A red `main` never reaches the cloud.** Deployment is a separate, tag-only workflow; nothing in the per-push pipeline holds Azure or Apple credentials.
- **Workflow logs are public.** The "no secret in a log" rule of §13.1 covers CI output — mask every token, no `set -x` around a credentialed step.

**Per-push / per-PR jobs**

| Job | Runner | What it runs |
|---|---|---|
| `swift` | macOS | `swift build && swift test` over `Packages/PassFortKit` — seam round-trip, boundary fuzz, `VaultRepository` atomicity, migration fixtures |
| `native` | macOS | `cmake -S native-tests -B build && cmake --build build && ctest` — RFC KATs, tamper tests, the null/zero/oversized/double-free seam suite |
| `lint` | Linux | `swift format lint --strict`, `clang-format --dry-run -Werror`, SwiftLint, `shellcheck scripts/*.sh` |
| `secrets` | Linux | `gitleaks` over full history — the repo's only secret scan (no local hook, rev 13). It first self-tests the custom `.gitleaks.toml` rules against fake secrets generated at run time |
| `deps` | Linux | clean dependency resolve; fail if `Package.resolved` or any `package-lock.json` drifted |
| `ios` *(M7+)* | macOS | the `PassFortKit` test suites on the iOS Simulator, and `PassFortiOS` built for the Simulator unsigned (`CODE_SIGNING_ALLOWED=NO`). A second macOS job — path-filter it to `PassFortiOS/`, `Packages/` and `Package.resolved` if minutes bind (§14.16) |
| `cloud` *(M5+, in `PassFortCloud` since rev 15)* | Linux | `api/`: `npm ci`, `tsc --noEmit`, the generated-DTO check, then `npm test` — in memory and against a service-container Azurite (§13.1) |
| `linux` *(M6)* | Linux | `swift build && swift test` over `Packages/PassFortKit` in `swift:6.3.3-noble`, minus the Apple-only suites; opens the macOS-written fixture vaults (§13.1). Then `CLinuxTLS`'s callers under ASan with leak checking, and the native suites |

Dependencies are pinned and their lockfiles committed; CI uses `npm ci`, never `npm install`. Version bumps arrive as their own reviewed PRs — that deliberate review is the supply-chain control, not a formality. Cache: SwiftPM `.build`, the Botan object file (keyed on `botan_all.cpp`, the one genuinely slow compile), `~/.npm`, the Catch2 `FetchContent` checkout.

### 13.3 Release and deployment

Triggered by a semver tag (`v0.3.0`), never by a push — `release.yml`, the concrete form of the sketch in §10.6:

| Target | Steps | From |
|---|---|---|
| **macOS app** | `xcodebuild` Release → hardened runtime, no `get-task-allow` → Developer ID sign → `notarytool submit --wait` → `stapler staple` → attach the zipped `.app` to a GitHub Release | M4 dry-run, M8 real |
| **iOS app** | none — not released. Built and installed locally by `scripts/install_ios.sh` with a free Personal Team (7-day profile). A release target only exists if the paid program is ever joined (§14.19) | M7 (local only) |
| **Azure infra** (`PassFortCloud`'s `deploy.yml`, rev 15) | `az deployment group create` from `Cloud/infra/main.bicep` (idempotent; the $5 budget alert is in the template) | M5 — **live** since 2026-10-24 (`rg-passfort-dev`) |
| **Linux CLI** | none — not released. Built from source with `swift build -c release`; a release target only exists if someone else needs a binary | M6 (local only) |
| **Sync API** | the Static Web Apps deploy action publishes `Cloud/api`, the only thing the resource hosts (§10.1) | M5 (**live**) |

The two Azure rows are not tag-triggered: they are a manual run of `deploy.yml` from `main` (§10.6).

Secrets are GitHub Actions secrets, kept minimal:

- **Azure** — OIDC federated credentials, not a stored client secret: the job trades its GitHub identity token for a short-lived Azure token, so no long-lived cloud credential lives in the repo.
- **Apple** — an App Store Connect API key (issuer id, key id, `.p8`) plus the signing identity in a job-scoped keychain.
- **JWT signing key and enrollment secret** (§10.4) — written to the SWA app settings by the Bicep deploy from GitHub secrets (`@secure()` parameters), never via `local.settings.json` (git-ignored, §15). The Storage connection string is computed inside Bicep and never leaves Azure.

Teardown is `az group delete` (§10.6); a release counts as done only when teardown-then-redeploy from the same tag reproduces the environment with no manual step and no orphan resource. Once `ci.yml` is green on `main`, add the build-status badge to `README.md` — the README convention earns a badge only when CI actually runs.

### 13.4 How the pipeline grows

- **M1** — `swift`, `native`, `lint`, `secrets`. Makes the KATs and tamper tests non-negotiable from week one.
- **M2** — migration-fixture tests join `swift` (a checked-in vault per format version, opened by every later build, §8.2).
- **M3** — the app compiles in CI (unsigned); the UI state-machine tests run.
- **M4** — `release.yml` gains the notarization dry-run; a build that fails the hardened-runtime or notarization check fails the job.
- **M5** — the `cloud` job plus the infra and API deploy targets.
- **M6** — the `linux` job: the package's suites on Linux and the macOS↔Linux fixture-vault check.
- **M7** — the `ios` job (Simulator tests + unsigned iOS app build). No signing or credentials in CI.
- **M8** — a nightly long-run fuzz job (boundary, header codec), kept off the per-push path so PR feedback stays fast.

---

## 14. Open decisions

Resolved ones link to their ADR.

1. ~~Botan static amalgamation vs Homebrew dylib vs CryptoKit~~ → **ADR-0001**
2. ~~Boundary style: opaque handles + free functions vs C ABI vs Objective-C++~~ → **ADR-0002**
3. ~~Per-record envelope encryption vs single encrypted file vs SQLCipher~~ → **ADR-0003**
4. ~~Does C++ own storage, or only crypto?~~ → **ADR-0004** (only crypto)
5. ~~**Record payload encoding: `Codable`+JSON vs CBOR.**~~ → **Resolved (rev 7):** `Codable`+JSON for M2 (M2 Phase 4). `schema_version` in the AAD keeps CBOR swappable later if payload size ever matters.
6. ~~**GRDB vs raw `libsqlite3` via C interop.**~~ → **Resolved:** GRDB (M2 Phase 1, resolved to 7.11.1). Explicit SQL, real migrations, no opinion about a BLOB-shaped schema.
7. ~~**Length hiding:**~~ → **Resolved (rev 7):** yes — `u32` length ‖ JSON ‖ zero padding to the next multiple of 256 B before sealing (M2 Phase 4).
8. ~~**Server auth:** derived `auth_secret` as a challenge-response verifier (simple; offline-crackable at Argon2 cost if Azure is breached — §10.4) vs OPAQUE/SRP (correct, more work).~~ → **ADR-0009** (rev 12): neither — a DEK-derived `k_auth`, stored server-side as `SHA-256`. Nothing to crack, so OPAQUE/SRP is no longer needed for the at-rest problem.
9. ~~**iOS target?** If yes, keep `Account` validation and formatting in `PassFortVault` rather than in view models.~~ → **Resolved (rev 11): yes, M7.** Validation and formatting stay in `PassFortVault` (the CLI sees them too); the lock-state machine and view-model state move to `PassFortAppCore`; views stay per platform (§4 note 6). The ADR is written in M7 Phase 0 (`m7-ios.md` §0.4).
10. **Account model: one universal record vs. typed item types.** `AccountCategory` (§7.3) is a placeholder — everything is `.login` in M2. Typed items (bank account, card, identity), each with its own field set, is the 1Password model; one universal `AccountPayload` plus `customFields` is simpler and probably enough. Decide the first time a non-login item genuinely chafes.
11. **"Last used" storage.** → **rev 7:** M2 leaves `usedAt` `nil` and never writes it; "last used" becomes a local-only sidecar when a client first needs it. → **rev 8 (M3):** still not needed — the GUI list sorts by title, no recent/frequent sort. Re-scoped as "build the sidecar (schema-v2 or `usage.sqlite`, never the `usedAt` payload field) if and when a recent/frequent sort is added, M4+". The payload field stays for forward-compat. (§7.2)
12. ~~**Backend store: Table Storage vs Blob Storage.**~~ → **Resolved (rev 12):** Table Storage, one partition per vault, so records and the `seq` counter share one transaction (§10.2). Blob only if attachments (§7.7) arrive, alongside the table.
13. ~~**Sync data path: thin Functions API vs clients direct to Storage via SAS + one token-minting Function.**~~ → **Resolved (rev 12):** the thin API, hosted as SWA managed Functions (§10.3) — SAS can't enforce `baseVersion`, gap-free `seq` or rate limits. Revisit only if cold-start latency actually bites.
14. ~~**Infra as code: Bicep vs Terraform.**~~ → **Resolved (rev 12):** Bicep (ADR-0005) — ships in `az`, no state backend. The one thing outside it is the GitHub OIDC app registration, created once by `Cloud/infra/bootstrap-oidc.sh`.
15. ~~**Web UI framework: vanilla Web Components vs Lit (~6 KB) vs Svelte (compiles away).**~~ → **Withdrawn (rev 17):** no web client (ADR-0010).
16. ~~**CI macOS runners: GitHub-hosted minutes vs a self-hosted runner.**~~ → **Resolved (rev 16):** GitHub-hosted. This repository went public on 2026-10-24, and standard hosted runners, macOS included, cost no minutes for a public repository. The `cloud` job, the only one M5 added, moved to the private `PassFortCloud` (rev 15) and runs on Linux under that account's free allowance. Revisit only if this repository goes private again.
17. ~~**Recovery-key header slot: fold it into format v1 now, or bump to format v2 with a re-seal migration in M2?**~~ → **ADR-0007** — fold into v1 (`slot_count` + optional slot 1, §5.3). Justified only because no vault had shipped; the versioned-format discipline applies in full from the first release.

18. **Notarization, Touch ID and Keychain use.** → **Dropped for now** (2026-10-21). PassFort is a personal-use app built locally in Xcode, which needs none of them; notarization needs the paid Apple Developer Program, and the Keychain needs a `keychain-access-groups` entitlement and a provisioning profile. Revisit only if the app is ever given to other people (M8) or Touch ID is wanted (ADR-0008 holds the design). → **rev 11 (iOS only):** every iOS install carries a provisioning profile anyway, so the entitlement problem that killed the Keychain on macOS should not exist on the iPhone. M7 Phase 0 tests it under a Personal Team; if it holds, M7 Phase 9 may adopt ADR-0008's design for Face ID **on iOS only**, via a new ADR (ADR-0008 itself stays as amended). macOS is unchanged.

19. **iOS signing: free Personal Team vs the paid Apple Developer Program ($99/yr).** Free: install on your own iPhone only, profile expires every ~7 days (re-sign with `scripts/install_ios.sh`), 3 sideloaded apps per device, no push / iCloud / App Groups / TestFlight. Paid: 1-year profiles, all capabilities, and it would also unlock real notarization (§13.3) and an AutoFill extension (still a §1.2 non-goal). **Leaning free for M7** — the sync backend already avoids every paid-only capability (§9.2). Revisit if the weekly re-sign actually bites, or if live push sync is ever wanted.

20. **DEK rotation and blind indexes — when, and in what format?** Both moved out of M5 (rev 12). DEK rotation under sync needs a key-generation id in the header and the AAD (a format change, its own ADR, a re-seal migration) and re-registers `SHA-256(k_auth)`; until it exists, the old master password plus the server's copy still opens every record (§3.4, §9.5). Blind indexes (`pf_blind_index`, `idx_title` / `idx_url`) have no reader: search is the in-memory index (§8.3) and the server never sees `idx_*`. Build either when a concrete need appears — DEK rotation most likely as part of M8's threat-model review.
21. **The portable CLI's open choices (rev 17, ADR-0010).** (a) Linux SPKI pinning: libcurl's pinned-public-key option vs a `URLSession` hook. (b) `CryptoKit` → `swift-crypto` vs something smaller. (c) Native Windows, only if WSL2 is not enough. (d) Linux arm64, if a machine needs it. (a) and (b) **resolved in rev 19 (ADR-0011):** libcurl with an OpenSSL verify callback, and libcrypto for SHA-256 and HMAC. M6 is built (rev 24); (c) and (d) stay open, taken only when a machine needs them.

---

## 15. Immediate next steps

The bootstrap steps that used to live here (toolchain, repository skeleton, package targets, the Botan amalgamation, the M1 surface, the local half of the Azure spike) are done (rev 14). M5 is done (rev 16): two devices converge through the deployed `rg-passfort-dev`, conflicts surface in the app, and teardown-then-redeploy leaves no orphans (`docs/runbooks/m5-sync.md`). Next:

1. **M7, the iOS client** — `docs/runbooks/m7-ios.md`; only its Phase 0 spikes are actionable yet.
2. **M6's one open check** — the WSL2 clipboard by hand on Windows: a non-ASCII paste, nothing in Win+V, clearing, the URL (`m6-portable-cli.md` Phase 7). M6 is otherwise done (rev 24): the CLI builds, passes and syncs with pins on Linux and in WSL2.
3. **A production environment** — `rg-passfort-prod` from the same Bicep, whenever the real vault should sync. No design work: `PassFortCloud`'s README, *Deploying*.

Standing rule, unchanged since rev 1: never commit `local.settings.json` (now in `PassFortCloud`), any `*.pfvault` / `*.sqlite` holding real data, `.build/` or `DerivedData/`. `.gitignore` covers them, and the CI `secrets` job is the only secret scan (§13.2).

---

## Appendix A — Revision history

Newest first. Revisions 1–3 predate the log.

- **rev 25** (2026-12-08) — **Named vaults; no format, schema, seam or API change.** §8.2: a vault is a `<Name>.pfvault` package opened in place, older bare files are converted at first unlock, backup names carry the vault's name (five are kept by default), and the Spotlight marker file is gone. Settings is General, Vault and Backup & Sync; a move no longer restarts the app. Replaces M3's single vault that others were copied into.
- **rev 24** (2026-10-30) — **M6 built; no format, seam or API change.** The doc sweep after `m6-portable-cli.md` Phases 2–7: §11.2 lists what the port replaced and how, §11.3 how the CLI is built, §11.5 the tests; the WSL2 clipboard joins §3.2 A5 and §3.4; §14.21 keeps (c) and (d) open; §15 drops M6 apart from its one by-hand check on Windows.
- **rev 23** (2026-10-29) — **Sync on Linux, and the `linux` CI job; no format, seam or API change.** `HTTPSyncAPI` sends through a transport protocol: `URLSession` with `PinnedTransport` on Apple platforms, libcurl over the C target `CLinuxTLS` on Linux, with the same pins, TLS 1.3 floor, timeout and refused redirects (ADR-0011). `CLinuxTLS` refuses a pinned non-https request before sending and fails closed if libcurl isn't on OpenSSL. §13.2 gains the `linux` job (`m6-portable-cli.md` Phases 4–5).
- **rev 22** (2026-10-29) — **One Botan amalgamation per target (ADR-0001 amendment); no format, seam or API change.** `vendor/botan/` holds `macos-arm64/` and `linux-x86_64/`, and `botan_all.{h,cpp}` include the right one by `#if`. The macOS amalgamation is byte-identical to the one it replaces. §4's tree and §11.2's Botan row follow (`m6-portable-cli.md` Phase 2).
- **rev 21** (2026-10-29) — **The WSL2 spike's results; no format, seam or API change.** In WSL2 the package builds and passes, the CLI works, pinning behaves as in CI, and the 64 MiB `RLIMIT_MEMLOCK` holds Botan's whole pool (§3.4). WAL worked under `/mnt/c` for one process, against §11.3's expectation. §11.3 now says so and keeps the vault in the WSL filesystem, for the cases the spike didn't test (`m6-portable-cli.md` 0.7).
- **rev 20** (2026-10-26) — **Quick Access opens and fills; no format, seam or API change.** ⌘Return opens the account's first http(s) address and queues its username, then its password, one per paste (an `NSPasteboardItemDataProvider` promise, cleared like any transient copy). §3.2 A5 notes that the password reaches the clipboard only when pasted. Browser autofill and auto-type stay out (§1.2); the CLI's version, and its WSL2 clipboard, are `m6-portable-cli.md` Phase 7.
- **rev 19** (2026-10-26) — **§14.21 (a) and (b) resolved by ADR-0011, no format, seam or API change.** On Linux, sync pins through libcurl with an OpenSSL verify callback and gets SHA-256 and HMAC from libcrypto; Apple platforms are unchanged. §11.2's two *spike* rows and §14.21 follow, and §3.4's CLI limitation notes that the Linux transport doesn't check revocation. ADR-0010 gets an amendment pointing here.
- **rev 18** (2026-10-26) — **keys are `mlock`ed for the first time; no format, seam or API change (ADR-0001 amendment).** The M6 spike found Botan's `locking_allocator` module missing from the vendored build, so §3.4's `mlock` claim had never held. The module is added, a compile-time check in `internal/Secure.hpp` keeps it in, and a native test checks the pages are locked. §3.4 now states the pool's real limits (512 KiB, 16–256-byte allocations) and the CLI limitation cites the spike's Linux numbers.
- **rev 17** (2026-10-26) — **the web client is withdrawn; the portable CLI replaces M6. No format, seam or API change (ADR-0010, which supersedes ADR-0006).** Goal 7 and adversary A7 withdrawn; three §3.4 limitations replaced by one about the CLI; §6.5 and §11 rewritten, §4's `Web/` tree and the Emscripten tooling removed; the M6 and M8 rows, §12.1, §13.1–§13.4, §14.15 and §15 follow. §10.1 now says plainly that Static Web Apps hosts only the Functions API; §10.3's backend-language reason is restated. §14.21 lists the CLI's open choices.
- **rev 16** (2026-10-25) — **M5 as shipped, no format or API change.** M5 marked built (status line, §15). What the deploys and the two-device checkpoint settled: the region is `eastus2` (§10.1); the session token travels as `X-PassFort-Token` because Static Web Apps replaces `Authorization` (§10.4); `deploy.yml` is a manual run from `main` with `_DEV` / `_PROD` secrets (§10.6, §13.3, whose Azure rows are now live); the pins are the Microsoft root plus the issuing CA, shipped as a bundled file (§9.4), and §3.4 records that a CA change stops sync until a rebuild; §13.1's drill row corrected; open decision 16 resolved (hosted runners, free for a public repository).
- **rev 15** (2026-10-24) — **the backend moves to its own private repository, no design change.** `Cloud/` (API, Bicep, static site), its CI job, the deploy workflow and the two-device drill now live in `PassFortCloud`, split out with history. The contract moves from `Cloud/openapi.yaml` and `Cloud/fixtures/` to `SyncAPI/` here, and `PassFortCloud` consumes it as a pinned `app/` submodule; §4, §10, §13.2, §15 updated. The client still treats the server as hostile (§3.2 A2), so nothing in the threat model depends on the server's code being public.
- **rev 14** (2026-10-23) — **documentation restructure, no design change.** The revision log moves from the header into this appendix; the status line, §13.2's status and §15 are brought up to date; `docs/bootstrap.md` and `docs/runbooks/cli-guide.md` are retired, their commands folded into `docs/development.md`.
- **rev 13** (2026-10-22) — **minimal local toolchain and dependency trim** for M5: no Azurite, `func`, `swa` or gitleaks on the dev Mac; `Cloud/api` keeps two runtime dependencies (`@azure/functions`, `@azure/data-tables` — `jose` dropped, HS256 over `node:crypto`) and three dev ones; storage logic is tested against an in-memory `VaultStore` locally and against Azurite as a CI service container; the local loop is a zero-dependency `node:http` dev server; one-time Azure setup runs in Cloud Shell; the secret scan runs in CI only and self-tests its custom rules; §4.1, §10.3, §10.6, §13.1, §13.2 updated
- **rev 12** — M5 sync designed to endpoint level (`docs/runbooks/m5-sync.md` Part A) and ratified here: **ADR-0009** — sync authenticates with `k_auth = HKDF(DEK, 'sync-auth')`, server stores only its SHA-256; the Argon2-side `auth_secret` and the §10.4 offline-cracking limitation are gone (§5.1, §10.4, §14.8); §9 / §10 rewritten — one Table partition per vault (`meta` / `rec_` / `dev_`), transactional `seq` allocation, nine endpoints with a single batch push carrying per-record `baseVersion`, header-version sync for recovery-key rotation and recovery, purge + `410` full resync that re-uploads rather than deletes; the server `seq` cursor lives in `vault_meta`, separate from `vault_version`; blind indexes and DEK rotation move out of M5 (§12, open decision 20); schema migration v2 adds full-HLC and sync-bookkeeping columns (§8.1); pinning targets the CA keys of the managed certificate (§9.4); §3.4 gains the sync limitations; open decisions 8, 12, 13, 14 resolved; two more stale Keychain mentions fixed (§5.5, §7.4)
- **rev 11** — iOS client added as **M7** (§12), hardening renumbered **M8**; §1.2 iOS non-goal lifted; §4 gains the `PassFortiOS/` app target and the shared `PassFortAppCore` package target; §3.4 records the free-signing availability cost; §10.5 / §3.4 high-water-mark wording corrected to the `<db>.hw` sidecar (stale since rev 10); §13 gains the `ios` CI job; open decision 9 resolved, 18 re-scoped for iOS, 19 added (free Personal Team vs paid program); runbook `docs/runbooks/m7-ios.md`
- **rev 10** — M4 scaled back: no Touch ID, no Keychain (ADR-0008 not adopted), no notarization work; the rollback mark stays a file sidecar and unlock stays master-password only (open decision 18)
- **rev 9** — `AccountSummary` (§7.5) gains `category`, mirroring `AccountPayload.category`, so the M3 sidebar can group by category and pin favorites without a full-record fetch; no ADR, no migration — `AccountSummary` is derived, never sealed
- **rev 8** — `AccountPayload` gains `revisionHistory` and `passwordHistory` / `passwordChangedAt` are now written by `VaultRepository` on every edit (§7.2, §7.3, §7.7); a new optional payload key, absorbed by the `unknown` forward-compat bag — no ADR, no migration, no schema bump; §4 app-source folder is `PassFort/` not `App/` (Xcode's synchronized-group folder; `.xcodeproj` still at the repo root) and its `Info.plist` is build-generated; open decision 11 re-scoped ("last used" sidecar deferred past M3 — the GUI list has no recent sort)
- **rev 7** — recovery-key DEK slot folded into header format v1 per ADR-0007: §5.3 gains `slot_count` + an optional second slot, no version bump, no migration; §5.6 recovery key rendered Crockford Base32; open decisions 5, 6, 7, 11, 17 resolved (JSON payload, GRDB, 256-byte padding, `usedAt` deferred, recovery slot in v1)
- **rev 6** — Botan pin bumped 3.12.0 → 3.13.0 per ADR-0001 amendment
- **rev 5** — CI and release pipeline added as §13.2–§13.4, §13 retitled "Testing, CI, and release", open decision 16 added
- **rev 4** — Azure backend §10 and web client §11 folded in per ADR-0005/0006, former §10–§13 renumbered to §12–§15
