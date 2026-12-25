// The C interface of the word index: an index of the words of the entries that search
// ranks, kept in a folder, that gives the entries that best match a query's words (BM25).
//
// Every function may be called from any thread. A function that returns a count returns
// a negative number when it fails.
#ifndef WORD_INDEX_H
#define WORD_INDEX_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct WordIndex WordIndex;
typedef struct WordIndexMerge WordIndexMerge;

// How opening an index ended.
typedef enum __attribute__((enum_extensibility(closed))) : int32_t {
    WordIndexOpeningDone = 0,
    // Another process has the index open for writing.
    WordIndexOpeningInUse = 1,
    // The folder is damaged, or of another design: the caller removes it.
    WordIndexOpeningUnreadable = 2,
    // Opening failed for another reason, as on a full disk. The folder is to be kept.
    WordIndexOpeningFailed = 3,
    // The index is open, and a file that it does not name could not be removed.
    WordIndexOpeningDoneWithFilesLeft = 4,
} WordIndexOpening;

// Which segments that hold removed entries are written again without them.
typedef enum __attribute__((enum_extensibility(closed))) : int32_t {
    WordIndexRewritesNone = 0,
    // Those whose files are at least seven days old.
    WordIndexRewritesOld = 1,
    WordIndexRewritesAll = 2,
} WordIndexRewrites;

// How a merge ended.
typedef enum __attribute__((enum_extensibility(closed))) : int32_t {
    WordIndexMergeEndMerged = 0,
    // A commit meanwhile took one of the segments away, as when its last entry was removed.
    // The index is as it was; the next merge is asked for again.
    WordIndexMergeEndObsolete = 1,
    WordIndexMergeEndFailed = 2,
} WordIndexMergeEnd;

// Opens the index in a folder, making it when the folder holds none, and removes the
// files of segments in it that the index does not name. Returns NULL, with the reason in
// `opening`, when that cannot be done.
WordIndex *_Nullable word_index_open(const char *_Nonnull directory, WordIndexOpening *_Nonnull opening);
// Closes the index. Changes that were not committed are lost. No merge may be under way:
// it would go on to write in the folder.
void word_index_close(WordIndex *_Nonnull index);

// Queues an entry to be added. The text is UTF-8. The bundle identifiers of the
// apps that gave it their names are in UTF-8, separated by zero bytes.
int32_t word_index_add(WordIndex *_Nonnull index, uint64_t identifier, const uint8_t *_Nonnull text, size_t length,
    const uint8_t *_Nonnull apps, size_t app_length);
// Queues entries to be removed.
int32_t word_index_remove(WordIndex *_Nonnull index, const uint64_t *_Nonnull identifiers, size_t count);
// Makes what was queued durable and visible to searches, with the mark last set.
int32_t word_index_commit(WordIndex *_Nonnull index);
// Sets a number that the caller keeps with the entries: the next commit writes it with
// them, and opening the index reads the last one committed. -1 is none.
void word_index_set_mark(WordIndex *_Nonnull index, int64_t mark);
// The mark last set, or read as the index was opened; -1 when there is none.
int64_t word_index_mark(WordIndex *_Nonnull index);

// Starts the next merge of the index's segments and gives it in `merge`, or NULL there when
// the index needs none. No merge starts by itself, and one is finished before the next is
// asked for. The segments that `rewrites` names are written again first: the words of a removed
// entry stay in the files until then.
int32_t word_index_next_merge(WordIndex *_Nonnull index, WordIndexRewrites rewrites, WordIndexMerge *_Nullable *_Nonnull merge);
// Waits until a merge has ended, on any thread and while the index is used, and releases it.
WordIndexMergeEnd word_index_finish_merge(WordIndexMerge *_Nonnull merge);
// Makes what was queued durable and removes every file of a segment that the index does not
// name then, such as those that merges replaced. No merge may be under way, and no other
// call may use the index meanwhile. Returns 1 when that is done and a file could not be
// removed, which says nothing against the index.
int32_t word_index_remove_replaced_files(WordIndex *_Nonnull index);
// Holds each merge as it begins to write, or lets it go on: a held merge is surely under way
// while the caller does other work.
void word_index_hold_merges(WordIndex *_Nonnull index, bool holds);
// Waits until a merge is held, at most `seconds`; returns whether one is.
bool word_index_wait_for_held_merge(WordIndex *_Nonnull index, double seconds);
// After a failure: whether the index's files are damaged, so that the index has to be made
// again. Reads all of them.
bool word_index_is_damaged(WordIndex *_Nonnull index);

// Whether any file in an index's folder holds a term (lower case, without accents), also
// for entries that were removed: 1 or 0. For checks; a search does not tell.
int32_t word_index_files_hold(const char *_Nonnull directory, const uint8_t *_Nonnull term, size_t length);

// How many entries the index holds, as of the last commit.
int64_t word_index_count(WordIndex *_Nonnull index);
// Writes the identifiers of the entries in the index, in no order, as of the last
// commit. Returns how many there are; when that is more than `capacity`, none is written.
int64_t word_index_identifiers(WordIndex *_Nonnull index, uint64_t *_Nonnull identifiers, size_t capacity);

// Of the entries in `among`, which took a name from one of `apps` (as above).
// Both sets are bits, as in word_index_search. Returns the generation read.
int64_t word_index_shared(WordIndex *_Nonnull index, const uint8_t *_Nonnull apps, size_t length,
    const uint64_t *_Nonnull among, uint64_t *_Nonnull shared, size_t count);
int64_t word_index_generation(WordIndex *_Nonnull index);

// A read can replace entries for its duration. The texts follow one another in
// UTF-8, in the order of the entries. End the read before closing the index.
typedef struct WordIndexRead WordIndexRead;
typedef struct {
    uint64_t identifier;
    size_t length;
} WordIndexEntry;

WordIndexRead *_Nullable word_index_read(
    WordIndex *_Nonnull index, const WordIndexEntry *_Nonnull entries, size_t count, const uint8_t *_Nonnull texts, size_t length);
void word_index_end_read(WordIndexRead *_Nonnull read);

// Whether each required part of a UTF-8 word occurs in a live entry. With
// `prefix`, the final part may begin a longer word. No scoring or spelling
// alternatives. `among` is the optional bit set described below. Returns 1 or 0,
// or -1 on error.
int32_t word_index_contains(
    WordIndexRead *_Nonnull index, const uint8_t *_Nonnull word, size_t length, bool prefix,
    const uint64_t *_Nullable among, size_t among_count);

// The rule chosen within the scope of a search, also used to check the frames it shows.
typedef enum __attribute__((enum_extensibility(closed))) : int32_t {
    WordIndexRuleEvery = 0,
    WordIndexRuleAny = 1,
    WordIndexRuleOneEdit = 2,
    WordIndexRuleForgiving = 3,
    // A separate lookup without a ranked search.
    WordIndexRuleAutomatic = 4,
} WordIndexRule;

typedef struct {
    uint64_t identifier;
    // The word that needed an edit, or zero. Pass it back to word_index_lines.
    size_t edit;
} WordIndexHit;

// Writes at most `capacity` entries. Every ordinary word first.
// If none holds them all, entries one edit short first, then the other partial
// matches. If no ordinary word matches, allow one mistake in each eligible word.
// Each group comes by BM25, then the higher identifier first. `words` is UTF-8
// text, split into tokens. With `prefix`, the last word stands for every
// word that begins with it. When `among` is not null, only the entries it holds are
// ranked, and the entries that hold any word are given when none of these holds every
// word: it is `among_count` words of 64 bits, and identifier `i` is bit `i % 64` of word
// `i / 64`. When `weights` is not null, a set of the same form of `weights_count` words, a
// word is weighed by the entries of that set alone, their lengths as the index stores them
// (exact up to 40 tokens in a field), and no other entry changes a score. For a read with
// replacements and no `weights`, `among` supplies the entries for those counts.
// When `recency` is not null, entries of equal scores come by the two numbers it
// holds at twice their identifier and after, the higher first, before they come by the identifier.
int64_t word_index_search(
    WordIndexRead *_Nonnull index, const uint8_t *_Nonnull words, size_t length, bool prefix,
    const uint64_t *_Nullable among, size_t among_count, const uint64_t *_Nullable weights, size_t weights_count,
    const uint64_t *_Nullable recency, size_t recency_count, uint64_t *_Nonnull identifiers, size_t capacity);
// Like `word_index_search`, also writing each entry's BM25 score in `scores`, its
// matched-IDF coverage in `coverages` (1 when every required word matched), the chosen rule,
// how many entries lead by one edit in `promoted`, how many required words the query parsed into in
// `required_term_count`, and, when `seeds` is not null and there are at least two required
// words, up to `seed_capacity` entries matching the rarest required word (with their count
// in `seed_count`).
int64_t word_index_search_scored(
    WordIndexRead *_Nonnull index, const uint8_t *_Nonnull words, size_t length, bool prefix,
    const uint64_t *_Nullable among, size_t among_count, const uint64_t *_Nullable weights, size_t weights_count,
    const uint64_t *_Nullable recency, size_t recency_count,
    uint64_t *_Nonnull identifiers, float *_Nonnull scores, float *_Nonnull coverages,
    WordIndexRule *_Nonnull rule, size_t *_Nonnull promoted, int64_t *_Nonnull required_term_count, size_t capacity,
    uint64_t *_Nullable seeds, size_t seed_capacity, int64_t *_Nullable seed_count);
// Scores each entry in `among` against every required word of `words`, writing row-major
// BM25 scores into `term_scores` (`among_count * term_count`) and optional-form scores
// into `other_scores` (`among_count`). Returns the number of required words; writes
// nothing when that exceeds `term_capacity`.
int64_t word_index_term_scores(
    WordIndexRead *_Nonnull index, const uint8_t *_Nonnull words, size_t length, bool prefix,
    const uint64_t *_Nonnull among, size_t among_count, const uint64_t *_Nullable weights, size_t weights_count,
    float *_Nonnull term_scores, size_t term_capacity, float *_Nonnull other_scores);
// Writes which entries match the requested rule, in no order. OneEdit selects only
// the promoted matches. Automatic takes the search's first applicable rule over
// these entries and gives only entries that account for every word.
// `found` has room for `count` hits.
int64_t word_index_holding(
    WordIndexRead *_Nonnull index, const uint8_t *_Nonnull word, size_t length, bool prefix,
    const uint64_t *_Nonnull among, size_t count, WordIndexRule rule, WordIndexHit *_Nonnull found);

// Writes the numbers of the lines of a text (from 0, lines end at a line feed) that hold
// any of the words, by the same rules as a search. Returns how many there are; when that
// is more than `capacity`, none is written.
int64_t word_index_lines(
    const uint8_t *_Nonnull words, size_t words_length, bool prefix,
    const uint8_t *_Nonnull text, size_t text_length, WordIndexRule rule, size_t edit, uint32_t *_Nonnull lines, size_t capacity);

// Writes the words of a UTF-8 text as the index splits them, in lower case and folded to
// ASCII, each once, in the order they first come, each as a 64-bit FNV-1a hash of its
// UTF-8 bytes. Returns how many there are; when that is more than `capacity`, none is written.
int64_t word_index_words(const uint8_t *_Nonnull text, size_t text_length, uint64_t *_Nonnull words, size_t capacity);

#endif
