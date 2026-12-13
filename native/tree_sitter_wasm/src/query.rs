//! What a query finds in a tree, over the bytes asked about.

use std::cmp::Reverse;
use std::collections::VecDeque;
use std::ops::Range;

use rustler::{Resource, ResourceArc};
use streaming_iterator::StreamingIterator;
use tree_sitter::{Node, Query, QueryCursor, QueryCursorOptions, QueryCursorState, QueryMatch};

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
/// node of no bytes (one the parser supplied for what's missing) is left out, and so are most of
/// those from far up (`places`).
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
        |one, asked| {
            for capture in one.captures {
                let Range { start, end } = capture.node.byte_range();
                if start < end && start < asked.end && end > asked.start {
                    let inside = capture.node.descendant_count();
                    let order = (start, Reverse(end), Reverse(inside), one.pattern_index);
                    found.push((order, capture.index));
                }
            }
        },
    )?;

    // One that overlaps two of the ranges was found in each.
    found.sort_unstable();
    found.dedup();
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

    ask(parsed, patterns, ranges, until, |one, _asked| {
        let each = one.captures.iter().map(|capture| {
            let Range { start, end } = capture.node.byte_range();
            (start, end, capture.index)
        });
        found.push(each.collect());
    })?;

    Ok(found)
}

/// Ask `query` about each range in turn, and give `take` every match that touches it, with the
/// range. tree-sitter looks at the clock every hundred steps, but not at one that ends a match, so
/// it is looked at after each match and before each range too.
fn ask(
    parsed: &Parsed,
    query: &Query,
    ranges: Ranges,
    until: Until,
    mut take: impl FnMut(&QueryMatch, &Range<usize>),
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
        before = to;

        let asked = from.min(length)..to.min(length);
        if asked.is_empty() {
            continue;
        }

        for place in places(parsed.tree().root_node(), &asked, until)? {
            let mut cursor = QueryCursor::new();
            if ranges.is_some() {
                cursor.set_byte_range(place.bytes);
            }
            if place.alone {
                cursor.set_max_start_depth(Some(0));
            }

            let mut on_progress = |_: &QueryCursorState| until.go_on();
            let mut matches = cursor.matches_with_options(
                query,
                place.node,
                parsed.source.as_slice(),
                QueryCursorOptions::new().progress_callback(&mut on_progress),
            );

            while !until.passed() {
                match matches.next() {
                    Some(one) => take(one, &asked),
                    None => break,
                }
            }
            if until.passed() {
                return Err(Failed::Timeout);
            }
        }
    }

    Ok(())
}

/// Where a query looks for what is over some bytes: in `node` and all it holds, or for the matches
/// that begin with it `alone`.
struct Place<'a> {
    node: Node<'a>,
    alone: bool,
    bytes: Range<usize>,
}

/// How many nodes that hold the same bytes a query looks in: more than a pattern goes down.
const DEEP: usize = 64;

/// Where to look for what is over the bytes `asked`.
///
/// A query tries a match in each node it comes into on its way down, and at every step looks again
/// at all of those it can't rule out yet. In a pipeline or a chain of calls each link has the one
/// before inside it, and they all begin at the same byte. So from the root, the first few of 4,000
/// links took half a second. Two things keep it to the bytes asked about:
///
/// * Where such a chain begins among them and goes on past them, they are cut in two there, and
///   what is over the second part is looked for in the chain.
/// * Of the nodes that hold all of a part, it looks in the `DEEP` innermost. Those further out can
///   have a capture too, such as the type that a name is one of 3,000 in, so of these it looks at
///   the nearest of each kind.
fn places<'a>(
    root: Node<'a>,
    asked: &Range<usize>,
    until: Until,
) -> Result<Vec<Place<'a>>, Failed> {
    let mut places = Vec::new();

    for (top, bytes) in parts(root, asked, until)? {
        let mut cursor = top.walk();
        let mut inner = VecDeque::from([top]);
        let mut outer: Vec<Node> = Vec::new();

        while cursor.goto_first_child_for_byte(bytes.start).is_some() {
            let node = cursor.node();
            if node.start_byte() > bytes.start || node.end_byte() < bytes.end {
                break;
            }
            if until.passed() {
                return Err(Failed::Timeout);
            }
            inner.push_back(node);
            if inner.len() > DEEP {
                outer.retain(|node| node.kind_id() != inner[0].kind_id());
                outer.extend(inner.pop_front());
            }
        }

        let alone = outer.into_iter().map(|node| (node, true));
        places.extend(alone.chain([(inner[0], false)]).map(|(node, alone)| Place {
            node,
            alone,
            bytes: bytes.clone(),
        }));
    }

    Ok(places)
}

/// The bytes `asked`, cut in two wherever more than `DEEP` nodes begin at one of them and go on past
/// the last. Each part comes with the node to look in: the root, then the outermost of those. What
/// begins before a cut is over the part before it too, and is found there.
fn parts<'a>(
    root: Node<'a>,
    asked: &Range<usize>,
    until: Until,
) -> Result<Vec<(Node<'a>, Range<usize>)>, Failed> {
    let mut parts = vec![(root, asked.clone())];
    let mut cursor = root.walk();
    let (mut first, mut links) = (root, 1);

    while cursor.goto_first_child_for_byte(asked.end - 1).is_some() {
        let node = cursor.node();
        if node.start_byte() >= asked.end || node.end_byte() <= asked.end {
            break;
        }
        if until.passed() {
            return Err(Failed::Timeout);
        }
        if node.start_byte() > first.start_byte() {
            (first, links) = (node, 0);
        }
        links += 1;

        let at = first.start_byte();
        if links == DEEP + 1 && at > asked.start {
            if let Some((_, last)) = parts.last_mut() {
                last.end = at;
            }
            parts.push((first, at..asked.end));
        }
    }

    Ok(parts)
}
