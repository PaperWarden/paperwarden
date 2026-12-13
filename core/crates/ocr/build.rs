//! Builds Tesseract, Leptonica and zlib from the pinned upstream sources that
//! `scripts/fetch_tesseract.py` verifies (PW-015).
//!
//! The sources live outside git, in `third_party/tesseract/src` (or
//! `PAPERWARDEN_TESSERACT_SRC`). Without them the crate still builds, without
//! Tesseract: every operation reports `OcrError::Unavailable`, and the tests
//! that need it are ignored unless run with `--ignored`.
//!
//! What is left out, and why:
//! - Tesseract's legacy engine (`DISABLED_LEGACY_ENGINE`): only the LSTM
//!   engine runs, with the "fast" integer models.
//! - Leptonica's image codecs (PNG, JPEG, TIFF, GIF, WebP, JPEG 2000): images
//!   are decoded in Rust and handed over as pixels, so no C codec ever parses
//!   a file. Only zlib stays, for the Flate streams of the PDF text layer.
//! - Graphics, OpenMP, libcurl, libarchive and training tools.
//!
//! zlib is compiled with `Z_PREFIX`, so its symbols never clash with the zlib
//! that `paperwarden-qpdf` links. `Z_PREFIX` leaves `z_errmsg` alone (it
//! already starts with `z_`), so that one is renamed here; both libraries
//! link into the same bridge library (#116).
//!
//! `TESSERACT_IMAGEDATA_AS_PIX` keeps each text line's image in memory.
//! Without it Tesseract re-encodes every line to PNM and reads it back, and
//! with no codecs and no `fmemopen` Leptonica does that through `tmpfile()`.
//! Android's isolated service may not create files, so that fails, and
//! Tesseract aborts on the missing image (#116). The encoded copy only serves
//! training data, which this build leaves out.

#![allow(
    clippy::panic,
    clippy::print_stdout,
    reason = "a build script reports to Cargo on stdout and fails by panicking"
)]

use std::env;
use std::fs;
use std::path::{Path, PathBuf};

const ZLIB: &[&str] = &[
    "adler32.c",
    "compress.c",
    "crc32.c",
    "deflate.c",
    "infback.c",
    "inffast.c",
    "inflate.c",
    "inftrees.c",
    "trees.c",
    "uncompr.c",
    "zutil.c",
];

/// Leptonica's configuration: no external codecs, zlib only.
const LEPTONICA_CONFIG: &str = "\
#define HAVE_LIBZ 1
#define HAVE_LIBJPEG 0
#define HAVE_LIBTIFF 0
#define HAVE_LIBPNG 0
#define HAVE_LIBGIF 0
#define HAVE_LIBUNGIF 0
#define HAVE_LIBWEBP 0
#define HAVE_LIBWEBP_ANIM 0
#define HAVE_LIBJP2K 0
#define HAVE_FMEMOPEN 0
#define HAVE_FSTATAT 0
#define HAVE_DIRFD 0
";

const ENDIANNESS: &str = "\
#if !defined(L_BIG_ENDIAN) && !defined(L_LITTLE_ENDIAN)
#define L_LITTLE_ENDIAN
#endif
";

fn main() {
    println!("cargo:rustc-check-cfg=cfg(paperwarden_tesseract)");
    println!("cargo:rerun-if-env-changed=PAPERWARDEN_TESSERACT_SRC");
    println!("cargo:rerun-if-changed=build.rs");
    let manifest = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap_or_default());
    let src = env::var_os("PAPERWARDEN_TESSERACT_SRC")
        .map(PathBuf::from)
        .unwrap_or_else(|| manifest.join("../../../third_party/tesseract/src"));
    for name in ["zlib", "leptonica", "tesseract"] {
        println!(
            "cargo:rerun-if-changed={}",
            src.join(name).join("PAPERWARDEN_SOURCE").display()
        );
    }
    if !src.join("tesseract/src/api/baseapi.cpp").is_file() {
        // No sources: build without Tesseract (see the module comment).
        return;
    }
    let out = PathBuf::from(env::var("OUT_DIR").unwrap_or_default());
    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_arch = env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_default();
    let msvc = env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default() == "msvc";
    println!("cargo:rerun-if-env-changed=IPHONEOS_DEPLOYMENT_TARGET");
    if target_os == "ios" && env::var_os("IPHONEOS_DEPLOYMENT_TARGET").is_none() {
        panic!("set IPHONEOS_DEPLOYMENT_TARGET=17.0 to build Tesseract for iOS (ADR-0007)");
    }

    // zlib, with every symbol prefixed.
    let zlib = src.join("zlib");
    let mut build = c_build(msvc);
    build
        .include(&zlib)
        .define("Z_PREFIX", None)
        .define("z_errmsg", "pw_ocr_z_errmsg")
        .files(ZLIB.iter().map(|file| zlib.join(file)));
    build.compile("pw_ocr_zlib");

    // Leptonica.
    let lept_config = out.join("leptonica-config");
    write(&lept_config.join("config_auto.h"), LEPTONICA_CONFIG);
    write(&lept_config.join("endianness.h"), ENDIANNESS);
    let lept = src.join("leptonica/src");
    let mut build = c_build(msvc);
    build
        .include(&lept_config)
        .include(&lept)
        .include(&zlib)
        .define("HAVE_CONFIG_H", None)
        .define("Z_PREFIX", None)
        .define("z_errmsg", "pw_ocr_z_errmsg")
        // No messages on stderr: they can name files and data, and
        // PaperWarden reports through return values only.
        .define("MINIMUM_SEVERITY", "L_SEVERITY_NONE")
        .files(sources(&lept, "c"));
    build.compile("pw_leptonica");

    // Tesseract.
    let tess = src.join("tesseract");
    let tess_config = out.join("tesseract-config");
    let version = fs::read_to_string(tess.join("VERSION"))
        .unwrap_or_else(|e| panic!("read Tesseract VERSION: {e}"));
    let version = version.trim();
    let numbers: Vec<&str> = version.split('.').collect();
    let number = |index: usize| numbers.get(index).copied().unwrap_or("0");
    let mut config = format!(
        "#define PACKAGE_VERSION \"{version}\"\n\
         #define GRAPHICS_DISABLED 1\n\
         #define FAST_FLOAT 1\n\
         #define DISABLED_LEGACY_ENGINE 1\n"
    );
    let simd = simd_sources(&tess, &target_arch, msvc);
    for define in &simd.defines {
        config.push_str(&format!("#define {define} 1\n"));
    }
    write(&tess_config.join("config_auto.h"), &config);
    let version_in = fs::read_to_string(tess.join("include/tesseract/version.h.in"))
        .unwrap_or_else(|e| panic!("read version.h.in: {e}"));
    write(
        &tess_config.join("tesseract/version.h"),
        &version_in
            .replace("@GENERIC_MAJOR_VERSION@", number(0))
            .replace("@GENERIC_MINOR_VERSION@", number(1))
            .replace("@GENERIC_MICRO_VERSION@", number(2))
            .replace("@PACKAGE_VERSION@", version),
    );

    let mut build = cpp_build(msvc, &tess, &tess_config, &lept, &lept_config);
    build.files(tesseract_sources(&tess));
    if target_os == "android" {
        build.cpp_link_stdlib(None);
    }
    build.compile("pw_tesseract");
    if !simd.files.is_empty() {
        let mut build = cpp_build(msvc, &tess, &tess_config, &lept, &lept_config);
        for flag in &simd.flags {
            build.flag(flag);
        }
        build.files(&simd.files);
        if target_os == "android" {
            build.cpp_link_stdlib(None);
        }
        build.compile("pw_tesseract_simd");
    }
    if target_os == "android" {
        // libc++ statically, as paperwarden-qpdf does: the app ships no
        // libc++_shared.so.
        let lib = ndk_libcxx_dir(&build);
        for archive in ["libc++_static.a", "libc++abi.a"] {
            fs::copy(lib.join(archive), out.join(archive))
                .unwrap_or_else(|e| panic!("copy {archive}: {e}"));
        }
        println!("cargo:rustc-link-lib=static=c++_static");
        println!("cargo:rustc-link-lib=static=c++abi");
    }
    println!("cargo:rustc-cfg=paperwarden_tesseract");
}

fn write(path: &Path, contents: &str) {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).unwrap_or_else(|e| panic!("create {}: {e}", parent.display()));
    }
    fs::write(path, contents).unwrap_or_else(|e| panic!("write {}: {e}", path.display()));
}

fn c_build(msvc: bool) -> cc::Build {
    let mut build = cc::Build::new();
    build.warnings(false);
    if msvc {
        build.define("_CRT_SECURE_NO_WARNINGS", None);
    }
    build
}

fn cpp_build(msvc: bool, tess: &Path, config: &Path, lept: &Path, lept_config: &Path) -> cc::Build {
    let mut build = cc::Build::new();
    build
        .cpp(true)
        .warnings(false)
        .define("HAVE_CONFIG_H", None)
        // On the command line, not in config_auto.h: it changes the layout of
        // `ImageData`, so every file must see it, also those that include
        // imagedata.h without the config.
        .define("TESSERACT_IMAGEDATA_AS_PIX", None)
        .include(config)
        .include(tess.join("include"))
        .include(lept)
        .include(lept_config);
    for dir in [
        "api", "arch", "ccmain", "ccstruct", "ccutil", "classify", "cutil", "dict", "lstm",
        "textord", "viewer", "wordrec",
    ] {
        build.include(tess.join("src").join(dir));
    }
    if msvc {
        build
            .flag("/std:c++17")
            .flag("/EHsc")
            .flag("/utf-8")
            .define("_CRT_SECURE_NO_WARNINGS", None)
            .define("_CRT_NONSTDC_NO_DEPRECATE", None)
            .define("_USE_MATH_DEFINES", None)
            .define("NOMINMAX", None)
            .define("_DISABLE_CONSTEXPR_MUTEX_CONSTRUCTOR", None);
    } else {
        build.flag("-std=c++17");
    }
    build
}

/// Every `.<ext>` file directly in `dir`, sorted.
fn sources(dir: &Path, ext: &str) -> Vec<PathBuf> {
    let mut files: Vec<PathBuf> = fs::read_dir(dir)
        .unwrap_or_else(|e| panic!("read {}: {e}", dir.display()))
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| path.extension().is_some_and(|e| e == ext))
        .collect();
    files.sort();
    files
}

/// The `.cpp` files in a `set(NAME ...)` block of Tesseract's
/// `cmake/SourceLists.cmake`.
fn cmake_list(text: &str, name: &str) -> Vec<String> {
    let start = format!("set({name}\n");
    let Some(begin) = text.find(&start) else {
        panic!("{name} not found in SourceLists.cmake");
    };
    let body = text.get(begin + start.len()..).unwrap_or_default();
    let end = body.find(')').unwrap_or(body.len());
    body.get(..end)
        .unwrap_or_default()
        .lines()
        .map(str::trim)
        .filter(|line| line.ends_with(".cpp"))
        .map(str::to_owned)
        .collect()
}

/// Tesseract's own list of library sources, minus the legacy engine, plus
/// the portable SIMD dispatch.
fn tesseract_sources(tess: &Path) -> Vec<PathBuf> {
    let lists = fs::read_to_string(tess.join("cmake/SourceLists.cmake"))
        .unwrap_or_else(|e| panic!("read SourceLists.cmake: {e}"))
        .replace("\r\n", "\n");
    let legacy = cmake_list(&lists, "TESSERACT_SRC_LEGACY");
    let mut files = Vec::new();
    for module in [
        "API", "CCMAIN", "CCSTRUCT", "CCUTIL", "CLASSIFY", "CUTIL", "DICT", "LSTM", "TEXTORD",
        "VIEWER", "WORDREC", "ARCH",
    ] {
        for file in cmake_list(&lists, &format!("TESSERACT_SRC_{module}")) {
            if !legacy.contains(&file) {
                files.push(tess.join(file));
            }
        }
    }
    if files.len() < 100 {
        panic!(
            "only {} Tesseract sources found; SourceLists.cmake changed?",
            files.len()
        );
    }
    files
}

struct Simd {
    files: Vec<PathBuf>,
    flags: Vec<&'static str>,
    defines: Vec<&'static str>,
}

/// The SIMD kernels for this target: SSE 4.1 on x86_64 (chosen at run time
/// by `simddetect.cpp`), NEON on 64-bit ARM. The AVX variants are left out
/// for now: phones are ARM.
fn simd_sources(tess: &Path, arch: &str, msvc: bool) -> Simd {
    let arch_dir = tess.join("src/arch");
    match arch {
        "x86_64" if !msvc => Simd {
            files: vec![
                arch_dir.join("dotproductsse.cpp"),
                arch_dir.join("intsimdmatrixsse.cpp"),
            ],
            flags: vec!["-msse4.1"],
            defines: vec!["HAVE_SSE4_1"],
        },
        "aarch64" => Simd {
            files: vec![
                arch_dir.join("dotproductneon.cpp"),
                arch_dir.join("functionsneon.cpp"),
                arch_dir.join("intsimdmatrixneon.cpp"),
            ],
            flags: vec![],
            defines: vec!["HAVE_NEON"],
        },
        _ => Simd {
            files: vec![],
            flags: vec![],
            defines: vec![],
        },
    }
}

/// The NDK directory holding `libc++_static.a` for this target, found next to
/// the NDK compiler: `<toolchain>/bin/clang++` and
/// `<toolchain>/sysroot/usr/lib/<triple>/`.
fn ndk_libcxx_dir(build: &cc::Build) -> PathBuf {
    let triple = match env::var("CARGO_CFG_TARGET_ARCH")
        .unwrap_or_default()
        .as_str()
    {
        "aarch64" => "aarch64-linux-android",
        "arm" => "arm-linux-androideabi",
        "x86_64" => "x86_64-linux-android",
        "x86" => "i686-linux-android",
        other => panic!("no NDK libc++ for architecture {other}"),
    };
    let compiler = build.get_compiler();
    let toolchain = compiler
        .path()
        .parent()
        .and_then(Path::parent)
        .unwrap_or_else(|| panic!("cannot find the NDK from {}", compiler.path().display()));
    let lib = toolchain.join("sysroot/usr/lib").join(triple);
    if !lib.join("libc++_static.a").is_file() {
        panic!("libc++_static.a not found in {}", lib.display());
    }
    lib
}
