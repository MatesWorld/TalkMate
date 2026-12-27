fn main() {
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        let shortcuts = "src/typed_shortcuts/macos.m";
        println!("cargo:rerun-if-changed={shortcuts}");
        cc::Build::new()
            .file(shortcuts)
            .flag("-fobjc-arc")
            .flag("-fblocks")
            .compile("typed_shortcuts");
        println!("cargo:rustc-link-lib=framework=AppKit");
        println!("cargo:rustc-link-lib=framework=ApplicationServices");
        println!("cargo:rustc-link-lib=framework=Carbon");
        println!("cargo:rustc-link-lib=framework=QuartzCore");
        println!("cargo:rustc-link-lib=framework=CoreGraphics");
        let source = "src/managers/playback/output.m";
        let airpods = "src/audio_toolkit/audio/airpods.m";
        println!("cargo:rerun-if-changed={source}");
        println!("cargo:rerun-if-changed={airpods}");
        cc::Build::new()
            .file(source)
            .file(airpods)
            .flag("-fobjc-arc")
            .compile("playback");
        println!("cargo:rustc-link-lib=framework=CoreAudio");
        println!("cargo:rustc-link-lib=framework=CoreGraphics");
        println!("cargo:rustc-link-lib=framework=Foundation");
    }

    generate_tray_translations();

    stage_vc_runtime_dlls();

    stage_transcribe_libs();

    build_server();

    tauri_build::build()
}

/// Builds ServeMate and puts its binary where Tauri looks for it:
/// `externalBin` in tauri.conf.json. Tauri then places it beside the app's
/// own binary, in a dev build and in every installer, and the app starts it
/// from there (`src/bundled_server.rs`).
///
/// ServeMate has a repository of its own. The app pins one version of it as
/// the git submodule `server/` (`git submodule update --init server`). Its
/// binary is `servemate`; the app ships it as `talkmate-server`, the name
/// earlier versions gave it.
///
/// The server uses the app's copy of the speech library's files. On Windows
/// they sit beside both binaries (runtime-libs/). On macOS the server's own
/// build script names the app's Frameworks folder for them, and on Linux the
/// folder this build names in `SERVEMATE_APP_LIB_DIR`. On macOS the
/// server's Metal shaders ship with the app too (see
/// [`stage_metal_libraries`]).
///
/// The server builds like the app: same target, same profile. Its build output
/// goes to a `server` folder inside the app's, so it never waits for the lock
/// this build holds.
fn build_server() {
    use std::path::PathBuf;
    use std::process::Command;

    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    if !matches!(target_os.as_str(), "windows" | "macos" | "linux") {
        return;
    }
    let manifest_dir = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap());
    let server_dir = manifest_dir.join("../server");
    assert!(
        server_dir.join("Cargo.toml").is_file(),
        "ServeMate is missing from server/. It is a git submodule: run git submodule update --init server"
    );
    // Every input of the server's build, whatever its layout: all but its
    // git folder, build output and web packages, which are large and no
    // input of the binary.
    let inputs = std::fs::read_dir(&server_dir).expect("read server/");
    for input in inputs.flatten() {
        let name = input.file_name();
        if !matches!(
            name.to_str(),
            Some(".git" | ".github" | "target" | "node_modules" | "web")
        ) {
            println!("cargo:rerun-if-changed={}", input.path().display());
        }
    }

    let target = std::env::var("TARGET").expect("TARGET");
    let profile = std::env::var("PROFILE").expect("PROFILE");
    // OUT_DIR is <target folder>[/<target>]/<profile>/build/<crate>/out.
    let out_dir = PathBuf::from(std::env::var("OUT_DIR").expect("OUT_DIR"));
    let profile_dir = out_dir
        .ancestors()
        .find(|folder| folder.file_name().is_some_and(|name| name == "build"))
        .and_then(|build| build.parent())
        .expect("the profile folder");
    let mut target_dir = profile_dir.parent().expect("the target folder");
    if target_dir
        .file_name()
        .is_some_and(|name| name == target.as_str())
    {
        target_dir = target_dir.parent().expect("the target folder");
    }
    let server_target_dir = target_dir.join("server");

    let mut cargo = Command::new(std::env::var_os("CARGO").unwrap_or_else(|| "cargo".into()));
    cargo
        .current_dir(&server_dir)
        // The pinned ServeMate builds with the dependencies its lock file
        // names, never newer ones.
        .args([
            "build",
            "--locked",
            "--bin",
            "servemate",
            "--target",
            &target,
        ])
        .arg("--target-dir")
        .arg(&server_target_dir)
        // A build folder set apart from the target folder would be this
        // build's own, which is locked.
        .env("CARGO_BUILD_BUILD_DIR", &server_target_dir)
        // The model list the app's server follows online, which
        // scripts/publish-models.sh publishes, signed with the key the app's
        // updates are signed with.
        .env("SERVEMATE_APP_CATALOGUE_URL", MODEL_LIST_URL)
        .env(
            "SERVEMATE_APP_CATALOGUE_KEY",
            updater_public_key(&manifest_dir),
        )
        // `cargo clippy` on the app must not lint the server as well.
        .env_remove("RUSTC_WORKSPACE_WRAPPER");
    // ServeMate runs against the app's copy of transcribe.cpp. Link it
    // against that same build, instead of compiling the C++ library twice.
    // The sys crate reads transcribe-link.json under the prefix's lib or lib64.
    println!("cargo:rerun-if-env-changed=DEP_TRANSCRIBE_CPP_LIB_DIR");
    if std::env::var_os("TRANSCRIBE_DIR").is_none() {
        let lib = PathBuf::from(
            std::env::var_os("DEP_TRANSCRIBE_CPP_LIB_DIR")
                .expect("transcribe-cpp did not report its library directory"),
        );
        cargo.env(
            "TRANSCRIBE_DIR",
            lib.parent().expect("transcribe.cpp install prefix"),
        );
    }
    if target_os == "linux" {
        // The deb and rpm install the speech library's files in
        // /usr/lib/TalkMate (see stage_transcribe_libs): the server's rpath
        // names that folder.
        cargo.env("SERVEMATE_APP_LIB_DIR", "TalkMate");
    }
    if profile == "release" {
        cargo.arg("--release");
    }
    let status = cargo.status().expect("run cargo to build ServeMate");
    assert!(status.success(), "ServeMate did not build");

    let extension = if target_os == "windows" { ".exe" } else { "" };
    let built = server_target_dir
        .join(&target)
        .join(&profile)
        .join(format!("servemate{extension}"));
    let staged = manifest_dir
        .join("binaries")
        .join(format!("talkmate-server-{target}{extension}"));
    let built_bytes =
        std::fs::read(&built).unwrap_or_else(|e| panic!("read {}: {e}", built.display()));
    // Tauri reruns this script when the staged file changes, so an unchanged
    // server must leave it untouched.
    if std::fs::read(&staged).ok().as_ref() != Some(&built_bytes) {
        std::fs::create_dir_all(staged.parent().unwrap()).expect("create binaries/");
        std::fs::write(&staged, built_bytes)
            .unwrap_or_else(|e| panic!("write {}: {e}", staged.display()));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&staged, std::fs::Permissions::from_mode(0o755))
                .expect("make the staged server runnable");
        }
    }
    if target_os == "macos" {
        stage_metal_libraries(
            built.parent().expect("the server's profile folder"),
            &manifest_dir.join("metal-libs"),
            profile_dir,
        );
    }
}

/// Where TalkMate publishes the model list its server follows, with its
/// signature beside it (`catalogue.json.sig`). Versions before ServeMate had
/// a repository of its own follow the same address.
const MODEL_LIST_URL: &str = "https://gettalkmate.com/models/catalogue.json";

/// The public key the app's updates are signed with, as tauri.conf.json gives
/// it to the updater: a minisign public key file, in base64. The model list
/// is signed with the same key.
fn updater_public_key(manifest_dir: &std::path::Path) -> String {
    let path = manifest_dir.join("tauri.conf.json");
    println!("cargo:rerun-if-changed={}", path.display());
    let text =
        std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()));
    let config: serde_json::Value = serde_json::from_str(&text).expect("tauri.conf.json is JSON");
    config["plugins"]["updater"]["pubkey"]
        .as_str()
        .filter(|key| !key.trim().is_empty())
        .expect("tauri.conf.json names the updater's public key")
        .to_string()
}

/// Ships the Metal shaders the server's llama.cpp was built with, which its
/// text models need on a Mac. The server's build puts them beside its binary
/// (`from`). Tauri copies `bundle_dir` (metal-libs) into the app's Resources
/// folder before signing, and a dev build runs the server from `dev_dir`,
/// beside the app's own binary.
fn stage_metal_libraries(
    from: &std::path::Path,
    bundle_dir: &std::path::Path,
    dev_dir: &std::path::Path,
) {
    for name in ["default.metallib", "ggml-tensor.metallib"] {
        let source = from.join(name);
        assert!(
            name != "default.metallib" || source.is_file(),
            "ServeMate's build did not produce default.metallib; clear llama.cpp's old native configuration with cargo clean -p llama-cpp-sys-2 in server/ and rebuild with GGML_METAL_EMBED_LIBRARY=OFF. The Metal compiler must be installed with xcodebuild -downloadComponent MetalToolchain"
        );
        for directory in [bundle_dir, dev_dir] {
            std::fs::create_dir_all(directory).expect("create Metal library staging directory");
            let destination = directory.join(name);
            if source.is_file() {
                std::fs::copy(&source, &destination).expect("stage precompiled Metal library");
            } else if destination.exists() {
                std::fs::remove_file(&destination).expect("remove stale optional Metal library");
            }
        }
    }
}

/// Ship transcribe.cpp's shared libraries with the app: the library, ggml, and
/// the backend modules it picks at runtime (a CPU module per instruction set,
/// and Vulkan where built). The app's voice activity detector runs on them,
/// and ServeMate runs its speech models on the same copy, so both must be
/// built from the same transcribe.cpp (see vendor/transcribe-cpp-sys).
/// Cargo-built binaries already find them in the build tree; transcribe.cpp
/// loads the modules from its own library's directory. On Windows they go beside talkmate.exe (runtime-libs/). On
/// Linux, deb and rpm packages use /usr/lib/TalkMate to keep private libraries
/// out of ldconfig's search path. AppImage uses linuxdeploy's usr/lib layout.
/// The binary's rpath covers both. On macOS, tauri.conf.json lists each file in
/// macos-libs/ as a framework, which Tauri signs into Contents/Frameworks and
/// adds to the binary's rpath; Metal and CPU are built into ggml, so there are
/// no modules.
fn stage_transcribe_libs() {
    use std::path::PathBuf;

    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let staging = match target_os.as_str() {
        "windows" => "runtime-libs",
        "linux" => "linux-libs",
        "macos" => "macos-libs",
        _ => return,
    };
    let dest = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap()).join(staging);
    if target_os == "linux" {
        println!("cargo:rustc-link-arg=-Wl,-rpath,$ORIGIN/../lib/TalkMate:$ORIGIN/../lib");
    }
    if target_os != "windows" {
        // Only transcribe.cpp stages here; start clean so an updated build
        // never ships a previous version's libraries or modules.
        let _ = std::fs::remove_dir_all(&dest);
    }
    std::fs::create_dir_all(&dest).expect("create transcribe.cpp staging dir");
    let vars: &[&str] = if target_os == "macos" {
        &["DEP_TRANSCRIBE_CPP_RUNTIME_DIR"]
    } else {
        &[
            "DEP_TRANSCRIBE_CPP_RUNTIME_DIR",
            "DEP_TRANSCRIBE_CPP_MODULE_DIR",
        ]
    };
    for var in vars {
        println!("cargo:rerun-if-env-changed={var}");
        let dir = PathBuf::from(
            std::env::var_os(var).unwrap_or_else(|| panic!("transcribe-cpp did not report {var}")),
        );
        let entries: Vec<PathBuf> = std::fs::read_dir(&dir)
            .unwrap_or_else(|e| panic!("{var}: read {}: {e}", dir.display()))
            .flatten()
            .map(|entry| entry.path())
            .collect();
        for path in &entries {
            let name = path.file_name().unwrap().to_string_lossy().into_owned();
            let extension = if target_os == "macos" {
                ".dylib"
            } else {
                ".so"
            };
            let wanted = if target_os == "windows" {
                name.ends_with(".dll")
            } else {
                (name.starts_with("libtranscribe") || name.starts_with("libggml"))
                    && name.contains(extension)
            };
            // Versioned Unix libraries are a chain of links to one file; copy
            // the file once, under the name the loader asks for (below).
            if !wanted || path.is_symlink() {
                continue;
            }
            let shipped = if target_os == "windows" {
                name
            } else {
                soname(&entries, &name).unwrap_or(name)
            };
            std::fs::copy(path, dest.join(&shipped))
                .unwrap_or_else(|e| panic!("stage {}: {e}", path.display()));
        }
    }
}

/// The SONAME (install name on macOS) a versioned shared library is loaded by:
/// CMake links `libX.so` → `libX.so.<SOVERSION>` → `libX.so.<VERSION>` (on
/// macOS `libX.dylib` → `libX.<SOVERSION>.dylib` → `libX.<VERSION>.dylib`), so
/// it is the name of the link pointing straight at `file`, other than the bare
/// unversioned name used only for linking (which points at it when the two
/// versions match).
fn soname(entries: &[std::path::PathBuf], file: &str) -> Option<String> {
    entries.iter().find_map(|link| {
        let name = link.file_name()?.to_string_lossy().into_owned();
        let target = std::fs::read_link(link).ok()?;
        let versioned = name.matches('.').count() > 1;
        (target.file_name()?.to_string_lossy() == file && versioned).then_some(name)
    })
}

/// Stage the MSVC runtime DLLs into `runtime-libs/` for app-local deployment.
///
/// TalkMate's native stack links the VC++ runtime dynamically (/MD). Shipping the
/// DLLs beside `talkmate.exe` covers machines with no redistributable installed and
/// machines whose system redist is older than the CI toolset.
///
/// Driven by `TALKMATE_VC_REDIST_DIRS`, set by CI to the redist dirs from the same
/// Visual Studio install that compiled the native code. Copies only the runtime
/// DLL families TalkMate imports and no-ops when the env var is unset.
fn stage_vc_runtime_dlls() {
    use std::path::PathBuf;

    println!("cargo:rerun-if-env-changed=TALKMATE_VC_REDIST_DIRS");

    let Some(redist_dirs) = std::env::var_os("TALKMATE_VC_REDIST_DIRS") else {
        return;
    };
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }

    let dest = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").unwrap()).join("runtime-libs");
    std::fs::create_dir_all(&dest).expect("create runtime-libs staging dir");

    let mut staged: Vec<String> = Vec::new();
    let mut updated = 0usize;
    for dir in std::env::split_paths(&redist_dirs) {
        for entry in std::fs::read_dir(&dir)
            .unwrap_or_else(|e| panic!("TALKMATE_VC_REDIST_DIRS: read {}: {e}", dir.display()))
            .flatten()
        {
            let src = entry.path();
            let name = src
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_string();
            let lower = name.to_lowercase();
            let wanted = lower.ends_with(".dll")
                && (lower.starts_with("msvcp140")
                    || lower.starts_with("vcruntime140")
                    || lower.starts_with("vcomp140"));
            if wanted {
                let target = dest.join(&name);
                let source_bytes =
                    std::fs::read(&src).unwrap_or_else(|e| panic!("read {}: {e}", src.display()));
                let needs_update = match std::fs::read(&target) {
                    Ok(target_bytes) => target_bytes != source_bytes,
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => true,
                    Err(e) => panic!("read {}: {e}", target.display()),
                };
                if needs_update {
                    std::fs::write(&target, source_bytes)
                        .unwrap_or_else(|e| panic!("write {}: {e}", target.display()));
                    updated += 1;
                }
                staged.push(lower);
            }
        }
    }

    for required in ["msvcp140.dll", "vcruntime140.dll"] {
        if !staged.iter().any(|n| n == required) {
            panic!(
                "TALKMATE_VC_REDIST_DIRS is set but {required} was not found in it; \
                 the app-local VC++ runtime would be incomplete and TalkMate would \
                 crash on machines without a current redist"
            );
        }
    }
    println!(
        "cargo:warning=Staged {} VC++ runtime DLL(s) for app-local deployment ({updated} updated)",
        staged.len()
    );
}

fn generate_tray_translations() {
    use std::collections::BTreeMap;
    use std::fs;
    use std::path::Path;

    let out_dir = std::env::var("OUT_DIR").unwrap();
    let locales_dir = Path::new("../src/i18n/locales");

    println!("cargo:rerun-if-changed=../src/i18n/locales");

    // Collect all locale translations
    let mut translations: BTreeMap<String, serde_json::Value> = BTreeMap::new();

    for entry in fs::read_dir(locales_dir).unwrap().flatten() {
        let path = entry.path();
        if !path.is_dir() {
            continue;
        }

        let lang = path.file_name().unwrap().to_str().unwrap().to_string();
        let json_path = path.join("translation.json");

        println!("cargo:rerun-if-changed={}", json_path.display());

        let content = fs::read_to_string(&json_path).unwrap();
        let parsed: serde_json::Value = serde_json::from_str(&content).unwrap();

        if let Some(mut tray) = parsed.get("tray").cloned() {
            // Native suggestions share the tray's locale lookup and fallback.
            tray["spaceKey"] = parsed["talkmateUi"]["voiceShortcuts"]["spaceKey"].clone();
            tray["closeSuggestion"] = parsed["talkmateUi"]["common"]["close"].clone();
            translations.insert(lang, tray);
        }
    }

    // English defines the schema
    let english = translations.get("en").unwrap().as_object().unwrap();
    let fields: Vec<_> = english
        .keys()
        .map(|k| (camel_to_snake(k), k.clone()))
        .collect();

    // Generate code
    let mut out = String::from(
        "// Auto-generated from src/i18n/locales/*/translation.json - do not edit\n\n",
    );

    // Struct
    out.push_str("#[derive(Debug, Clone)]\npub struct TrayStrings {\n");
    for (rust_field, _) in &fields {
        out.push_str(&format!("    pub {rust_field}: String,\n"));
    }
    out.push_str("}\n\n");

    // Static map
    out.push_str(
        "pub static TRANSLATIONS: Lazy<HashMap<&'static str, TrayStrings>> = Lazy::new(|| {\n",
    );
    out.push_str("    let mut m = HashMap::new();\n");

    for (lang, tray) in &translations {
        out.push_str(&format!("    m.insert(\"{lang}\", TrayStrings {{\n"));
        for (rust_field, json_key) in &fields {
            let val = tray.get(json_key).and_then(|v| v.as_str()).unwrap_or("");
            out.push_str(&format!(
                "        {rust_field}: \"{}\".to_string(),\n",
                escape_string(val)
            ));
        }
        out.push_str("    });\n");
    }

    out.push_str("    m\n});\n");

    fs::write(Path::new(&out_dir).join("tray_translations.rs"), out).unwrap();

    println!(
        "cargo:warning=Generated tray translations: {} languages, {} fields",
        translations.len(),
        fields.len()
    );
}

fn camel_to_snake(s: &str) -> String {
    s.chars()
        .enumerate()
        .fold(String::new(), |mut acc, (i, c)| {
            if c.is_uppercase() && i > 0 {
                acc.push('_');
            }
            acc.push(c.to_lowercase().next().unwrap());
            acc
        })
}

fn escape_string(s: &str) -> String {
    s.replace('\\', "\\\\")
        .replace('"', "\\\"")
        .replace('\n', "\\n")
        .replace('\r', "\\r")
        .replace('\t', "\\t")
}
