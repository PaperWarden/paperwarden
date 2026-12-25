//! The functions and types Dart can call. `flutter_rust_bridge_codegen`
//! generates bindings for everything public under this module, so keep it
//! narrow (`ARCHITECTURE.md`: "Narrow, generated Flutter-to-Rust contract").

pub mod convert;
pub mod document;
pub mod find;
pub mod form;
pub mod inspect;
pub mod ocr;
pub mod picked;
pub mod probe;
pub mod render;
pub mod scan;
pub mod settings;
pub mod transform;
