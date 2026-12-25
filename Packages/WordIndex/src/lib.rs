//! An index of the words of the entries that search ranks, over Tantivy, behind a C interface.
//!
//! An entry has an identifier, its text and the identifiers of the apps that supplied
//! names in that text. The index answers which entries best match a query's words
//! by BM25. It stores no copy of the text. The caller can rebuild an unreadable
//! index from the entries.
//!
//! Two fields hold an entry's words. `text` holds each word. `prefix` holds the prefixes
//! of every word up to `LONGEST_PREFIX` characters, so that the last word of a query, still
//! being typed, is one term like any other and the engine can skip entries that cannot
//! reach the best results. A longer word being typed is ranked by its prefix of that
//! length, among the entries that hold a word beginning with all of it (Elasticsearch's
//! `index_prefixes`).
//!
//! Words are not stemmed. An entry's language is not known, and one language's rules
//! applied to every language join words that are not related; this is Lucene's standard
//! analysis for text of unknown language. Other forms of a word are found by meaning.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::ffi::{c_char, CStr};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::io::ErrorKind;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, SystemTime};

use tantivy::collector::sort_key::{NaturalComparator, SortBySimilarityScore};
use tantivy::collector::{DocSetCollector, FilterCollector, SegmentSortKeyComputer, SortKeyComputer, TopDocs};
use tantivy::directory::error::{DeleteError, LockError, OpenReadError, OpenWriteError};
use tantivy::directory::{CompositeFile, Directory, DirectoryLock, FileHandle, Lock, MmapDirectory, RamDirectory, WatchCallback, WatchHandle, WritePtr};
use tantivy::fastfield::Column;
use tantivy::index::{SegmentComponent, SegmentId};
use tantivy::merge_policy::{LogMergePolicy, MergePolicy, NoMergePolicy};
use tantivy::query::{
    BooleanQuery, Bm25StatisticsProvider, BoostQuery, ConstScoreQuery, DisjunctionMaxQuery, FuzzyTermQuery, Occur, Query, RegexQuery, TermQuery, TermSetQuery,
};
use tantivy::schema::{Field, IndexRecordOption, Schema, TextFieldIndexing, TextOptions, FAST, INDEXED};
use tantivy::tokenizer::{AsciiFoldingFilter, LowerCaser, RawTokenizer, TextAnalyzer, Token, TokenFilter, TokenStream, Tokenizer};
use tantivy::termdict::TermDictionary;
use tantivy::{
    doc, DocId, DocSet, FutureResult, Index, IndexReader, IndexWriter, ReloadPolicy, Score, Searcher, SegmentMeta, SegmentReader, TantivyDocument,
    TantivyError, Term, TERMINATED,
};

mod tables;

/// The design of the index: what its documents are, its fields and how text becomes
/// terms. A folder written with another number is not opened. What the documents are is
/// part of the design because nothing else in a folder tells it: a folder that holds other
/// texts under their own identifiers would be read as entries.
const DESIGN: &str = "10";
const DESIGN_FILE: &str = "design";
/// Longest word, in characters. A longer run of letters and digits is cut into pieces of
/// this length, as Lucene's standard tokenizer does.
const LONGEST_WORD: usize = 255;
/// Longest prefix of a word that `prefix` holds, in characters: Elasticsearch's default for
/// `index_prefixes`. A prefix of a few characters is in nearly as many entries as a short
/// word; longer ones are each in few, and were most of the index when every prefix was kept.
const LONGEST_PREFIX: usize = 5;
/// Memory the writer may use before it writes a segment.
const WRITER_MEMORY: usize = 20 << 20;
/// How many entries one queued deletion names.
const REMOVAL_BATCH: usize = 50_000;

/// How old the files of a segment are before a deletion of old recordings writes it again. Such
/// a deletion takes a few entries every day, and most of a large index would be written each time.
const REWRITE_AGE: Duration = Duration::from_secs(7 * 24 * 60 * 60);

/// Segments are searched side by side on at most this many threads.
const SEARCH_THREADS: usize = 8;

/// How opening an index ended (`WordIndexOpening` in the C interface).
#[repr(i32)]
pub enum Opening {
    Done = 0,
    InUse = 1,
    Unreadable = 2,
    Failed = 3,
    DoneWithFilesLeft = 4,
}

/// Which segments that hold removed entries are written again (`WordIndexRewrites` in the C
/// interface).
#[repr(i32)]
#[derive(Clone, Copy)]
pub enum Rewrites {
    None = 0,
    Old = 1,
    All = 2,
}

/// How a merge ended (`WordIndexMergeEnd` in the C interface).
#[repr(i32)]
pub enum MergeEnd {
    Merged = 0,
    Obsolete = 1,
    Failed = 2,
}

/// A merge of segments that the engine works on, on threads of its own.
pub struct Merge {
    result: FutureResult<Option<SegmentMeta>>,
    index: Index,
    segments: Vec<SegmentId>,
}

/// The files of an index, where a merge can be held as it begins to write, so that a caller
/// can do other work while a merge is surely under way (`word_index_hold_merges`).
#[derive(Clone, Debug)]
struct Files {
    files: MmapDirectory,
    hold: Arc<MergeHold>,
}

#[derive(Debug, Default)]
struct MergeHold {
    /// Whether merges are held, and whether one is held now.
    state: Mutex<(bool, bool)>,
    changed: Condvar,
}

impl MergeHold {
    fn state(&self) -> std::sync::MutexGuard<'_, (bool, bool)> {
        self.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Holds the engine's merge thread while merges are held.
    fn pass(&self) {
        // The engine's merges run on threads of this name.
        if !std::thread::current().name().is_some_and(|name| name.starts_with("merge_thread")) {
            return;
        }
        let mut state = self.state();
        if !state.0 {
            return;
        }
        state.1 = true;
        self.changed.notify_all();
        while state.0 {
            state = self.changed.wait(state).unwrap_or_else(|poisoned| poisoned.into_inner());
        }
        state.1 = false;
    }

    fn set(&self, holds: bool) {
        self.state().0 = holds;
        self.changed.notify_all();
    }

    /// Waits until a merge is held, at most `limit`; says whether one is.
    fn wait_until_held(&self, limit: Duration) -> bool {
        let (state, _) = self.changed.wait_timeout_while(self.state(), limit, |state| !state.1).unwrap_or_else(|poisoned| poisoned.into_inner());
        state.1
    }
}

impl Directory for Files {
    fn get_file_handle(&self, path: &Path) -> Result<Arc<dyn FileHandle>, OpenReadError> {
        self.files.get_file_handle(path)
    }

    fn delete(&self, path: &Path) -> Result<(), DeleteError> {
        self.files.delete(path)
    }

    fn exists(&self, path: &Path) -> Result<bool, OpenReadError> {
        self.files.exists(path)
    }

    fn open_write(&self, path: &Path) -> Result<WritePtr, OpenWriteError> {
        self.hold.pass();
        self.files.open_write(path)
    }

    fn atomic_read(&self, path: &Path) -> Result<Vec<u8>, OpenReadError> {
        self.files.atomic_read(path)
    }

    fn atomic_write(&self, path: &Path, data: &[u8]) -> std::io::Result<()> {
        self.files.atomic_write(path, data)
    }

    fn sync_directory(&self) -> std::io::Result<()> {
        self.files.sync_directory()
    }

    fn acquire_lock(&self, lock: &Lock) -> Result<DirectoryLock, LockError> {
        self.files.acquire_lock(lock)
    }

    fn watch(&self, callback: WatchCallback) -> tantivy::Result<WatchHandle> {
        self.files.watch(callback)
    }
}

pub struct WordIndex {
    directory: PathBuf,
    hold: Arc<MergeHold>,
    index: Index,
    writer: Mutex<IndexWriter>,
    reader: IndexReader,
    identifier: Field,
    text: Field,
    prefix: Field,
    application: Field,
    /// Whether a file that the index does not name could not be removed as it was opened.
    holds_unnamed_files: bool,
    /// The generations of the marks that were in the folder as it was opened.
    generations: HashSet<u64>,
    /// A number the caller keeps with the index's entries (`word_index_set_mark`), written
    /// with each commit and read back as the index is opened; -1 when there is none.
    mark: Mutex<i64>,
}

/// Whether a character is written in Chinese, Japanese or Korean script: Han, kana or
/// Hangul. These scripts put no spaces between words.
fn is_east_asian(character: char) -> bool {
    matches!(character as u32,
        // Han: radicals, iteration and closing marks, ideographs and their extensions.
        0x2E80..=0x2FDF | 0x3005..=0x3007 | 0x3021..=0x3029 | 0x3038..=0x303B | 0x3400..=0x4DBF | 0x4E00..=0x9FFF
        | 0xF900..=0xFAFF | 0x20000..=0x323AF
        // Hiragana and katakana, with their half-width forms and supplements.
        | 0x3041..=0x309F | 0x30A0..=0x30FF | 0x31F0..=0x31FF | 0xFF66..=0xFF9F | 0x1B000..=0x1B16F
        // Hangul syllables and letters, with their half-width forms.
        | 0x1100..=0x11FF | 0x3130..=0x318F | 0xA960..=0xA97F | 0xAC00..=0xD7FF | 0xFFA0..=0xFFDC)
}

/// Splits text into words as Lucene's standard analysis does, for text of any language:
/// - a word is a run of letters and digits; any other character separates words;
/// - Chinese, Japanese and Korean put no spaces between words, so a run of their
///   characters gives every pair of neighbouring characters, and a lone character gives
///   itself (Lucene's `CJKBigramFilter`, as in Elasticsearch's `cjk` analyzer);
/// - a word whose parts are joined by a change of case or between letters and digits
///   also gives each part, after the whole word, and text between spaces whose words are
///   joined by other characters (`bom_sniffing`, `raw-output0`) also gives the whole of
///   it, before its words (Elasticsearch's `word_delimiter_graph` after a whitespace
///   tokenizer, with `preserve_original`), so that a name is found whole or by a part.
#[derive(Clone, Default)]
struct Words;

/// The words of one text, made at once.
struct WordStream {
    tokens: Vec<Token>,
    next: usize,
}

impl TokenStream for WordStream {
    fn advance(&mut self) -> bool {
        self.next += 1;
        self.next <= self.tokens.len()
    }

    fn token(&self) -> &Token {
        &self.tokens[self.next - 1]
    }

    fn token_mut(&mut self) -> &mut Token {
        &mut self.tokens[self.next - 1]
    }
}

impl Tokenizer for Words {
    type TokenStream<'a> = WordStream;

    fn token_stream<'a>(&'a mut self, text: &'a str) -> WordStream {
        // The words are those of the text as `searchable` writes it, and so are their places.
        let text = &*searchable(text);
        let mut tokens = Vec::new();
        split(text, &mut |start, end| {
            let position = tokens.len();
            tokens.push(Token { offset_from: start, offset_to: end, position, text: text[start..end].to_owned(), position_length: 1 });
        });
        WordStream { tokens, next: 0 }
    }
}

/// The words of text that `searchable` wrote, in order, each given to `word` by its start and
/// end, without making a string of any: indexing keeps each word, and comparing two texts'
/// words only needs a number for each.
fn split(text: &str, word: &mut impl FnMut(usize, usize)) {
    let mut start = None;
    for (place, character) in text.char_indices().chain(std::iter::once((text.len(), ' '))) {
        match (start, character.is_whitespace()) {
            (None, false) => start = Some(place),
            (Some(from), true) => {
                joined(word, text, from, place);
                runs(word, text, from, place);
                start = None;
            }
            _ => {}
        }
    }
}

/// Text as its words are kept and looked for: in Unicode's compatibility composition (NFKC,
/// Unicode Standard Annex #15), so that a word typed with its accents as letters of their own
/// (as some file names keep them), or drawn with a ligature, a full-width letter or an Arabic
/// presentation form, is the word typed plainly. Then:
/// - every apostrophe as U+0027: what Unicode's confusables (Unicode Technical Standard #39)
///   map to it and is no letter of an alphabet nor a mark, such as U+2019 and U+02BC, which
///   Ukrainian writes inside words (`tables.py`);
/// - every decimal digit as its ASCII digit, as Lucene's `DecimalDigitFilter` does;
/// - Arabic and Persian letters as Lucene's `ArabicNormalizer` and `PersianNormalizer` write
///   them: the forms of alef with hamza or madda as alef, alef maksura, Farsi yeh and yeh
///   barree as yeh, teh marbuta, heh goal and heh with yeh as heh, keheh as kaf, and the
///   short vowels, shadda, sukun, hamza above and the stretching tatweel left out. Urdu is
///   written with the same letters.
/// Text in ASCII is as it is.
fn searchable(text: &str) -> std::borrow::Cow<'_, str> {
    use unicode_normalization::{is_nfkc_quick, IsNormalized, UnicodeNormalization};
    if text.is_ascii() {
        return std::borrow::Cow::Borrowed(text);
    }
    let folds = |c: char| folded(c) != Some(c);
    if is_nfkc_quick(text.chars()) == IsNormalized::Yes && !text.chars().any(folds) {
        return std::borrow::Cow::Borrowed(text);
    }
    std::borrow::Cow::Owned(text.nfkc().filter_map(folded).collect())
}

/// One character as `searchable` writes it, or `None` when it is left out.
fn folded(c: char) -> Option<char> {
    let code = c as u32;
    if code < 0x80 {
        return Some(c);
    }
    if tables::APOSTROPHES.binary_search(&code).is_ok() {
        return Some('\'');
    }
    let zero = match tables::DIGIT_ZEROS.binary_search(&code) {
        Ok(place) => Some(tables::DIGIT_ZEROS[place]),
        Err(0) => None,
        Err(place) => Some(tables::DIGIT_ZEROS[place - 1]).filter(|zero| code - zero < 10),
    };
    if let Some(zero) = zero {
        return char::from_digit(code - zero, 10);
    }
    match c {
        // Alef with madda, hamza above, hamza below.
        '\u{0622}' | '\u{0623}' | '\u{0625}' => Some('\u{0627}'),
        // Alef maksura, Farsi yeh, yeh barree.
        '\u{0649}' | '\u{06CC}' | '\u{06D2}' => Some('\u{064A}'),
        // Teh marbuta, heh goal, heh with yeh above.
        '\u{0629}' | '\u{06C1}' | '\u{06C0}' => Some('\u{0647}'),
        // Keheh.
        '\u{06A9}' => Some('\u{0643}'),
        // Tatweel; fathatan to sukun; hamza above.
        '\u{0640}' | '\u{064B}'..='\u{0652}' | '\u{0654}' => None,
        _ => Some(c),
    }
}

/// Whether a character belongs to a word: a letter, a digit, or a mark that rests on one,
/// such as a Devanagari virama or an accent that has no letter composed with it.
fn is_word(c: char) -> bool {
    c.is_alphanumeric() || is_mark(c)
}

/// Whether a character is a combining mark; none is in ASCII, which most words are, and the
/// table is not read for them.
fn is_mark(c: char) -> bool {
    !c.is_ascii() && unicode_normalization::char::is_combining_mark(c)
}

/// Text between spaces whose words are joined by other characters: the whole of it, without
/// what stands before its first word and after its last, unless it holds Chinese, Japanese
/// or Korean, whose sentences have no spaces, or is longer than a word may be.
fn joined(word: &mut impl FnMut(usize, usize), text: &str, start: usize, end: usize) {
    let chunk = &text[start..end];
    let Some(first) = chunk.find(is_word) else { return };
    let last = chunk.rfind(is_word).map_or(chunk.len(), |place| place + chunk[place..].chars().next().map_or(1, char::len_utf8));
    let core = &chunk[first..last];
    if core.chars().all(is_word) || core.chars().any(is_east_asian) || core.chars().count() > LONGEST_WORD {
        return;
    }
    word(start + first, start + last);
}

/// The runs of letters and digits between `start` and `end`, each as words.
fn runs(word: &mut impl FnMut(usize, usize), text: &str, start: usize, end: usize) {
    // The start of the run being read, and whether it is East Asian.
    let mut run: Option<(usize, bool)> = None;
    for (place, character) in text[start..end].char_indices().map(|(place, c)| (start + place, c)).chain(std::iter::once((end, ' '))) {
        // A mark stays with the word it rests on, of whichever script.
        let kind = if is_mark(character) {
            run.map(|(_, east_asian)| east_asian).or(Some(false))
        } else {
            character.is_alphanumeric().then(|| is_east_asian(character))
        };
        if let Some((from, east_asian)) = run {
            if kind != Some(east_asian) {
                if east_asian {
                    pairs(word, text, from, place);
                } else {
                    pieces(word, text, from, place);
                }
                run = None;
            }
        }
        if run.is_none() {
            run = kind.map(|east_asian| (place, east_asian));
        }
    }
}

/// A run of Chinese, Japanese or Korean characters: every pair of neighbours.
fn pairs(word: &mut impl FnMut(usize, usize), text: &str, start: usize, end: usize) {
    let mut places = text[start..end].char_indices().map(|(place, _)| start + place).chain(std::iter::once(end));
    let (Some(mut first), Some(mut second)) = (places.next(), places.next()) else { return };
    let mut alone = true;
    for third in places {
        word(first, third);
        alone = false;
        (first, second) = (second, third);
    }
    if alone {
        word(first, second);
    }
}

/// A run of letters and digits in other scripts: the word in pieces of at most
/// `LONGEST_WORD` characters, each followed by its parts.
fn pieces(word: &mut impl FnMut(usize, usize), text: &str, start: usize, end: usize) {
    let mut places = text[start..end].char_indices().map(|(place, _)| start + place).step_by(LONGEST_WORD).chain(std::iter::once(end));
    let Some(mut from) = places.next() else { return };
    for to in places {
        word(from, to);
        parts(word, text, from, to);
        from = to;
    }
}

/// The parts of a word joined by a change of case (`camelCase`, `HTTPServer`) or between
/// letters and digits (`utf8`), when it has more than one.
fn parts(word: &mut impl FnMut(usize, usize), text: &str, start: usize, end: usize) {
    // The places where a part starts, after the first. A word with none gives no parts, and
    // most words have none, so they are found once to know and once to give.
    let cuts = || {
        let mut characters = text[start..end].char_indices().map(move |(place, c)| (start + place, c)).peekable();
        let mut before = characters.next().map(|(_, c)| c);
        std::iter::from_fn(move || {
            while let Some((place, here)) = characters.next() {
                let previous = before.replace(here)?;
                let after = characters.peek().map(|(_, c)| *c);
                let lower_to_upper = previous.is_lowercase() && here.is_uppercase();
                let upper_to_word = previous.is_uppercase() && here.is_uppercase() && after.is_some_and(char::is_lowercase);
                let mark = is_mark(previous) || is_mark(here);
                let letter_to_digit = !mark && previous.is_alphabetic() != here.is_alphabetic();
                if lower_to_upper || upper_to_word || letter_to_digit {
                    return Some(place);
                }
            }
            None
        })
    };
    if cuts().next().is_none() {
        return;
    }
    let mut from = start;
    for to in cuts().chain(std::iter::once(end)) {
        word(from, to);
        from = to;
    }
}

/// Gives the prefixes of each token: one character, two, and so on to the whole token or
/// `LONGEST_PREFIX` characters.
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
        while self.end >= self.whole.len() || self.whole[..self.end].chars().count() >= LONGEST_PREFIX {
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

/// Emits each token's ASCII-folded form and, when folding changes it, preserves the original
/// accented form at the same position (Lucene's `ASCIIFoldingFilter` with
/// `preserveOriginal = true`).
#[derive(Clone)]
struct PreserveFolded;

#[derive(Clone)]
struct PreserveFoldedTokenizer<T: Tokenizer>(T);

struct PreserveFoldedStream<T> {
    tail: T,
    folder: Option<TextAnalyzer>,
    original: Option<String>,
}

impl TokenFilter for PreserveFolded {
    type Tokenizer<T: Tokenizer> = PreserveFoldedTokenizer<T>;

    fn transform<T: Tokenizer>(self, tokenizer: T) -> PreserveFoldedTokenizer<T> {
        PreserveFoldedTokenizer(tokenizer)
    }
}

impl<T: Tokenizer> Tokenizer for PreserveFoldedTokenizer<T> {
    type TokenStream<'a> = PreserveFoldedStream<T::TokenStream<'a>>;

    fn token_stream<'a>(&'a mut self, text: &'a str) -> Self::TokenStream<'a> {
        PreserveFoldedStream {
            tail: self.0.token_stream(text),
            folder: None,
            original: None,
        }
    }
}

impl<T: TokenStream> TokenStream for PreserveFoldedStream<T> {
    fn advance(&mut self) -> bool {
        if let Some(original) = self.original.take() {
            self.tail.token_mut().text = original;
            return true;
        }
        if !self.tail.advance() {
            return false;
        }
        let token = self.tail.token_mut();
        if !token.text.is_ascii() {
            let folder = self.folder.get_or_insert_with(|| TextAnalyzer::builder(RawTokenizer::default()).filter(AsciiFoldingFilter).build());
            let folded = folder.token_stream(&token.text).next().filter(|word| word.text != token.text).map(|word| word.text.clone());
            if let Some(folded) = folded {
                self.original = Some(std::mem::replace(&mut token.text, folded));
            }
        }
        true
    }

    fn token(&self) -> &Token {
        self.tail.token()
    }

    fn token_mut(&mut self) -> &mut Token {
        self.tail.token_mut()
    }
}

/// Text to words: split by `Words`, lower case, accents folded while preserving the original
/// accented form when folding changes the token.
fn word_analyzer() -> TextAnalyzer {
    TextAnalyzer::builder(Words).filter(LowerCaser).filter(PreserveFolded).build()
}

fn prefix_analyzer() -> TextAnalyzer {
    TextAnalyzer::builder(Words).filter(LowerCaser).filter(AsciiFoldingFilter).filter(Prefixes).build()
}

/// The rule chosen over the whole scope. A smaller set, such as the frames shown, must
/// not start a different fallback just because a word is absent from that set.
#[repr(i32)]
#[derive(Clone, Copy, Default, PartialEq, Eq)]
pub enum Rule {
    #[default]
    Every = 0,
    Any = 1,
    OneEdit = 2,
    Forgiving = 3,
    /// A lookup on its own, with no ranked search to decide the rule.
    Automatic = 4,
}

/// A matching entry and the one-based position in `QueryWords.every` of the word
/// that needed an edit, or zero. That word need not be on the same line as the others.
#[repr(C)]
pub struct Hit {
    identifier: u64,
    edit: usize,
}

/// The words of a query, each with whether it is still being typed: when the last word
/// is, so is every word that reaches the end of the text (the whole of a name and its
/// last part, for example), and the others are written in full.
struct QueryWords {
    /// The words that a text holds when it holds every word of the query.
    every: BTreeSet<(String, bool)>,
    /// The other forms of those words, which only some of those texts hold.
    other: BTreeSet<(String, bool)>,
}

/// Splits a query's words into those a text must hold and their other forms.
///
/// A name gives several words: the whole of it and each of its parts (`bom_sniffing`,
/// `bom`, `sniffing`). Text that holds the whole holds the parts, since text is split by
/// the same rules, but the parts may stand joined in another way (`bom-sniffing`). So the
/// words that every match holds are the smallest ones, those that have no other word of
/// the query inside them, and the larger forms only say which match is closer.
fn query_words(text: &str, prefix: bool) -> QueryWords {
    let mut analyzer = word_analyzer();
    let mut stream = analyzer.token_stream(text);
    // The places of the words are in the text as `searchable` writes it.
    let end = searchable(text).len();
    let mut tokens: Vec<(usize, usize, String)> = Vec::new();
    let mut other = BTreeSet::new();
    let mut previous = None;
    while let Some(token) = stream.next() {
        // The second form at a position is the accented original. Only its exact
        // spelling adds to the score. The folded form is the word a match must hold.
        if previous == Some(token.position) {
            other.insert((token.text.clone(), false));
        } else {
            tokens.push((token.offset_from, token.offset_to, token.text.clone()));
        }
        previous = Some(token.position);
    }
    let mut every = BTreeSet::new();
    for (from, to, word) in &tokens {
        let has_parts = tokens.iter().any(|(start, end, _)| start >= from && end <= to && (start, end) != (from, to));
        let term = (word.clone(), prefix && *to == end);
        if has_parts {
            other.insert(term);
        } else {
            every.insert(term);
        }
    }
    // A word being typed covers the same word written in full.
    let typed: BTreeSet<String> = every.iter().filter(|(_, typed)| *typed).map(|(word, _)| word.clone()).collect();
    every.retain(|(word, is_typed)| *is_typed || !typed.contains(word));
    other.retain(|(word, _)| !every.iter().any(|(held, _)| held == word));
    QueryWords { every, other }
}

/// Entries in BM25 order, with the evidence needed to rank a reading across passages.
/// Only a partial match needs a coverage smaller than one.
#[derive(Default)]
struct SearchOutcome {
    entries: Vec<(u64, Score)>,
    coverages: Vec<f32>,
    rule: Rule,
    promoted: usize,
    required_term_count: usize,
    seeds: Vec<u64>,
}

impl QueryWords {
    fn is_empty(&self) -> bool {
        self.every.is_empty()
    }

    fn all(&self) -> impl Iterator<Item = &(String, bool)> {
        self.every.iter().chain(self.other.iter())
    }
}

impl WordIndex {
    fn open(directory: &Path) -> tantivy::Result<WordIndex> {
        std::fs::create_dir_all(directory)?;
        let design = directory.join(DESIGN_FILE);
        match std::fs::read_to_string(&design) {
            Ok(found) if found == DESIGN => {}
            Ok(_) => return Err(TantivyError::SchemaError("the index is of another design".into())),
            Err(error) if error.kind() != ErrorKind::NotFound => return Err(error.into()),
            // A folder with files of an index and no design is not ours to read either.
            Err(_) if directory.join("meta.json").exists() => {
                return Err(TantivyError::SchemaError("the index names no design".into()))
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
        let text = schema.add_text_field("text", counted("words"));
        let prefix = schema.add_text_field("prefix", counted("wordPrefixes"));
        let application = schema.add_bytes_field("application", INDEXED);
        let hold = Arc::new(MergeHold::default());
        let mut index = Index::open_or_create(Files { files: MmapDirectory::open(directory)?, hold: hold.clone() }, schema.build())?;
        index.tokenizers().register("words", word_analyzer());
        index.tokenizers().register("wordPrefixes", prefix_analyzer());
        let threads = std::thread::available_parallelism().map_or(1, usize::from).min(SEARCH_THREADS);
        if threads > 1 {
            index.set_multithread_executor(threads)?;
        }
        let writer: IndexWriter = index.writer_with_num_threads(1, WRITER_MEMORY)?;
        // The caller starts each merge (`next_merge`), one at a time, and so knows when none
        // is in work that began before a removal and still writes the words removed.
        writer.set_merge_policy(Box::new(NoMergePolicy));
        // The writer's lock is held and nothing was added yet, so a file that the index does
        // not name was left by a process that stopped while it wrote, merged or removed files.
        // One that stays, as when it may not be removed, says nothing of the index.
        let holds_unnamed_files = !remove_unnamed_files(&index, directory)?;
        let generations = marks_generations(directory);
        let reader = index.reader_builder().reload_policy(ReloadPolicy::Manual).try_into()?;
        let mark = index.load_metas()?.payload.and_then(|payload| payload.parse().ok()).unwrap_or(-1);
        Ok(WordIndex {
            directory: directory.to_path_buf(),
            hold,
            index,
            writer: Mutex::new(writer),
            reader,
            identifier,
            text,
            prefix,
            application,
            holds_unnamed_files,
            generations,
            mark: Mutex::new(mark),
        })
    }

    fn document(&self, identifier: u64, text: &str) -> TantivyDocument {
        doc!(self.identifier => identifier, self.text => text, self.prefix => text)
    }

    fn writer(&self) -> std::sync::MutexGuard<'_, IndexWriter> {
        // A fault while the writer was held leaves the writer usable or returns errors.
        self.writer.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    fn commit(&self) -> tantivy::Result<()> {
        let mut writer = self.writer();
        // A commit has the number after the last one given out, and writes the marks of removed
        // entries to files of that generation, never over a file that exists. A commit that was
        // broken off can have left one that cannot be removed. Running no operations takes a
        // number and does nothing else.
        while self.generations.contains(&(writer.run([])? + 1)) {}
        // The mark goes with the entries it was set beside, or with none of them. A merge
        // keeps the payload of the last commit.
        let mark = *self.mark.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        let mut commit = writer.prepare_commit()?;
        if mark >= 0 { commit.set_payload(&mark.to_string()) }
        commit.commit()?;
        drop(writer);
        self.reader.reload()
    }

    /// Starts the next merge the index needs, if any. First each segment that holds removed
    /// entries, and that `rewrites` names, is written again without them: a removal only marks
    /// an entry, and its words stay in the segment's files until then. After that the segments
    /// are merged by size, as the engine does by itself.
    fn next_merge(&self, rewrites: Rewrites) -> tantivy::Result<Option<Merge>> {
        let mut writer = self.writer();
        let segments = writer.index().searchable_segment_metas()?;
        let removed = segments.iter().filter(|segment| segment.has_deletes() && self.is_due(segment, rewrites)).min_by_key(|segment| segment.max_doc());
        let next = match removed {
            Some(segment) => Some(vec![segment.id()]),
            None => LogMergePolicy::default().compute_merge_candidates(&segments).into_iter().next().map(|candidate| candidate.0),
        };
        Ok(next.map(|segments| Merge { result: writer.merge(&segments), index: self.index.clone(), segments }))
    }

    /// Whether a segment is one of those to write again. A date that is still to come says
    /// nothing of the age, as after the clock was set back, and counts as old.
    fn is_due(&self, segment: &SegmentMeta, rewrites: Rewrites) -> bool {
        match rewrites {
            Rewrites::None => false,
            Rewrites::All => true,
            Rewrites::Old => {
                let terms = self.directory.join(segment.relative_path(SegmentComponent::Terms));
                let written = std::fs::metadata(terms).and_then(|file| file.modified());
                written.map_or(true, |written| SystemTime::now().duration_since(written).map_or(true, |age| age >= REWRITE_AGE))
            }
        }
    }

    /// Leaves in the folder only the files that the index names. What was queued is
    /// committed first, so that the index names every segment that the writer has, and the
    /// reader lets go of the segments it had open. No merge may be under way. Returns whether
    /// every other file could be removed.
    fn remove_replaced_files(&self) -> tantivy::Result<bool> {
        self.commit()?;
        remove_unnamed_files(&self.index, &self.directory)
    }

    /// Whether a file that the index names is missing or does not hold what was written, by
    /// the checksum in each. Other failures (a full disk, a file that may not be read) say
    /// nothing of the files.
    fn is_damaged(&self) -> bool {
        loop {
            let check = || -> tantivy::Result<bool> {
                let _: IndexReader = self.index.reader_builder().reload_policy(ReloadPolicy::Manual).try_into()?;
                for file in required_files(&self.index)? {
                    if !self.index.directory().validate_checksum(&file)? {
                        return Ok(true);
                    }
                }
                Ok(false)
            };
            let Ok(named) = named_files(&self.index) else { return check().is_err_and(|error| is_damage(&error)) };
            if !check().unwrap_or_else(|error| is_damage(&error)) {
                return false;
            }
            // The end of a merge may have taken the file away meanwhile.
            if named_files(&self.index).is_ok_and(|now| now == named) {
                return true;
            }
        }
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
}

/// The entry and the number of bytes its text takes in a read.
#[repr(C)]
pub struct WordIndexEntry {
    identifier: u64,
    length: usize,
}

/// One set of segments searched with the same word counts as the other.
struct Part {
    searcher: Searcher,
    /// An entry replaced for this read must not count or take a place in the cut.
    skip: Arc<Vec<u64>>,
}

/// A document an excluded app showed can carry its name in the index. Search
/// those entries in memory with their permitted names. Count and rank the two
/// parts together so even the choice of a spelling sees the same words.
pub struct WordIndexRead {
    disk: Part,
    shared: Option<Part>,
    identifier: Field,
    text: Field,
    prefix: Field,
}

impl WordIndexRead {
    fn new(index: &WordIndex) -> Self {
        Self {
            disk: Part { searcher: index.reader.searcher(), skip: Arc::default() },
            shared: None, identifier: index.identifier, text: index.text, prefix: index.prefix,
        }
    }

    fn replace(&mut self, index: &WordIndex, entries: &[WordIndexEntry], mut texts: &[u8]) -> tantivy::Result<()> {
        let Some(last) = entries.iter().map(|entry| entry.identifier).max() else { return Ok(()) };
        let mut replaced = vec![0; (last / 64) as usize + 1];
        let mut writer = Index::builder().schema(index.index.schema()).tokenizers(index.index.tokenizers().clone())
            .single_segment_index_writer(RamDirectory::create(), WRITER_MEMORY)?;
        for entry in entries {
            let (text, rest) = texts.split_at(entry.length);
            texts = rest;
            replaced[(entry.identifier / 64) as usize] |= 1 << (entry.identifier % 64);
            writer.add_document(index.document(entry.identifier, &String::from_utf8_lossy(text)))?;
        }
        let reader: IndexReader = writer.finalize()?.reader_builder().reload_policy(ReloadPolicy::Manual).try_into()?;
        self.disk.skip = Arc::new(replaced);
        self.shared = Some(Part { searcher: reader.searcher(), skip: Arc::default() });
        Ok(())
    }

    fn parts(&self) -> impl Iterator<Item = &Part> {
        std::iter::once(&self.disk).chain(&self.shared)
    }

    fn segments(&self) -> impl Iterator<Item = (&SegmentReader, &Arc<Vec<u64>>)> {
        self.parts().flat_map(|part| part.searcher.segment_readers().iter().map(move |segment| (segment, &part.skip)))
    }

    fn matching(&self, query: &dyn Query) -> tantivy::Result<Vec<u64>> {
        let mut found = Vec::new();
        for Part { searcher, skip } in self.parts() {
            let columns = searcher.segment_readers().iter().map(|s| s.fast_fields().u64("identifier")).collect::<tantivy::Result<Vec<_>>>()?;
            for address in searcher.search(query, &DocSetCollector)? {
                if let Some(id) = columns[address.segment_ord as usize].first(address.doc_id) {
                    if !holds(skip, id) { found.push(id) }
                }
            }
        }
        Ok(found)
    }

    /// The index term whose document frequency bounds or gives the statistics of `(word, is_prefix)`.
    fn statistics_term(&self, word: &str, is_prefix: bool) -> Term {
        if is_prefix {
            let held = word.char_indices().nth(LONGEST_PREFIX).map(|(end, _)| &word[..end]);
            Term::from_field_text(self.prefix, held.unwrap_or(word))
        } else {
            Term::from_field_text(self.text, word)
        }
    }

    /// A dictionary hit suffices unless deletions or an agent's permissions can
    /// hide every posting. Longer prefixes need the full spelling, not just the
    /// first characters used for scoring.
    fn contains(&self, word: &str, prefix: bool, among: Option<&[u64]>) -> tantivy::Result<bool> {
        let words = query_words(word, prefix);
        'word: for (word, typed) in &words.every {
            let long = *typed && word.chars().nth(LONGEST_PREFIX).is_some();
            let field = if *typed && !long { self.prefix } else { self.text };
            for (segment, skip) in self.segments() {
                let index = segment.inverted_index(field)?;
                let mut identifiers = None;
                let mut present = |info: &tantivy::postings::TermInfo| -> tantivy::Result<bool> {
                    if among.is_none() && skip.is_empty() && info.doc_freq > segment.num_deleted_docs() {
                        return Ok(true);
                    }
                    // All the spellings of a long prefix share this segment's column.
                    if (among.is_some() || !skip.is_empty()) && identifiers.is_none() {
                        identifiers = Some(segment.fast_fields().u64("identifier")?);
                    }
                    let mut postings = index.read_postings_from_terminfo(info, IndexRecordOption::Basic)?;
                    while postings.doc() != TERMINATED {
                        let doc = postings.doc();
                        if !segment.is_deleted(doc) {
                            if let Some(ids) = &identifiers {
                                if ids.first(doc).is_some_and(|id| among.is_none_or(|bits| holds(bits, id)) && !holds(skip, id)) {
                                    return Ok(true);
                                }
                            } else {
                                return Ok(true);
                            }
                        }
                        postings.advance();
                    }
                    Ok(false)
                };
                if long {
                    let mut stream = index.terms().range().ge(word.as_bytes()).into_stream()?;
                    while stream.advance() && stream.key().starts_with(word.as_bytes()) {
                        if present(stream.value())? {
                            continue 'word;
                        }
                    }
                } else if let Some(info) = index.terms().get(word.as_bytes())? {
                    if present(&info)? {
                        continue 'word;
                    }
                }
            }
            return Ok(false);
        }
        Ok(!words.is_empty())
    }

    /// One term for a word of the text, or for a word that is still being typed. A word
    /// being typed requires the prefix (kept to words beginning with all of it when longer
    /// than `LONGEST_PREFIX`) and adds an optional exact-word BM25 clause on `self.text`
    /// with equal `0.5 / 0.5` weights so exact matches outrank prefix-only expansions while
    /// keeping the last word on the same unit BM25 scale as earlier words.
    fn term_query(&self, word: &str, is_prefix: bool) -> Box<dyn Query> {
        let term = self.statistics_term(word, is_prefix);
        let needs_filter = is_prefix && term.value().as_str() != Some(word);
        let raw: Box<dyn Query> = Box::new(TermQuery::new(term, IndexRecordOption::WithFreqs));
        if !is_prefix {
            return raw;
        }
        let scored: Box<dyn Query> = Box::new(BoostQuery::new(raw, 0.5));
        let exact: Box<dyn Query> = Box::new(BoostQuery::new(
            Box::new(TermQuery::new(Term::from_field_text(self.text, word), IndexRecordOption::WithFreqs)),
            0.5,
        ));
        if !needs_filter {
            return Box::new(BooleanQuery::new(vec![(Occur::Must, scored), (Occur::Should, exact)]));
        }
        // Every character but a letter or digit by its code, so that none is read as syntax.
        let mut pattern: String = word
            .chars()
            .map(|character| if character.is_alphanumeric() { character.to_string() } else { format!("\\x{{{:X}}}", character as u32) })
            .collect();
        pattern.push_str(".*");
        // The automaton has a bound on its size, which a long word of characters of four
        // bytes can pass; the word is then its prefix alone.
        let Ok(beginning) = RegexQuery::from_pattern(&pattern, self.text) else {
            return Box::new(BooleanQuery::new(vec![(Occur::Must, scored), (Occur::Should, exact)]));
        };
        Box::new(BooleanQuery::new(vec![
            (Occur::Must, scored),
            (Occur::Must, Box::new(ConstScoreQuery::new(Box::new(beginning), 0.0))),
            (Occur::Should, exact),
        ]))
    }

    /// Rank complete matches first. If there are none, promote entries one
    /// edit short within partial matches. Only an empty disjunction allows
    /// the wider spelling rule.
    /// Among equal scores the entry with the higher numbers in `recency` comes first, which
    /// holds two for each identifier (`SortByRecency`), and then the newer entry (the higher identifier). The
    /// collector orders by all of them, so that the entries kept at the limit are the same
    /// whatever order the segments are read in.
    /// With `among`, a set of identifiers as bits (identifier `i` is bit `i % 64` of word
    /// `i / 64`), only those entries are ranked, and the fallback is taken when none of
    /// them holds every word; the test of a bit costs the same however many entries the
    /// set holds. With `weights`, a set of the same form, a word is weighed by the entries
    /// of that set alone (`StatisticsAmong`), and no entry outside it changes a score.
    /// With a seed limit, also measure how much of the query each partial match
    /// covers and return the best entries for the rarest required word.
    fn search(
        &self, words: &str, prefix: bool, limit: usize, among: Option<Arc<Vec<u64>>>, weights: Option<Arc<Vec<u64>>>,
        recency: Numbers, seed_limit: Option<usize>,
    ) -> tantivy::Result<SearchOutcome> {
        let words = query_words(words, prefix);
        let mut outcome = SearchOutcome { required_term_count: words.every.len(), ..Default::default() };
        if words.is_empty() || limit == 0 {
            return Ok(outcome);
        }
        // With names replaced, only permitted entries can give a word its weight.
        let weights = if self.shared.is_some() { weights.or_else(|| among.clone()) } else { weights };
        let statistics = match weights {
            Some(weights) => {
                let statistics = StatisticsAmong::new(self, weights)?;
                if statistics.entries == 0 {
                    return Ok(outcome);
                }
                Some(statistics)
            }
            None => None,
        };
        let stats = statistics.as_ref().map(|statistics| statistics as &dyn Bm25StatisticsProvider).unwrap_or(&self.disk.searcher);
        let mut possible = true;
        if let Some(size) = seed_limit.filter(|&size| size > 0 && words.every.len() >= 2) {
            match self.rarest_term_with(&words, size, among.clone(), stats, recency)? {
                Some(seeds) => outcome.seeds = seeds,
                // With custom weights, zero frequency says only that the term is absent
                // from the entries used for statistics.
                None => possible = statistics.is_some(),
            }
        }
        let rank = |mut clauses: Vec<(Occur, Box<dyn Query>)>| {
            // The larger forms count in the score but are never required.
            for (word, typed) in &words.other {
                clauses.push((Occur::Should, self.term_query(word, *typed)));
            }
            self.best(&BooleanQuery::new(clauses), limit, among.clone(), stats, recency)
        };
        if possible {
            outcome.entries = rank(self.clauses(&words, Rule::Every))?;
            if !outcome.entries.is_empty() {
                return Ok(outcome);
            }
        }
        // With one word, every and any are the same entries.
        if words.every.len() > 1 {
            let partial = rank(self.clauses(&words, Rule::Any))?;
            if !partial.is_empty() {
                // An ordinary word as common as "the" can put an edited match
                // beyond the cut. Rank the edits over the whole scope as well.
                if let Some(query) = self.one_edit_query(&words)? {
                    outcome.entries = rank(vec![(Occur::Must, Box::new(query))])?;
                }
                outcome.promoted = outcome.entries.len();
                outcome.rule = if outcome.promoted == 0 { Rule::Any } else { Rule::OneEdit };
                let promoted: HashSet<_> = outcome.entries.iter().map(|&(id, _)| id).collect();
                outcome.entries.extend(partial.into_iter().filter(|(id, _)| !promoted.contains(id)).take(limit - outcome.promoted));
                if seed_limit.is_some() {
                    outcome.coverages = self.coverages(&words, &outcome.entries, stats, statistics.is_some())?;
                }
                return Ok(outcome);
            }
        }
        if words.every.iter().any(|(word, _)| is_forgiven(word)) {
            outcome.rule = Rule::Forgiving;
            outcome.entries = rank(self.clauses(&words, Rule::Forgiving))?;
        }
        Ok(outcome)
    }

    /// The share of the required words' inverse document frequency each partial
    /// match covers. Even a word absent from the index counts in the denominator.
    fn coverages(
        &self, words: &QueryWords, fallback: &[(u64, Score)],
        stats: &dyn Bm25StatisticsProvider, weighted: bool,
    ) -> tantivy::Result<Vec<f32>> {
        let total_docs = stats.total_num_docs()? as f64;
        let asked: Vec<Term> = fallback.iter().map(|(identifier, _)| Term::from_field_u64(self.identifier, *identifier)).collect();
        let mut total_idf = 0.0_f64;
        let mut matched_idf: HashMap<u64, f64> = HashMap::new();
        for (word, typed) in &words.every {
            let df = stats.doc_freq(&self.statistics_term(word, *typed))? as f64;
            let idf = if total_docs > 0.0 { (((total_docs - df + 0.5) / (df + 0.5)).max(0.0) + 1.0).ln() } else { 1.0 };
            total_idf += idf;
            if df == 0.0 && !weighted {
                continue;
            }
            let query = BooleanQuery::new(vec![
                (Occur::Must, self.term_query(word, *typed)),
                (Occur::Must, Box::new(TermSetQuery::new(asked.clone()))),
            ]);
            for identifier in self.matching(&query)? {
                *matched_idf.entry(identifier).or_insert(0.0) += idf;
            }
        }
        Ok(fallback.iter().map(|(identifier, _)| {
            if total_idf > 0.0 {
                (matched_idf.get(identifier).copied().unwrap_or(0.0) / total_idf).clamp(0.0, 1.0) as f32
            } else {
                1.0
            }
        }).collect())
    }

    /// For a multi-word query, returns the top `limit` entries matching the required term
    /// with the lowest document frequency, ordered by BM25 and `recency`, or `None` when any
    /// required term has zero document frequency.
    fn rarest_term_with(
        &self, words: &QueryWords, limit: usize, among: Option<Arc<Vec<u64>>>,
        stats: &dyn Bm25StatisticsProvider, recency: Numbers,
    ) -> tantivy::Result<Option<Vec<u64>>> {
        let mut rarest: Option<(&str, bool, u64)> = None;
        for (word, typed) in &words.every {
            let df = stats.doc_freq(&self.statistics_term(word, *typed))?;
            if df == 0 {
                return Ok(None);
            }
            if rarest.is_none_or(|(_, _, best)| df < best) {
                rarest = Some((word.as_str(), *typed, df));
            }
        }
        let Some((word, typed, _)) = rarest else { return Ok(Some(Vec::new())) };
        let query = BooleanQuery::new(vec![(Occur::Must, self.term_query(word, typed))]);
        let found = self.best(&query, limit, among, stats, recency)?;
        Ok(Some(found.into_iter().map(|(identifier, _)| identifier).collect()))
    }

    /// Computes per-required-term BM25 scores and optional-form (`other`) BM25 scores for
    /// each entry in `among`, used to score multi-passage readings by MaxP-per-term.
    fn term_scores(
        &self, words: &str, prefix: bool, among: &[u64], weights: Option<Arc<Vec<u64>>>,
        out_term_scores: &mut [f32], term_capacity: usize, out_other_scores: &mut [f32],
    ) -> tantivy::Result<usize> {
        let words = query_words(words, prefix);
        let term_count = words.every.len();
        if term_count == 0 || among.is_empty() {
            return Ok(0);
        }
        if term_count > term_capacity {
            return Ok(term_count);
        }
        out_term_scores[..among.len() * term_count].fill(0.0);
        out_other_scores[..among.len()].fill(0.0);
        let statistics = match weights {
            Some(weights) => {
                let statistics = StatisticsAmong::new(self, weights)?;
                if statistics.entries == 0 {
                    return Ok(term_count);
                }
                Some(statistics)
            }
            None => None,
        };
        let stats = statistics.as_ref().map(|statistics| statistics as &dyn Bm25StatisticsProvider).unwrap_or(&self.disk.searcher);
        let index_by_id: HashMap<u64, usize> = among.iter().enumerate().map(|(index, &id)| (id, index)).collect();
        let asked: Vec<Term> = among.iter().map(|identifier| Term::from_field_u64(self.identifier, *identifier)).collect();
        for (term_index, (word, typed)) in words.every.iter().enumerate() {
            let query = BooleanQuery::new(vec![
                (Occur::Must, self.term_query(word, *typed)),
                (Occur::Must, Box::new(ConstScoreQuery::new(Box::new(TermSetQuery::new(asked.clone())), 0.0))),
            ]);
            for (identifier, score) in self.best(&query, among.len(), None, stats, Numbers::NONE)? {
                if let Some(&entry_index) = index_by_id.get(&identifier) {
                    let slot = &mut out_term_scores[entry_index * term_count + term_index];
                    if score > *slot {
                        *slot = score;
                    }
                }
            }
        }
        if !words.other.is_empty() {
            let mut clauses: Vec<(Occur, Box<dyn Query>)> = words.other.iter().map(|(word, typed)| (Occur::Should, self.term_query(word, *typed))).collect();
            clauses.push((Occur::Must, Box::new(ConstScoreQuery::new(Box::new(TermSetQuery::new(asked)), 0.0))));
            let query = BooleanQuery::new(clauses);
            for (identifier, score) in self.best(&query, among.len(), None, stats, Numbers::NONE)? {
                if let Some(&entry_index) = index_by_id.get(&identifier) {
                    if score > out_other_scores[entry_index] {
                        out_other_scores[entry_index] = score;
                    }
                }
            }
        }
        Ok(term_count)
    }

    /// Every required word, any of them, or every word with the empty search's allowance.
    fn clauses(&self, words: &QueryWords, rule: Rule) -> Vec<(Occur, Box<dyn Query>)> {
        let occur = if rule == Rule::Any { Occur::Should } else { Occur::Must };
        words.every.iter().map(|(word, typed)| (occur, self.word_query(word, *typed, rule == Rule::Forgiving))).collect()
    }

    /// A word, or with `forgiving` and a word `is_forgiven` takes, the word or any held word
    /// one letter from it: one letter added, left out, changed, or two side by side swapped
    /// (Damerau–Levenshtein distance 1, as Lucene's `FuzzyQuery` and Tantivy's
    /// `FuzzyTermQuery` count it). A word being typed is any held word that begins so.
    fn word_query(&self, word: &str, is_prefix: bool, forgiving: bool) -> Box<dyn Query> {
        let exact = self.term_query(word, is_prefix);
        if !forgiving || !is_forgiven(word) {
            return exact;
        }
        let term = Term::from_field_text(self.text, word);
        let near: Box<dyn Query> =
            if is_prefix { Box::new(FuzzyTermQuery::new_prefix(term, 1, true)) } else { Box::new(FuzzyTermQuery::new(term, 1, true)) };
        Box::new(BooleanQuery::new(vec![(Occur::Should, exact), (Occur::Should, near)]))
    }

    /// The full query and its rarest word use the same statistics, scope and tie breaks.
    fn best(
        &self, query: &BooleanQuery, limit: usize, among: Option<Arc<Vec<u64>>>,
        statistics: &dyn Bm25StatisticsProvider, recency: Numbers,
    ) -> tantivy::Result<Vec<(u64, Score)>> {
        let mut found = Vec::new();
        for Part { searcher, skip } in self.parts() {
            let best = TopDocs::with_limit(limit).order_by((SortBySimilarityScore, SortByRecency { recency }));
            let matches = if among.is_none() && skip.is_empty() {
                searcher.search_with_statistics_provider(query, &best, statistics)?
            } else {
                let (among, skip) = (among.clone(), skip.clone());
                let allowed = move |id: u64| among.as_ref().is_none_or(|bits| holds(bits, id)) && !holds(&skip, id);
                searcher.search_with_statistics_provider(query, &FilterCollector::new("identifier".to_string(), allowed, best), statistics)?
            };
            found.extend(matches.into_iter().map(|(key, _)| key));
        }
        if self.shared.is_some() {
            found.sort_unstable_by(|a, b| b.0.total_cmp(&a.0).then_with(|| b.1.cmp(&a.1)));
            found.truncate(limit);
        }
        Ok(found.into_iter().map(|(score, (_, _, identifier))| (identifier, score)).collect())
    }

    /// Require at least n − 1 ordinary words and an edit of a word that is absent.
    /// Excluding its ordinary spelling matters: a variant of a word already present
    /// cannot supply a different, missing word. This takes a linear number of clauses.
    fn one_edit_query(&self, words: &QueryWords) -> tantivy::Result<Option<BooleanQuery>> {
        if words.every.len() < 2 {
            return Ok(None);
        }
        // A word absent from the entire dictionary must be the one edited. A typed
        // word can still have a longer match, so only rule out finished words here.
        let mut absent = None;
        for (word, typed) in &words.every {
            if !*typed && self.shared.is_none() && self.disk.searcher.doc_freq(&Term::from_field_text(self.text, word))? == 0 {
                if absent.is_some() || !is_forgiven(word) {
                    return Ok(None);
                }
                absent = Some(word);
            }
        }
        let mut edits: Vec<Box<dyn Query>> = Vec::new();
        for (word, typed) in &words.every {
            if !is_forgiven(word) || absent.is_some_and(|missing| missing != word) {
                continue;
            }
            if let Some(near) = self.edited_word(word)? {
                edits.push(Box::new(BooleanQuery::new(vec![
                    (Occur::Must, near), (Occur::MustNot, self.term_query(word, *typed)),
                ])));
            }
        }
        if edits.is_empty() {
            return Ok(None);
        }
        let mut clauses = self.clauses(words, Rule::Any);
        clauses.push((Occur::Must, Box::new(BooleanQuery::union(edits))));
        Ok(Some(BooleanQuery::with_minimum_required_clauses(clauses, words.every.len() - 1)))
    }

    /// Levenshtein distance one on whole terms, even for the last word. Walk the
    /// dictionaries with Tantivy's automaton so numeric terms can be left out and
    /// the best BM25 score of the spellings counts once, as in a dis_max query.
    fn edited_word(&self, word: &str) -> tantivy::Result<Option<Box<dyn Query>>> {
        let automaton = FuzzyTermQuery::new(Term::from_field_text(self.text, word), 1, false).automaton()?;
        let mut terms = BTreeSet::new();
        for (segment, _) in self.segments() {
            let index = segment.inverted_index(self.text)?;
            let mut stream = index.terms().search(&automaton).into_stream()?;
            while stream.advance() {
                let held = std::str::from_utf8(stream.key()).map_err(|e| std::io::Error::new(ErrorKind::InvalidData, e))?;
                if is_alternate(held, word) {
                    terms.insert(Term::from_field_text(self.text, held));
                }
            }
        }
        if terms.is_empty() {
            return Ok(None);
        }
        let queries = terms.into_iter().map(|term| Box::new(TermQuery::new(term, IndexRecordOption::WithFreqs)) as Box<dyn Query>).collect();
        Ok(Some(Box::new(DisjunctionMaxQuery::new(queries))))
    }

    /// Look up the entries without a cut or a score. Only an independent lookup
    /// chooses its own fallback. A ranked search has already made that decision.
    fn holding(&self, word: &str, prefix: bool, among: &[u64], rule: Rule) -> tantivy::Result<Vec<Hit>> {
        let words = query_words(word, prefix);
        if words.is_empty() || among.is_empty() {
            return Ok(Vec::new());
        }
        let matching = |query: BooleanQuery, ids: &[u64]| -> tantivy::Result<Vec<u64>> {
            let asked = ids.iter().map(|id| Term::from_field_u64(self.identifier, *id));
            let query = BooleanQuery::intersection(vec![Box::new(query), Box::new(TermSetQuery::new(asked))]);
            self.matching(&query)
        };
        let ordinary = |rule| {
            let mut clauses = self.clauses(&words, rule);
            if rule == Rule::Any {
                for (term, typed) in &words.other {
                    clauses.push((Occur::Should, self.term_query(term, *typed)));
                }
            }
            matching(BooleanQuery::new(clauses), among)
        };
        if rule != Rule::OneEdit {
            let found = ordinary(rule)?;
            let hits = |ids: Vec<u64>| ids.into_iter().map(|identifier| Hit { identifier, edit: 0 }).collect::<Vec<_>>();
            if rule != Rule::Automatic || !found.is_empty() || !words.every.iter().any(|(term, _)| is_forgiven(term)) {
                return Ok(hits(found));
            }
            if words.every.len() == 1 || ordinary(Rule::Any)?.is_empty() {
                return Ok(hits(ordinary(Rule::Forgiving)?));
            }
        }

        let Some(query) = self.one_edit_query(&words)? else { return Ok(Vec::new()) };
        let found = matching(query, among)?;
        if found.is_empty() {
            return Ok(Vec::new());
        }
        // Only these entries need the missing word identified. It may be the
        // title that supplied the other words, outside the lines to be marked.
        let mut hits = Vec::with_capacity(found.len());
        for (i, (term, typed)) in words.every.iter().enumerate() {
            if !is_forgiven(term) {
                continue;
            }
            let exact = BooleanQuery::intersection(vec![self.term_query(term, *typed)]);
            let held: HashSet<_> = matching(exact, &found)?.into_iter().collect();
            hits.extend(found.iter().filter(|id| !held.contains(*id)).map(|&identifier| Hit { identifier, edit: i + 1 }));
            if hits.len() == found.len() {
                break;
            }
        }
        Ok(hits)
    }
}

/// Whether a set of identifiers as bits holds an identifier.
fn holds(among: &[u64], identifier: u64) -> bool {
    among.get((identifier / 64) as usize).is_some_and(|word| word & (1 << (identifier % 64)) != 0)
}

/// What BM25 weighs words by, worked out of the entries of a set alone: how many they are,
/// how many tokens their fields hold, and how many of them hold a term. An entry outside
/// the set then changes no score. A field's tokens are counted by the length Tantivy stores
/// for each entry, which is exact up to 40 tokens and then the lower edge of a range, as
/// Tantivy counts them itself after a merge of a segment with deleted entries. The count of
/// a term is kept, so that the fallback to any word does not read its entries again.
struct StatisticsAmong {
    among: Arc<Vec<u64>>,
    segments: Vec<(SegmentReader, Column<u64>, Arc<Vec<u64>>)>,
    entries: u64,
    words: Vec<(Field, u64)>,
    counts: Mutex<HashMap<Term, u64>>,
}

impl StatisticsAmong {
    fn new(read: &WordIndexRead, among: Arc<Vec<u64>>) -> tantivy::Result<StatisticsAmong> {
        let fields = [read.text, read.prefix];
        let mut statistics = StatisticsAmong {
            among, segments: Vec::new(), entries: 0, words: fields.iter().map(|field| (*field, 0)).collect(), counts: Mutex::new(HashMap::new()),
        };
        for (segment, skip) in read.segments() {
            let identifiers = segment.fast_fields().u64("identifier")?;
            let lengths = fields.iter().map(|field| segment.get_fieldnorms_reader(*field)).collect::<tantivy::Result<Vec<_>>>()?;
            for entry in 0..segment.max_doc() {
                if !segment.is_deleted(entry) && identifiers.first(entry).is_some_and(|id| holds(&statistics.among, id) && !holds(skip, id)) {
                    statistics.entries += 1;
                    for (words, length) in statistics.words.iter_mut().zip(&lengths) {
                        words.1 += u64::from(length.fieldnorm(entry));
                    }
                }
            }
            statistics.segments.push((segment.clone(), identifiers, skip.clone()));
        }
        Ok(statistics)
    }
}

impl Bm25StatisticsProvider for StatisticsAmong {
    fn total_num_tokens(&self, field: Field) -> tantivy::Result<u64> {
        Ok(self.words.iter().find(|(held, _)| *held == field).map_or(0, |(_, words)| *words))
    }

    fn total_num_docs(&self) -> tantivy::Result<u64> {
        Ok(self.entries)
    }

    fn doc_freq(&self, term: &Term) -> tantivy::Result<u64> {
        if let Some(count) = self.counts.lock().map_err(|_| TantivyError::Poisoned)?.get(term) {
            return Ok(*count);
        }
        let mut count = 0;
        for (segment, identifiers, skip) in &self.segments {
            let Some(mut postings) = segment.inverted_index(term.field())?.read_postings(term, IndexRecordOption::Basic)? else { continue };
            let mut entry = postings.doc();
            while entry != TERMINATED {
                if !segment.is_deleted(entry) && identifiers.first(entry).is_some_and(|id| holds(&self.among, id) && !holds(skip, id)) {
                    count += 1;
                }
                entry = postings.advance();
            }
        }
        self.counts.lock().map_err(|_| TantivyError::Poisoned)?.insert(term.clone(), count);
        Ok(count)
    }
}

/// Orders entries by the two numbers `recency` holds for each, at twice its identifier and
/// the place after, and then by identifier.
struct SortByRecency {
    recency: Numbers,
}

struct SegmentRecency {
    identifiers: Column<u64>,
    recency: Numbers,
}

/// Numbers that the caller of a search holds, read where they are: a library has millions,
/// and a search ends before the call that asked for it returns.
#[derive(Clone, Copy)]
struct Numbers {
    start: *const u64,
    count: usize,
}

// The numbers are only read, while the call that gave them lasts.
unsafe impl Send for Numbers {}
unsafe impl Sync for Numbers {}

impl Numbers {
    const NONE: Numbers = Numbers { start: std::ptr::null(), count: 0 };

    fn get(&self, index: usize) -> u64 {
        if index < self.count {
            // SAFETY: `start` points to `count` numbers for as long as a search runs.
            unsafe { *self.start.add(index) }
        } else {
            0
        }
    }
}

impl SortKeyComputer for SortByRecency {
    type SortKey = (u64, u64, u64);
    type Child = SegmentRecency;
    type Comparator = NaturalComparator;

    fn segment_sort_key_computer(&self, segment: &SegmentReader) -> tantivy::Result<Self::Child> {
        Ok(SegmentRecency { identifiers: segment.fast_fields().u64("identifier")?, recency: self.recency })
    }
}

impl SegmentSortKeyComputer for SegmentRecency {
    type SortKey = (u64, u64, u64);
    type SegmentSortKey = (u64, u64, u64);
    type SegmentComparator = NaturalComparator;

    fn segment_sort_key(&mut self, entry: DocId, _score: Score) -> Self::SegmentSortKey {
        let identifier = self.identifiers.first(entry).unwrap_or(0);
        let index = (identifier as usize).saturating_mul(2);
        (self.recency.get(index), self.recency.get(index.saturating_add(1)), identifier)
    }

    fn convert_segment_sort_key(&self, key: Self::SegmentSortKey) -> Self::SortKey {
        key
    }
}

impl Merge {
    /// Waits for the merge. A commit meanwhile takes a segment away when its last entry is
    /// removed; the engine then refuses the merge of it with others, and nothing is wrong.
    fn end(self) -> MergeEnd {
        match self.result.wait() {
            Ok(_) => MergeEnd::Merged,
            Err(TantivyError::InvalidArgument(_)) => match self.index.searchable_segment_ids() {
                Ok(named) if self.segments.iter().any(|segment| !named.contains(segment)) => MergeEnd::Obsolete,
                _ => MergeEnd::Failed,
            },
            Err(_) => MergeEnd::Failed,
        }
    }
}

/// Whether an error says that the files cannot be read as an index of this design, and not
/// that reading or writing them failed this time.
fn is_damage(error: &TantivyError) -> bool {
    let is_damage = |kind| matches!(kind, ErrorKind::InvalidData | ErrorKind::UnexpectedEof);
    match error {
        TantivyError::DataCorruption(_) | TantivyError::IncompatibleIndex(_) | TantivyError::SchemaError(_) => true,
        TantivyError::OpenReadError(OpenReadError::FileDoesNotExist(_) | OpenReadError::IncompatibleIndex(_)) => true,
        TantivyError::OpenReadError(OpenReadError::IoError { io_error, .. }) => is_damage(io_error.kind()),
        TantivyError::IoError(error) => is_damage(error.kind()),
        _ => false,
    }
}

/// The files of the committed index's segments, with the generation of each one's marks of
/// removed entries. Some need not exist.
fn named_files(index: &Index) -> tantivy::Result<HashSet<PathBuf>> {
    let mut files = index.load_metas()?.list_segment_files();
    files.retain(|file| !file.to_string_lossy().ends_with(".temp"));
    Ok(files)
}

/// The files that the committed index cannot be read without: every part of each segment, and
/// its marks of removed entries when it has any. The engine opens a segment that lacks one of
/// them, and fails when a search reads it.
fn required_files(index: &Index) -> tantivy::Result<Vec<PathBuf>> {
    use SegmentComponent::{Delete, FastFields, FieldNorms, Positions, Postings, Store, Terms};
    let mut files = Vec::new();
    for segment in index.load_metas()?.segments {
        files.extend([Postings, Positions, Terms, Store, FastFields, FieldNorms].map(|part| segment.relative_path(part)));
        if segment.has_deletes() {
            files.push(segment.relative_path(Delete));
        }
    }
    Ok(files)
}

/// Whether a file's name is one the engine gives to a part of a segment, in any letter case:
/// the segment's identifier, then the part, for marks of removed entries with their generation.
fn is_segment_file(name: &str) -> bool {
    let name = name.to_ascii_lowercase();
    let Some((segment, part)) = name.split_once('.') else { return false };
    let is_marks = |generation: &str| !generation.is_empty() && generation.bytes().all(|byte| byte.is_ascii_digit());
    segment.len() == 32
        && SegmentId::from_uuid_string(segment).is_ok()
        && (["idx", "pos", "term", "store", "store.temp", "fast", "fieldnorm"].contains(&part)
            || part.strip_suffix(".del").is_some_and(is_marks))
}

/// The generations of the files of marks in a folder.
fn marks_generations(directory: &Path) -> HashSet<u64> {
    let files = std::fs::read_dir(directory).into_iter().flatten().flatten();
    files
        .filter_map(|file| {
            let name = file.file_name().to_string_lossy().to_ascii_lowercase();
            name.strip_suffix(".del")?.split_once('.')?.1.parse().ok()
        })
        .collect()
}

/// What a file is on its volume, whatever letter case its name is asked for in. `None` when
/// there is no such file.
fn identity(file: &Path) -> std::io::Result<Option<(u64, u64)>> {
    match std::fs::symlink_metadata(file) {
        Ok(found) => Ok(Some((found.dev(), found.ino()))),
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

/// Removes every file of a segment that the committed index does not name. The engine does
/// this only for the files on a list of its own, which a stopped process or a folder put
/// back from a copy can leave without them. The volume says which files are the named ones: on
/// most volumes a name in other letters is the same file. Returns whether all of them are gone.
fn remove_unnamed_files(index: &Index, directory: &Path) -> tantivy::Result<bool> {
    let mut named = HashSet::new();
    for file in named_files(index)? {
        named.extend(identity(&directory.join(file))?);
    }
    let Ok(files) = std::fs::read_dir(directory) else { return Ok(false) };
    let mut are_gone = true;
    for file in files {
        let Ok(file) = file else {
            are_gone = false;
            continue;
        };
        if !is_segment_file(&file.file_name().to_string_lossy()) {
            continue;
        }
        let path = file.path();
        let removal = match identity(&path) {
            Ok(Some(found)) if !named.contains(&found) => std::fs::remove_file(&path),
            found => found.map(|_| ()),
        };
        are_gone &= removal.is_ok() || identity(&path).is_ok_and(|found| found.is_none());
    }
    Ok(are_gone)
}

/// Whether the dictionary of terms of any segment's file in a folder holds a term, also of
/// segments that the index does not name. The dictionaries are read, because a search does
/// not tell: it leaves out the entries removed, and the files are coded.
fn files_hold(directory: &Path, term: &str) -> tantivy::Result<bool> {
    let files = MmapDirectory::open(directory)?;
    let index = Index::open(files)?;
    let schema = index.schema();
    let fields = [schema.get_field("text")?, schema.get_field("prefix")?];
    for file in std::fs::read_dir(directory)? {
        let name = PathBuf::from(file?.file_name());
        if name.extension().is_none_or(|extension| !extension.eq_ignore_ascii_case("term")) {
            continue;
        }
        let dictionaries = CompositeFile::open(&index.directory().open_read(&name)?)?;
        for field in fields {
            let Some(dictionary) = dictionaries.open_read(field) else { continue };
            if TermDictionary::open(dictionary)?.get(term)?.is_some() {
                return Ok(true);
            }
        }
    }
    Ok(false)
}

/// Which lines hold the words. Only the missing word may mark a line by an edit.
/// A frame gets that word from its entry, including words outside the picture.
/// An excerpt on its own has only the text here to decide by.
fn lines_holding(words: &str, prefix: bool, text: &str, rule: Rule, edit: usize) -> Vec<u32> {
    let words = query_words(words, prefix);
    let mut analyzer = word_analyzer();
    let ordinary = |held: &str, (word, typed): &(String, bool)| if *typed { held.starts_with(word.as_str()) } else { held == word.as_str() };
    let mut edited = None;
    let mut forgiving = matches!(rule, Rule::Automatic | Rule::Forgiving);
    if rule == Rule::OneEdit && edit > 0 {
        edited = words.every.iter().nth(edit - 1);
    }
    if rule == Rule::Automatic && words.every.len() > 1 {
        let mut missing: Vec<_> = words.every.iter().collect();
        let mut stream = analyzer.token_stream(text);
        while let Some(token) = stream.next() {
            missing.retain(|word| !ordinary(&token.text, word));
            if missing.is_empty() {
                break;
            }
        }
        forgiving = missing.len() == words.every.len();
        if missing.len() == 1 && is_forgiven(&missing[0].0) {
            edited = Some(missing[0]);
        }
    }
    let mut found = Vec::new();
    let mut near = Vec::new();
    for (number, line) in text.split('\n').enumerate() {
        let mut stream = analyzer.token_stream(line);
        let mut is_near = false;
        while let Some(token) = stream.next() {
            if words.all().any(|word| ordinary(&token.text, word))
                || edited.is_some_and(|(word, _)| is_alternate(&token.text, word) && is_one_letter_from(&token.text, word, false, false))
            {
                found.push(number as u32);
                break;
            }
            if forgiving && found.is_empty() && !is_near {
                is_near = words.every.iter().any(|(word, typed)| is_forgiven(word) && is_one_letter_from(&token.text, word, *typed, true));
            }
        }
        if is_near && found.last() != Some(&(number as u32)) {
            near.push(number as u32);
        }
    }
    // The wider rule, including swaps and edited prefixes, is for an empty search only.
    if found.is_empty() { near } else { found }
}

/// Whether a word may differ by a letter: a word of three letters or
/// more, with no digit, which a number or a code would not be, and not of Chinese, Japanese
/// or Korean, whose one character changed is another word.
fn is_forgiven(word: &str) -> bool {
    word.chars().count() >= 3 && !word.chars().any(|c| c.is_numeric() || is_east_asian(c))
}

/// A candidate for the missing word must itself be free of numbers. Its length
/// can be two when the query has three letters and one was left out.
fn is_alternate(held: &str, word: &str) -> bool {
    held != word && !held.chars().any(char::is_numeric)
}

/// Whether `held` is one letter from `word` as `word_query` counts it, or with `typed`,
/// begins with something one letter from it.
fn is_one_letter_from(held: &str, word: &str, typed: bool, swaps: bool) -> bool {
    let held: Vec<char> = held.chars().collect();
    let word: Vec<char> = word.chars().collect();
    if typed {
        let lengths = word.len().saturating_sub(1)..=word.len() + 1;
        return lengths.into_iter().any(|length| length <= held.len() && distance_at_most_one(&held[..length], &word, swaps));
    }
    distance_at_most_one(&held, &word, swaps)
}

fn distance_at_most_one(a: &[char], b: &[char], swaps: bool) -> bool {
    if a == b {
        return true;
    }
    let (short, long) = if a.len() <= b.len() { (a, b) } else { (b, a) };
    if long.len() - short.len() > 1 {
        return false;
    }
    let start = a.iter().zip(b).take_while(|(x, y)| x == y).count();
    if short.len() == long.len() {
        // One changed, or two side by side swapped.
        a[start + 1..] == b[start + 1..]
            || (swaps && start + 1 < a.len() && a[start] == b[start + 1] && a[start + 1] == b[start] && a[start + 2..] == b[start + 2..])
    } else {
        short[start..] == long[start + 1..]
    }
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

fn applications(bytes: &[u8]) -> impl Iterator<Item = &[u8]> {
    bytes.split(|&byte| byte == 0).filter(|app| !app.is_empty())
}

/// Copies identifiers out and returns their number, or only the number when they do not fit.
unsafe fn give(found: &[u64], identifiers: *mut u64, capacity: usize) -> i64 {
    if found.len() <= capacity {
        std::ptr::copy_nonoverlapping(found.as_ptr(), identifiers, found.len());
    }
    found.len() as i64
}

/// # Safety
/// `directory` is a C string; `opening` points to a place for the outcome.
#[no_mangle]
pub unsafe extern "C" fn word_index_open(directory: *const c_char, opening: *mut Opening) -> *mut WordIndex {
    let directory = CStr::from_ptr(directory).to_string_lossy().into_owned();
    *opening = match catch_unwind(AssertUnwindSafe(|| WordIndex::open(Path::new(&directory)))) {
        Ok(Ok(index)) => {
            *opening = if index.holds_unnamed_files { Opening::DoneWithFilesLeft } else { Opening::Done };
            return Box::into_raw(Box::new(index));
        }
        Ok(Err(TantivyError::LockFailure(LockError::LockBusy, _))) => Opening::InUse,
        Ok(Err(error)) if !is_damage(&error) => Opening::Failed,
        // A fault while files are read comes of what is in them.
        _ => Opening::Unreadable,
    };
    std::ptr::null_mut()
}

/// # Safety
/// `index` came from `word_index_open` and is not used again.
#[no_mangle]
pub unsafe extern "C" fn word_index_close(index: *mut WordIndex) {
    let index = Box::from_raw(index);
    let _ = catch_unwind(AssertUnwindSafe(move || drop(index)));
}

/// # Safety
/// `index` is open, `bytes` points to `length` bytes and `apps` to `app_length` bytes.
#[no_mangle]
pub unsafe extern "C" fn word_index_add(
    index: *mut WordIndex, identifier: u64, bytes: *const u8, length: usize, apps: *const u8, app_length: usize,
) -> i32 {
    let index = &*index;
    let entry = text(bytes, length);
    guarded(-1, || {
        let mut document = index.document(identifier, &entry);
        for app in applications(std::slice::from_raw_parts(apps, app_length)) {
            document.add_bytes(index.application, app);
        }
        index.writer().add_document(document)?;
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
        // One deletion for many entries: the engine keeps a table for ranking with each one it
        // queues, 1 KB, and keeps the queue after the commit.
        let writer = index.writer();
        for identifiers in identifiers.chunks(REMOVAL_BATCH) {
            let removed = identifiers.iter().map(|identifier| Term::from_field_u64(index.identifier, *identifier));
            writer.delete_query(Box::new(TermSetQuery::new(removed)))?;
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
pub unsafe extern "C" fn word_index_set_mark(index: *mut WordIndex, mark: i64) {
    let index = &*index;
    *index.mark.lock().unwrap_or_else(|poisoned| poisoned.into_inner()) = mark;
}

/// # Safety
/// `index` is open.
#[no_mangle]
pub unsafe extern "C" fn word_index_mark(index: *mut WordIndex) -> i64 {
    let index = &*index;
    *index.mark.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// # Safety
/// `index` is open; `merge` points to a place for a pointer.
#[no_mangle]
pub unsafe extern "C" fn word_index_next_merge(index: *mut WordIndex, rewrites: Rewrites, merge: *mut *mut Merge) -> i32 {
    let index = &*index;
    *merge = std::ptr::null_mut();
    guarded(-1, || {
        if let Some(next) = index.next_merge(rewrites)? {
            *merge = Box::into_raw(Box::new(next));
        }
        Ok(0)
    })
}

/// # Safety
/// `merge` came from `word_index_next_merge` and is not used again.
#[no_mangle]
pub unsafe extern "C" fn word_index_finish_merge(merge: *mut Merge) -> MergeEnd {
    let merge = Box::from_raw(merge);
    guarded(MergeEnd::Failed, || Ok(merge.end()))
}

/// Holds each merge as it begins to write, or lets it go on. A held merge is surely under way
/// while the caller does other work.
/// # Safety
/// `index` is open.
#[no_mangle]
pub unsafe extern "C" fn word_index_hold_merges(index: *mut WordIndex, holds: bool) {
    let index = &*index;
    let _ = catch_unwind(AssertUnwindSafe(|| index.hold.set(holds)));
}

/// Waits until a merge is held, at most `seconds`; says whether one is.
/// # Safety
/// `index` is open.
#[no_mangle]
pub unsafe extern "C" fn word_index_wait_for_held_merge(index: *mut WordIndex, seconds: f64) -> bool {
    let index = &*index;
    guarded(false, || Ok(index.hold.wait_until_held(Duration::from_secs_f64(seconds))))
}

/// # Safety
/// `index` is open.
#[no_mangle]
pub unsafe extern "C" fn word_index_is_damaged(index: *mut WordIndex) -> bool {
    let index = &*index;
    guarded(true, || Ok(index.is_damaged()))
}

/// # Safety
/// `index` is open, and nothing else uses it now.
#[no_mangle]
pub unsafe extern "C" fn word_index_remove_replaced_files(index: *mut WordIndex) -> i32 {
    let index = &*index;
    guarded(-1, || index.remove_replaced_files().map(|are_gone| if are_gone { 0 } else { 1 }))
}

/// # Safety
/// `directory` is a C string; `term` points to `length` bytes.
#[no_mangle]
pub unsafe extern "C" fn word_index_files_hold(directory: *const c_char, term: *const u8, length: usize) -> i32 {
    let directory = CStr::from_ptr(directory).to_string_lossy().into_owned();
    let term = text(term, length);
    guarded(-1, || files_hold(Path::new(&directory), &term).map(i32::from))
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

/// An app's last window can go while the entry and its indexed words stay.
/// Ask the index itself which entries got a name from any of these apps.
/// # Safety
/// `index` is open, `apps` points to `length` bytes and both sets have `count` words.
#[no_mangle]
pub unsafe extern "C" fn word_index_shared(
    index: *mut WordIndex, apps: *const u8, length: usize, among: *const u64, shared: *mut u64, count: usize,
) -> i64 {
    let index = &*index;
    guarded(-1, || {
        let among = std::slice::from_raw_parts(among, count);
        let shared = std::slice::from_raw_parts_mut(shared, count);
        shared.fill(0);
        let searcher = index.reader.searcher();
        let terms: Vec<_> = applications(std::slice::from_raw_parts(apps, length)).map(|app| Term::from_field_bytes(index.application, app)).collect();
        for segment in searcher.segment_readers() {
            let names = segment.inverted_index(index.application)?;
            let ids = segment.fast_fields().u64("identifier")?;
            for term in &terms {
                let Some(mut postings) = names.read_postings(term, IndexRecordOption::Basic)? else { continue };
                while postings.doc() != TERMINATED {
                    let doc = postings.doc();
                    if !segment.is_deleted(doc) {
                        if let Some(id) = ids.first(doc).filter(|&id| holds(among, id)) {
                            shared[(id / 64) as usize] |= 1 << (id % 64);
                        }
                    }
                    postings.advance();
                }
            }
        }
        Ok(searcher.generation().generation_id() as i64)
    })
}

/// # Safety
/// `index` is open.
#[no_mangle]
pub unsafe extern "C" fn word_index_generation(index: *mut WordIndex) -> i64 {
    guarded(-1, || Ok((&*index).reader.searcher().generation().generation_id() as i64))
}

/// # Safety
/// `index` is open, `entries` points to `count` entries and `texts` to `length` bytes.
#[no_mangle]
pub unsafe extern "C" fn word_index_read(
    index: *mut WordIndex, entries: *const WordIndexEntry, count: usize, texts: *const u8, length: usize,
) -> *mut WordIndexRead {
    guarded(std::ptr::null_mut(), || {
        let mut read = WordIndexRead::new(&*index);
        read.replace(&*index, std::slice::from_raw_parts(entries, count), std::slice::from_raw_parts(texts, length))?;
        Ok(Box::into_raw(Box::new(read)))
    })
}

/// # Safety
/// `read` was returned by `word_index_read` and is no longer in use.
#[no_mangle]
pub unsafe extern "C" fn word_index_end_read(read: *mut WordIndexRead) {
    guarded((), || { drop(Box::from_raw(read)); Ok(()) })
}

/// # Safety
/// `index` is open, `word` points to `length` bytes, and `among` is null or points
/// to `among_count` words for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn word_index_contains(
    index: *mut WordIndexRead, word: *const u8, length: usize, prefix: bool, among: *const u64, among_count: usize,
) -> i32 {
    let index = &*index;
    let word = text(word, length);
    let among = (!among.is_null()).then(|| std::slice::from_raw_parts(among, among_count));
    guarded(-1, || Ok(i32::from(index.contains(&word, prefix, among)?)))
}

/// # Safety
/// `index` is open; `words` points to `length` bytes; `among` is null or points to
/// `among_count` words, and `weights` to `weights_count`; `recency` is null or points to `recency_count` numbers;
/// `identifiers` has room for `capacity` identifiers.
#[no_mangle]
pub unsafe extern "C" fn word_index_search(
    index: *mut WordIndexRead, words: *const u8, length: usize, prefix: bool, among: *const u64, among_count: usize,
    weights: *const u64, weights_count: usize, recency: *const u64, recency_count: usize, identifiers: *mut u64, capacity: usize,
) -> i64 {
    let index = &*index;
    let words = text(words, length);
    // Copied once, so the engine's threads own what they read.
    let among = (!among.is_null()).then(|| Arc::new(std::slice::from_raw_parts(among, among_count).to_vec()));
    let weights = (!weights.is_null()).then(|| Arc::new(std::slice::from_raw_parts(weights, weights_count).to_vec()));
    // Read in place: the search ends before this call returns.
    let recency = if recency.is_null() { Numbers::NONE } else { Numbers { start: recency, count: recency_count } };
    guarded(-1, || {
        let outcome = index.search(&words, prefix, capacity, among, weights, recency, None)?;
        let entries: Vec<u64> = outcome.entries.into_iter().map(|(identifier, _)| identifier).collect();
        Ok(give(&entries, identifiers, capacity))
    })
}

/// # Safety
/// `index` is open; `words` points to `length` bytes; `among` is null or points to
/// `among_count` words, and `weights` to `weights_count`; `recency` is null or points to
/// `recency_count` numbers; `identifiers`, `scores` and `coverages` each have room for
/// `capacity` items; `rule`, `promoted` and `required_term_count` point to writable locations;
/// when `seeds` is not null, it has room for `seed_capacity` items and `seed_count` points
/// to a writable location.
#[no_mangle]
pub unsafe extern "C" fn word_index_search_scored(
    index: *mut WordIndexRead, words: *const u8, length: usize, prefix: bool, among: *const u64, among_count: usize,
    weights: *const u64, weights_count: usize, recency: *const u64, recency_count: usize,
    identifiers: *mut u64, scores: *mut f32, coverages: *mut f32,
    rule: *mut Rule, promoted: *mut usize, required_term_count: *mut i64, capacity: usize,
    seeds: *mut u64, seed_capacity: usize, seed_count: *mut i64,
) -> i64 {
    let index = &*index;
    let words = text(words, length);
    let among = (!among.is_null()).then(|| Arc::new(std::slice::from_raw_parts(among, among_count).to_vec()));
    let weights = (!weights.is_null()).then(|| Arc::new(std::slice::from_raw_parts(weights, weights_count).to_vec()));
    let recency = if recency.is_null() { Numbers::NONE } else { Numbers { start: recency, count: recency_count } };
    let effective_seed_capacity = if seeds.is_null() || seed_count.is_null() { 0 } else { seed_capacity };
    *rule = Rule::Every;
    *promoted = 0;
    *required_term_count = 0;
    if !seed_count.is_null() {
        *seed_count = 0;
    }
    guarded(-1, || {
        let outcome = index.search(&words, prefix, capacity, among, weights, recency, Some(effective_seed_capacity))?;
        *rule = outcome.rule;
        *promoted = outcome.promoted;
        *required_term_count = outcome.required_term_count as i64;
        if !outcome.seeds.is_empty() {
            *seed_count = give(&outcome.seeds, seeds, effective_seed_capacity);
        }
        for (slot, &(identifier, score)) in outcome.entries.iter().enumerate() {
            *identifiers.add(slot) = identifier;
            *scores.add(slot) = score;
            *coverages.add(slot) = outcome.coverages.get(slot).copied().unwrap_or(1.0);
        }
        Ok(outcome.entries.len() as i64)
    })
}

/// # Safety
/// `index` is open; `words` points to `length` bytes; `among` points to `among_count`
/// identifiers; `weights` is null or points to `weights_count` words; `term_scores` has
/// room for `among_count * term_capacity` floats and `other_scores` for `among_count` floats.
#[no_mangle]
pub unsafe extern "C" fn word_index_term_scores(
    index: *mut WordIndexRead, words: *const u8, length: usize, prefix: bool, among: *const u64, among_count: usize,
    weights: *const u64, weights_count: usize, term_scores: *mut f32, term_capacity: usize, other_scores: *mut f32,
) -> i64 {
    if among_count == 0 || term_capacity == 0 {
        return 0;
    }
    let index = &*index;
    let words = text(words, length);
    let among = std::slice::from_raw_parts(among, among_count);
    let weights = (!weights.is_null()).then(|| Arc::new(std::slice::from_raw_parts(weights, weights_count).to_vec()));
    let out_terms = std::slice::from_raw_parts_mut(term_scores, among_count * term_capacity);
    let out_other = std::slice::from_raw_parts_mut(other_scores, among_count);
    guarded(-1, || Ok(index.term_scores(&words, prefix, among, weights, out_terms, term_capacity, out_other)? as i64))
}

/// # Safety
/// `index` is open; `word` points to `length` bytes; `among` and `found` have room for `count` identifiers and hits respectively.
#[no_mangle]
pub unsafe extern "C" fn word_index_holding(
    index: *mut WordIndexRead, word: *const u8, length: usize, prefix: bool, among: *const u64, count: usize, rule: Rule, found: *mut Hit,
) -> i64 {
    let index = &*index;
    let word = text(word, length);
    let among = std::slice::from_raw_parts(among, count);
    guarded(-1, || {
        let hits = index.holding(&word, prefix, among, rule)?;
        if hits.len() > count {
            return Ok(-1);
        }
        std::ptr::copy_nonoverlapping(hits.as_ptr(), found, hits.len());
        Ok(hits.len() as i64)
    })
}

/// The words of a text as the index splits them, in lower case and folded to ASCII as its
/// prefixes are, each once, in the order they first come, each as a hash of its UTF-8 bytes.
fn distinct_words(text: &str) -> Vec<u64> {
    // FNV-1a: the same word gives the same number in every call and every process.
    let fnv = |bytes: &mut dyn Iterator<Item = u8>| bytes.fold(0xcbf2_9ce4_8422_2325_u64, |hash, byte| (hash ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3));
    let text = &*searchable(text);
    // A word in ASCII is lowered here as `LowerCaser` lowers it, and has nothing to fold; any
    // other goes through the filters themselves.
    let mut folding: Option<TextAnalyzer> = None;
    // The numbers are hashes already: a set of them needs no other hash.
    let mut seen: HashSet<u64, std::hash::BuildHasherDefault<Unhashed>> = HashSet::default();
    let mut words = Vec::new();
    split(text, &mut |start, end| {
        let word = &text[start..end];
        let hash = if word.is_ascii() {
            fnv(&mut word.bytes().map(|byte| byte.to_ascii_lowercase()))
        } else {
            let folding = folding.get_or_insert_with(|| TextAnalyzer::builder(RawTokenizer::default()).filter(LowerCaser).filter(AsciiFoldingFilter).build());
            let mut stream = folding.token_stream(word);
            let mut hash = None;
            while let Some(token) = stream.next() {
                hash = Some(fnv(&mut token.text.bytes()));
            }
            let Some(hash) = hash else { return };
            hash
        };
        if seen.insert(hash) {
            words.push(hash);
        }
    });
    words
}

/// Hashes a number that is a hash already: as itself.
#[derive(Default)]
struct Unhashed(u64);

impl std::hash::Hasher for Unhashed {
    fn finish(&self) -> u64 {
        self.0
    }

    fn write(&mut self, bytes: &[u8]) {
        for byte in bytes {
            self.0 = (self.0 << 8) | u64::from(*byte);
        }
    }

    fn write_u64(&mut self, value: u64) {
        self.0 = value;
    }
}

/// # Safety
/// `text` points to `text_length` bytes and `words` has room for `capacity` numbers.
#[no_mangle]
pub unsafe extern "C" fn word_index_words(text: *const u8, text_length: usize, words: *mut u64, capacity: usize) -> i64 {
    let text = self::text(text, text_length);
    guarded(-1, || {
        let found = distinct_words(&text);
        if found.len() <= capacity {
            std::ptr::copy_nonoverlapping(found.as_ptr(), words, found.len());
        }
        Ok(found.len() as i64)
    })
}

/// # Safety
/// `words` points to `words_length` bytes and `text` to `text_length` bytes; `lines` has room for `capacity` numbers.
#[no_mangle]
pub unsafe extern "C" fn word_index_lines(
    words: *const u8, words_length: usize, prefix: bool, bytes: *const u8, text_length: usize, rule: Rule, edit: usize, lines: *mut u32, capacity: usize,
) -> i64 {
    let words = text(words, words_length);
    let lines_text = text(bytes, text_length);
    guarded(-1, || {
        let found = lines_holding(&words, prefix, &lines_text, rule, edit);
        if found.len() <= capacity {
            std::ptr::copy_nonoverlapping(found.as_ptr(), lines, found.len());
        }
        Ok(found.len() as i64)
    })
}
