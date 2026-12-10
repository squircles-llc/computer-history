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

// Opens the index in a folder, making it when the folder holds none. Returns NULL with
// `in_use` set when another process has the index open for writing, and NULL without it
// when the folder cannot be read as an index of this design; the caller then removes it.
WordIndex *_Nullable word_index_open(const char *_Nonnull directory, bool *_Nonnull in_use);
// Closes the index. Changes that were not committed are lost.
void word_index_close(WordIndex *_Nonnull index);

// Queues an entry to be added. The text is UTF-8.
int32_t word_index_add(WordIndex *_Nonnull index, uint64_t identifier, const uint8_t *_Nonnull text, size_t length);
// Queues entries to be removed.
int32_t word_index_remove(WordIndex *_Nonnull index, const uint64_t *_Nonnull identifiers, size_t count);
// Makes what was queued durable and visible to searches.
int32_t word_index_commit(WordIndex *_Nonnull index);

// How many entries the index holds, as of the last commit.
int64_t word_index_count(WordIndex *_Nonnull index);
// Writes the identifiers of the entries in the index, in no order, as of the last
// commit. Returns how many there are; when that is more than `capacity`, none is written.
int64_t word_index_identifiers(WordIndex *_Nonnull index, uint64_t *_Nonnull identifiers, size_t capacity);

// Writes the entries that hold every one of the words, best first by BM25 and, among
// equal scores, the higher identifier first, at most `capacity`; when no entry holds
// every word, the entries that hold any of them, in the same order. `words` is UTF-8
// text; the words are what its tokens are. With `prefix`, the last word stands for every
// word that begins with it. When `among` is not null, only the entries it holds are
// ranked, and the entries that hold any word are given when none of these holds every
// word: it is `among_count` words of 64 bits, and identifier `i` is bit `i % 64` of word
// `i / 64`.
int64_t word_index_search(
    WordIndex *_Nonnull index, const uint8_t *_Nonnull words, size_t length, bool prefix,
    const uint64_t *_Nullable among, size_t among_count, uint64_t *_Nonnull identifiers, size_t capacity);
// Writes which of the entries `among` hold a word (every token of it), in no order.
// `found` has room for `count` identifiers.
int64_t word_index_holding(
    WordIndex *_Nonnull index, const uint8_t *_Nonnull word, size_t length, bool prefix,
    const uint64_t *_Nonnull among, size_t count, uint64_t *_Nonnull found);

// Writes the numbers of the lines of a text (from 0, lines end at a line feed) that hold
// any of the words, by the same rules as a search. Returns how many there are; when that
// is more than `capacity`, none is written.
int64_t word_index_lines(
    const uint8_t *_Nonnull words, size_t words_length, bool prefix,
    const uint8_t *_Nonnull text, size_t text_length, uint32_t *_Nonnull lines, size_t capacity);

#endif
