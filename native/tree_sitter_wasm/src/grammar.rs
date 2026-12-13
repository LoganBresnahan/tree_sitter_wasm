//! A compiled grammar: its language, its query, and the one parser that runs it.

use std::collections::HashMap;
use std::ops::{Deref, DerefMut};
use std::path::PathBuf;
use std::sync::{Condvar, Mutex, OnceLock};

use tree_sitter::{wasmtime::Engine, Language, Parser, Query, WasmStore};
use wasmtime::{Cache, CacheConfig, Config};

use crate::Until;

/// A compiled, reusable grammar. The query and the language are read by any number of callers at
/// once. Parsing changes the parser, so one call has it at a time and the others wait for it,
/// each on its own thread and for as long as it was told to (`parser`).
pub struct Grammar {
    pub language: Language,
    pub query: Query,
    // `None` while a parse has it.
    parser: Mutex<Option<Parser>>,
    back: Condvar,
}

#[rustler::resource_impl]
impl rustler::Resource for Grammar {}

impl Grammar {
    /// The parser, once it is free, or `None` if it isn't by `until`.
    pub fn parser(&self, until: Until) -> Option<Lent<'_>> {
        let mut held = self
            .parser
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());

        loop {
            if held.is_some() {
                return Some(Lent {
                    grammar: self,
                    parser: held.take(),
                });
            }

            let left = until.left()?;
            held = self
                .back
                .wait_timeout(held, left)
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .0;
        }
    }
}

/// The parser, given back when this is dropped: ready to start over, whatever became of the parse
/// (one that was cut short would otherwise be carried on by the next).
pub struct Lent<'a> {
    grammar: &'a Grammar,
    parser: Option<Parser>,
}

impl Deref for Lent<'_> {
    type Target = Parser;
    fn deref(&self) -> &Parser {
        self.parser
            .as_ref()
            .expect("a lent parser is there until it is given back")
    }
}

impl DerefMut for Lent<'_> {
    fn deref_mut(&mut self) -> &mut Parser {
        self.parser
            .as_mut()
            .expect("a lent parser is there until it is given back")
    }
}

impl Drop for Lent<'_> {
    fn drop(&mut self) {
        if let Some(mut parser) = self.parser.take() {
            parser.reset();
            let mut held = self
                .grammar
                .parser
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            *held = Some(parser);
            self.grammar.back.notify_one();
        }
    }
}

/// One engine per cache directory (and one with none), made on first use and shared by every
/// grammar after: an engine is thread-safe, and a cache starts a worker thread of its own.
///
/// A directory that can't be used (not absolute, not creatable) gets an engine with no cache,
/// never an error. The cache keys each module on wasmtime's version and the compiler's settings
/// (`Config::module_version`, the default), and checks the version again when loading one, so
/// another wasmtime never runs a stale artifact: it misses and compiles.
fn engine(cache_dir: &str) -> Engine {
    static ENGINES: OnceLock<Mutex<HashMap<String, Engine>>> = OnceLock::new();
    let engines = ENGINES.get_or_init(|| Mutex::new(HashMap::new()));
    let mut engines = engines
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());

    engines
        .entry(cache_dir.to_string())
        .or_insert_with(|| cached_engine(cache_dir).unwrap_or_default())
        .clone()
}

fn cached_engine(cache_dir: &str) -> Option<Engine> {
    if cache_dir.is_empty() {
        return None;
    }

    let mut cache_config = CacheConfig::new();
    cache_config.with_directory(PathBuf::from(cache_dir));
    let cache = Cache::new(cache_config).ok()?;
    let mut config = Config::new();
    config.cache(Some(cache));
    Engine::new(&config).ok()
}

pub fn build(grammar: &[u8], name: &str, scm: &str, cache_dir: &str) -> Result<Grammar, String> {
    // The binding makes a C string of it, and panics where it can't.
    if name.contains('\0') {
        return Err(format!(
            "load_language({name:?}): a name can't have a zero byte in it"
        ));
    }

    let engine = engine(cache_dir);
    let mut store = WasmStore::new(&engine).map_err(|e| format!("wasm_store: {e:?}"))?;
    let language = store
        .load_language(name, grammar)
        .map_err(|e| format!("load_language({name}): {e:?}"))?;

    let mut parser = Parser::new();
    parser
        .set_wasm_store(store)
        .map_err(|e| format!("set_wasm_store: {e:?}"))?;
    parser
        .set_language(&language)
        .map_err(|e| format!("set_language: {e:?}"))?;

    let query = query(&language, scm)?;

    Ok(Grammar {
        language,
        query,
        parser: Mutex::new(Some(parser)),
        back: Condvar::new(),
    })
}

pub fn query(language: &Language, scm: &str) -> Result<Query, String> {
    Query::new(language, scm).map_err(|e| format!("query: {e:?}"))
}
