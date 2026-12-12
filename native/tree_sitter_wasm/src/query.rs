//! What a query finds in a tree, over the bytes asked about.

use std::cell::Cell;

use rustler::{Resource, ResourceArc};
use streaming_iterator::StreamingIterator;
use tree_sitter::{Query, QueryCursor, QueryCursorOptions, QueryCursorState};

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

/// Every capture over `ranges`, each once, as `QueryCursor::captures` orders them: by where they
/// start, then by their pattern. A node of no bytes (one the parser supplied for what's missing)
/// is left out.
pub fn captures(parsed: &Parsed, ranges: Ranges, until: Until) -> Result<Vec<Found>, Failed> {
    let mut found = Vec::new();

    asked(parsed, ranges, until, |mut cursor, options, before| {
        let mut captures = cursor.captures_with_options(
            &parsed.grammar.query,
            parsed.tree().root_node(),
            parsed.source.as_slice(),
            options,
        );

        while let Some((found_by, at)) = captures.next() {
            let capture = found_by.captures[*at];
            let node = capture.node.byte_range();
            // One that started before the end of the range before was found there.
            if node.start < node.end && node.start >= before {
                found.push((node.start, node.end, capture.index));
            }
        }
    })?;

    Ok(found)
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

    asked(parsed, ranges, until, |mut cursor, options, _before| {
        let mut matches = cursor.matches_with_options(
            patterns,
            parsed.tree().root_node(),
            parsed.source.as_slice(),
            options,
        );

        while let Some(one) = matches.next() {
            found.push(
                one.captures
                    .iter()
                    .map(|capture| {
                        let node = capture.node.byte_range();
                        (node.start, node.end, capture.index)
                    })
                    .collect(),
            );
        }
    })?;

    Ok(found)
}

/// Run `ask` once for each range, with a cursor over it, the options that stop it when `until`
/// passes, and where the range before it ended.
fn asked(
    parsed: &Parsed,
    ranges: Ranges,
    until: Until,
    mut ask: impl FnMut(QueryCursor, QueryCursorOptions, usize),
) -> Result<(), Failed> {
    let end = parsed.source.len();
    let whole = [(0, end)];
    let mut before = 0;

    for &(from, to) in ranges.unwrap_or(&whole) {
        let (from, to) = (from.min(end), to.min(end));
        if from >= to {
            continue;
        }

        let mut cursor = QueryCursor::new();
        if ranges.is_some() {
            cursor.set_byte_range(from..to);
        }

        // Whether the query was stopped: one that finished late is an answer all the same.
        let stopped = Cell::new(false);
        let mut on_progress = |_: &QueryCursorState| {
            let go_on = until.go_on();
            stopped.set(go_on.is_break());
            go_on
        };
        ask(
            cursor,
            QueryCursorOptions::new().progress_callback(&mut on_progress),
            before,
        );
        if stopped.get() {
            return Err(Failed::Timeout);
        }
        before = to;
    }

    Ok(())
}
