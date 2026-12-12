//! What a query finds in a tree, over the bytes asked about.

use std::cmp::Reverse;
use std::ops::Range;

use rustler::{Resource, ResourceArc};
use streaming_iterator::StreamingIterator;
use tree_sitter::{Query, QueryCursor, QueryCursorOptions, QueryCursorState, QueryMatch};

use crate::grammar::Grammar;
use crate::parse::Parsed;
use crate::{Failed, Until};

/// A query of the caller's own over a loaded grammar, besides the one it was loaded with.
pub struct Patterns {
    pub query: Query,
    pub grammar: ResourceArc<Grammar>,
}

#[rustler::resource_impl]
impl Resource for Patterns {}

/// A captured node: its bytes, and its capture's place among the query's names.
pub type Found = (usize, usize, u32);

/// The bytes asked about, in order and none overlapping; `None` is the whole text.
type Ranges<'a> = Option<&'a [(usize, usize)]>;

/// Every capture that overlaps `ranges`, each once: in the order they start, the wider first, and
/// of the same bytes an outer node's before an inner one's, then those of an earlier pattern. A
/// node of no bytes (one the parser supplied for what's missing) is left out.
///
/// They are taken from the matches and sorted here. `QueryCursor::captures` gives them in order
/// itself, and to do so it holds back each until every match begun before it has ended, without a
/// look at the clock: seconds, in a text nested thousands deep. A match of 4,096 captures never
/// ended there, which it counts in 12 bits.
pub fn captures(parsed: &Parsed, ranges: Ranges, until: Until) -> Result<Vec<Found>, Failed> {
    let mut found = Vec::new();

    ask(
        parsed,
        &parsed.grammar.query,
        ranges,
        until,
        |one, asked, before| {
            for capture in one.captures {
                let Range { start, end } = capture.node.byte_range();
                // One that started before the end of the range before was found there.
                if start < end && start < asked.end && end > asked.start && start >= before {
                    let inside = capture.node.descendant_count();
                    let order = (start, Reverse(end), Reverse(inside), one.pattern_index);
                    found.push((order, capture.index));
                }
            }
        },
    )?;

    found.sort_by_key(|(order, _)| *order);
    let each = found.into_iter();
    Ok(each
        .map(|((start, Reverse(end), ..), name)| (start, end, name))
        .collect())
}

/// Every match of `patterns` that touches `ranges`, whole: each with all its captures, those
/// outside the ranges too. One that touches two ranges is there for each.
pub fn matches(
    parsed: &Parsed,
    patterns: &Query,
    ranges: Ranges,
    until: Until,
) -> Result<Vec<Vec<Found>>, Failed> {
    let mut found = Vec::new();

    ask(parsed, patterns, ranges, until, |one, _asked, _before| {
        let each = one.captures.iter().map(|capture| {
            let Range { start, end } = capture.node.byte_range();
            (start, end, capture.index)
        });
        found.push(each.collect());
    })?;

    Ok(found)
}

/// Ask `query` about each range in turn, and give `take` every match that touches it, with the
/// range and the end of the one before. tree-sitter looks at the clock every hundred steps, but
/// not at one that ends a match, so it is looked at after each match and before each range too.
fn ask(
    parsed: &Parsed,
    query: &Query,
    ranges: Ranges,
    until: Until,
    mut take: impl FnMut(&QueryMatch, &Range<usize>, usize),
) -> Result<(), Failed> {
    let length = parsed.source.len();
    let whole = [(0, length)];
    let mut before = 0;

    for &(from, to) in ranges.unwrap_or(&whole) {
        if from < before || to < from {
            return Err(Failed::Said(format!(
                "ranges: {from}..{to} is out of place"
            )));
        }

        let asked = from.min(length)..to.min(length);
        if asked.is_empty() {
            continue;
        }

        let mut cursor = QueryCursor::new();
        if ranges.is_some() {
            cursor.set_byte_range(asked.clone());
        }

        let mut on_progress = |_: &QueryCursorState| until.go_on();
        let mut matches = cursor.matches_with_options(
            query,
            parsed.tree().root_node(),
            parsed.source.as_slice(),
            QueryCursorOptions::new().progress_callback(&mut on_progress),
        );

        while !until.passed() {
            match matches.next() {
                Some(one) => take(one, &asked, before),
                None => break,
            }
        }
        if until.passed() {
            return Err(Failed::Timeout);
        }
        before = to;
    }

    Ok(())
}
