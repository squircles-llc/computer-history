//! An index of the words of text passages, over Tantivy, behind a C interface.
//!
//! A passage is an identifier and a text. The index answers which passages best match
//! a query's words by BM25. It stores no text: it can always be made again from the
//! passages, so a folder that cannot be read is removed and built anew by the caller.
//!
//! Two fields hold a passage's words. `text` holds each word's stem. `prefix` holds
//! every prefix of every stem, so that the last word of a query, still being typed, is
//! one term like any other and the engine can skip passages that cannot reach the best
//! results.

use std::collections::BTreeSet;
use std::ffi::{c_char, CStr};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use std::sync::Mutex;

use tantivy::collector::{DocSetCollector, TopDocs};
use tantivy::directory::MmapDirectory;
use tantivy::query::{BooleanQuery, Occur, Query, TermQuery, TermSetQuery};
use tantivy::schema::{Field, IndexRecordOption, Schema, TextFieldIndexing, TextOptions, FAST, INDEXED};
use tantivy::tokenizer::{
    AsciiFoldingFilter, Language, LowerCaser, RemoveLongFilter, SimpleTokenizer, Stemmer, TextAnalyzer, Token,
    TokenFilter, TokenStream, Tokenizer,
};
use tantivy::{doc, DocAddress, Index, IndexReader, IndexWriter, ReloadPolicy, Searcher, Term};

/// The design of the index: its fields and how text becomes terms. A folder written
/// with another number is not opened.
const DESIGN: &str = "1";
const DESIGN_FILE: &str = "design";
/// Words longer than this are left out: they are not words anyone types.
const LONGEST_WORD: usize = 64;
/// Memory the writer may use before it writes a segment.
const WRITER_MEMORY: usize = 20 << 20;
/// Segments are searched side by side on at most this many threads.
const SEARCH_THREADS: usize = 8;

pub struct WordIndex {
    writer: Mutex<IndexWriter>,
    reader: IndexReader,
    identifier: Field,
    text: Field,
    prefix: Field,
}

/// Gives every prefix of each token: one character, two, and so on to the whole token.
#[derive(Clone)]
struct Prefixes;

#[derive(Clone)]
struct PrefixesTokenizer<T: Tokenizer>(T);

struct PrefixesStream<T> {
    tail: T,
    token: Token,
    whole: String,
    end: usize,
}

impl TokenFilter for Prefixes {
    type Tokenizer<T: Tokenizer> = PrefixesTokenizer<T>;

    fn transform<T: Tokenizer>(self, tokenizer: T) -> PrefixesTokenizer<T> {
        PrefixesTokenizer(tokenizer)
    }
}

impl<T: Tokenizer> Tokenizer for PrefixesTokenizer<T> {
    type TokenStream<'a> = PrefixesStream<T::TokenStream<'a>>;

    fn token_stream<'a>(&'a mut self, text: &'a str) -> Self::TokenStream<'a> {
        PrefixesStream { tail: self.0.token_stream(text), token: Token::default(), whole: String::new(), end: 0 }
    }
}

impl<T: TokenStream> TokenStream for PrefixesStream<T> {
    fn advance(&mut self) -> bool {
        while self.end >= self.whole.len() {
            if !self.tail.advance() {
                return false;
            }
            self.token = self.tail.token().clone();
            self.whole = std::mem::take(&mut self.token.text);
            self.end = 0;
        }
        let width = self.whole[self.end..].chars().next().map_or(1, char::len_utf8);
        self.end += width;
        self.token.text.clear();
        self.token.text.push_str(&self.whole[..self.end]);
        true
    }

    fn token(&self) -> &Token {
        &self.token
    }

    fn token_mut(&mut self) -> &mut Token {
        &mut self.token
    }
}

/// Text to stems: split where a character is not a letter or a digit, lower case,
/// accents removed, English stemming.
fn stems() -> TextAnalyzer {
    TextAnalyzer::builder(SimpleTokenizer::default())
        .filter(RemoveLongFilter::limit(LONGEST_WORD))
        .filter(LowerCaser)
        .filter(AsciiFoldingFilter)
        .filter(Stemmer::new(Language::English))
        .build()
}

fn stem_prefixes() -> TextAnalyzer {
    TextAnalyzer::builder(SimpleTokenizer::default())
        .filter(RemoveLongFilter::limit(LONGEST_WORD))
        .filter(LowerCaser)
        .filter(AsciiFoldingFilter)
        .filter(Stemmer::new(Language::English))
        .filter(Prefixes)
        .build()
}

fn stems_of(text: &str) -> Vec<String> {
    let mut analyzer = stems();
    let mut stream = analyzer.token_stream(text);
    let mut found = Vec::new();
    while let Some(token) = stream.next() {
        found.push(token.text.clone());
    }
    found
}

impl WordIndex {
    fn open(directory: &Path) -> tantivy::Result<WordIndex> {
        std::fs::create_dir_all(directory)?;
        let design = directory.join(DESIGN_FILE);
        match std::fs::read_to_string(&design) {
            Ok(found) if found == DESIGN => {}
            Ok(_) => return Err(tantivy::TantivyError::SchemaError("the index is of another design".into())),
            // A folder with files of an index and no design is not ours to read either.
            Err(_) if directory.join("meta.json").exists() => {
                return Err(tantivy::TantivyError::SchemaError("the index names no design".into()))
            }
            Err(_) => std::fs::write(&design, DESIGN)?,
        }
        let mut schema = Schema::builder();
        let identifier = schema.add_u64_field("identifier", INDEXED | FAST);
        let counted = |tokenizer: &str| {
            TextOptions::default().set_indexing_options(
                TextFieldIndexing::default().set_tokenizer(tokenizer).set_index_option(IndexRecordOption::WithFreqs),
            )
        };
        let text = schema.add_text_field("text", counted("stems"));
        let prefix = schema.add_text_field("prefix", counted("stemPrefixes"));
        let mut index = Index::open_or_create(MmapDirectory::open(directory)?, schema.build())?;
        index.tokenizers().register("stems", stems());
        index.tokenizers().register("stemPrefixes", stem_prefixes());
        let threads = std::thread::available_parallelism().map_or(1, usize::from).min(SEARCH_THREADS);
        if threads > 1 {
            index.set_multithread_executor(threads)?;
        }
        let writer = index.writer_with_num_threads(1, WRITER_MEMORY)?;
        let reader = index.reader_builder().reload_policy(ReloadPolicy::Manual).try_into()?;
        Ok(WordIndex { writer: Mutex::new(writer), reader, identifier, text, prefix })
    }

    fn writer(&self) -> std::sync::MutexGuard<'_, IndexWriter> {
        // A fault while the writer was held leaves the writer usable or returns errors.
        self.writer.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn commit(&self) -> tantivy::Result<()> {
        self.writer().commit()?;
        self.reader.reload()
    }

    fn identifiers_of(&self, searcher: &Searcher, addresses: impl Iterator<Item = DocAddress>) -> tantivy::Result<Vec<u64>> {
        let columns = searcher
            .segment_readers()
            .iter()
            .map(|segment| segment.fast_fields().u64("identifier"))
            .collect::<tantivy::Result<Vec<_>>>()?;
        Ok(addresses.filter_map(|address| columns[address.segment_ord as usize].first(address.doc_id)).collect())
    }

    fn identifiers(&self) -> tantivy::Result<Vec<u64>> {
        let searcher = self.reader.searcher();
        let mut found = Vec::with_capacity(searcher.num_docs() as usize);
        for segment in searcher.segment_readers() {
            let column = segment.fast_fields().u64("identifier")?;
            let alive = segment.alive_bitset();
            for document in 0..segment.max_doc() {
                if alive.map_or(true, |alive| alive.is_alive(document)) {
                    found.extend(column.first(document));
                }
            }
        }
        Ok(found)
    }

    /// One term for a stem of the text, or for a word that is still being typed.
    fn term_query(&self, stem: &str, is_prefix: bool) -> Box<dyn Query> {
        let term = Term::from_field_text(if is_prefix { self.prefix } else { self.text }, stem);
        Box::new(TermQuery::new(term, IndexRecordOption::WithFreqs))
    }

    fn search(&self, words: &str, prefix: bool, limit: usize) -> tantivy::Result<Vec<u64>> {
        let (whole, typed) = query_stems(words, prefix);
        let mut clauses: Vec<(Occur, Box<dyn Query>)> = Vec::new();
        if let Some(typed) = typed {
            clauses.push((Occur::Should, self.term_query(&typed, true)));
        }
        for stem in &whole {
            clauses.push((Occur::Should, self.term_query(stem, false)));
        }
        if clauses.is_empty() || limit == 0 {
            return Ok(Vec::new());
        }
        let searcher = self.reader.searcher();
        let best = searcher.search(&BooleanQuery::new(clauses), &TopDocs::with_limit(limit).order_by_score())?;
        let identifiers = self.identifiers_of(&searcher, best.iter().map(|(_, address)| *address))?;
        // Among equal scores the newer passage comes first.
        let mut scored: Vec<(f32, u64)> = best.iter().map(|(score, _)| *score).zip(identifiers).collect();
        scored.sort_by(|a, b| b.0.total_cmp(&a.0).then(b.1.cmp(&a.1)));
        Ok(scored.into_iter().map(|(_, identifier)| identifier).collect())
    }

    fn holding(&self, word: &str, prefix: bool, among: &[u64]) -> tantivy::Result<Vec<u64>> {
        let stems = stems_of(word);
        if stems.is_empty() || among.is_empty() {
            return Ok(Vec::new());
        }
        let last = stems.len() - 1;
        let mut clauses: Vec<(Occur, Box<dyn Query>)> =
            stems.iter().enumerate().map(|(place, stem)| (Occur::Must, self.term_query(stem, prefix && place == last))).collect();
        let asked = among.iter().map(|identifier| Term::from_field_u64(self.identifier, *identifier));
        clauses.push((Occur::Must, Box::new(TermSetQuery::new(asked))));
        let searcher = self.reader.searcher();
        let found = searcher.search(&BooleanQuery::new(clauses), &DocSetCollector)?;
        self.identifiers_of(&searcher, found.into_iter())
    }
}

/// A query's words as they are looked up: the stems written in full, and the stem of the
/// last word when it is still being typed.
fn query_stems(words: &str, prefix: bool) -> (BTreeSet<String>, Option<String>) {
    let mut stems = stems_of(words);
    let typed = if prefix { stems.pop() } else { None };
    let mut whole: BTreeSet<String> = stems.into_iter().collect();
    if let Some(typed) = &typed {
        // The word being typed covers the same word written in full.
        whole.remove(typed);
    }
    (whole, typed)
}

/// Which lines of a text hold any of a query's words, by the same rules as the index.
fn lines_holding(words: &str, prefix: bool, text: &str) -> Vec<u32> {
    let (whole, typed) = query_stems(words, prefix);
    let mut analyzer = stems();
    let mut found = Vec::new();
    for (number, line) in text.split('\n').enumerate() {
        let mut stream = analyzer.token_stream(line);
        while let Some(token) = stream.next() {
            if whole.contains(&token.text) || typed.as_ref().is_some_and(|typed| token.text.starts_with(typed.as_str())) {
                found.push(number as u32);
                break;
            }
        }
    }
    found
}

/// Runs a body of the C interface. A fault or an error inside it becomes `failure`.
fn guarded<T>(failure: T, body: impl FnOnce() -> tantivy::Result<T>) -> T {
    match catch_unwind(AssertUnwindSafe(body)) {
        Ok(Ok(value)) => value,
        _ => failure,
    }
}

unsafe fn text<'a>(bytes: *const u8, length: usize) -> std::borrow::Cow<'a, str> {
    String::from_utf8_lossy(std::slice::from_raw_parts(bytes, length))
}

/// Copies identifiers out and returns their number, or only the number when they do not fit.
unsafe fn give(found: &[u64], identifiers: *mut u64, capacity: usize) -> i64 {
    if found.len() <= capacity {
        std::ptr::copy_nonoverlapping(found.as_ptr(), identifiers, found.len());
    }
    found.len() as i64
}

/// # Safety
/// `directory` is a C string; `in_use` points to a flag.
#[no_mangle]
pub unsafe extern "C" fn word_index_open(directory: *const c_char, in_use: *mut bool) -> *mut WordIndex {
    let directory = CStr::from_ptr(directory).to_string_lossy().into_owned();
    *in_use = false;
    match catch_unwind(AssertUnwindSafe(|| WordIndex::open(Path::new(&directory)))) {
        Ok(Ok(index)) => Box::into_raw(Box::new(index)),
        Ok(Err(tantivy::TantivyError::LockFailure(..))) => {
            *in_use = true;
            std::ptr::null_mut()
        }
        _ => std::ptr::null_mut(),
    }
}

/// # Safety
/// `index` came from `word_index_open` and is not used again.
#[no_mangle]
pub unsafe extern "C" fn word_index_close(index: *mut WordIndex) {
    let index = Box::from_raw(index);
    let _ = catch_unwind(AssertUnwindSafe(move || drop(index)));
}

/// # Safety
/// `index` is open; `text` points to `length` bytes.
#[no_mangle]
pub unsafe extern "C" fn word_index_add(index: *mut WordIndex, identifier: u64, bytes: *const u8, length: usize) -> i32 {
    let index = &*index;
    let passage = text(bytes, length).into_owned();
    guarded(-1, || {
        index.writer().add_document(doc!(index.identifier => identifier, index.text => passage.clone(), index.prefix => passage))?;
        Ok(0)
    })
}

/// # Safety
/// `index` is open; `identifiers` points to `count` identifiers.
#[no_mangle]
pub unsafe extern "C" fn word_index_remove(index: *mut WordIndex, identifiers: *const u64, count: usize) -> i32 {
    let index = &*index;
    let identifiers = std::slice::from_raw_parts(identifiers, count);
    guarded(-1, || {
        let writer = index.writer();
        for identifier in identifiers {
            writer.delete_term(Term::from_field_u64(index.identifier, *identifier));
        }
        Ok(0)
    })
}

/// # Safety
/// `index` is open.
#[no_mangle]
pub unsafe extern "C" fn word_index_commit(index: *mut WordIndex) -> i32 {
    let index = &*index;
    guarded(-1, || index.commit().map(|_| 0))
}

/// # Safety
/// `index` is open.
#[no_mangle]
pub unsafe extern "C" fn word_index_count(index: *mut WordIndex) -> i64 {
    let index = &*index;
    guarded(-1, || Ok(index.reader.searcher().num_docs() as i64))
}

/// # Safety
/// `index` is open; `identifiers` has room for `capacity` identifiers.
#[no_mangle]
pub unsafe extern "C" fn word_index_identifiers(index: *mut WordIndex, identifiers: *mut u64, capacity: usize) -> i64 {
    let index = &*index;
    guarded(-1, || Ok(give(&index.identifiers()?, identifiers, capacity)))
}

/// # Safety
/// `index` is open; `words` points to `length` bytes; `identifiers` has room for `capacity` identifiers.
#[no_mangle]
pub unsafe extern "C" fn word_index_search(
    index: *mut WordIndex, words: *const u8, length: usize, prefix: bool, identifiers: *mut u64, capacity: usize,
) -> i64 {
    let index = &*index;
    let words = text(words, length);
    guarded(-1, || Ok(give(&index.search(&words, prefix, capacity)?, identifiers, capacity)))
}

/// # Safety
/// `index` is open; `word` points to `length` bytes; `among` and `found` point to `count` identifiers.
#[no_mangle]
pub unsafe extern "C" fn word_index_holding(
    index: *mut WordIndex, word: *const u8, length: usize, prefix: bool, among: *const u64, count: usize, found: *mut u64,
) -> i64 {
    let index = &*index;
    let word = text(word, length);
    let among = std::slice::from_raw_parts(among, count);
    guarded(-1, || Ok(give(&index.holding(&word, prefix, among)?, found, count)))
}

/// # Safety
/// `words` points to `words_length` bytes and `text` to `text_length` bytes; `lines` has room for `capacity` numbers.
#[no_mangle]
pub unsafe extern "C" fn word_index_lines(
    words: *const u8, words_length: usize, prefix: bool, bytes: *const u8, text_length: usize, lines: *mut u32, capacity: usize,
) -> i64 {
    let words = text(words, words_length);
    let passage = text(bytes, text_length);
    guarded(-1, || {
        let found = lines_holding(&words, prefix, &passage);
        if found.len() <= capacity {
            std::ptr::copy_nonoverlapping(found.as_ptr(), lines, found.len());
        }
        Ok(found.len() as i64)
    })
}
