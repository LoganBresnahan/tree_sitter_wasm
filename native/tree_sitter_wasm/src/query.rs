//! What a query finds in a tree, over the bytes asked about.

use std::cmp::Reverse;
use std::collections::{HashMap, VecDeque};
use std::ops::Range;
use std::sync::atomic::Ordering;

use rustler::{Resource, ResourceArc};
use streaming_iterator::StreamingIterator;
use tree_sitter::{Node, Query, QueryCursor, QueryCursorOptions, QueryCursorState, QueryMatch};

use crate::grammar::Grammar;
use crate::locals::{Entry, Local};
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
///
/// With locals (geex's ADR-0061), a local (a definition, or a reference to a definition with a
/// highlight) has no capture of a pattern marked `#is-not? local`, and a reference that resolved
/// has its definition's captures instead of its own, each in its pattern's place.
pub fn captures(parsed: &Parsed, ranges: Ranges, until: Until) -> Result<Vec<Found>, Failed> {
    let grammar = &parsed.grammar;
    let mut found = Vec::new();
    // References that resolved: where they are, their own capture, and their definition.
    let mut references: Vec<(Order, u32, Entry)> = Vec::new();

    ask(parsed, &grammar.query, ranges, until, |one, asked| {
        for capture in one.captures {
            let Range { start, end } = capture.node.byte_range();
            if start < end && start < asked.end && end > asked.start {
                let inside = capture.node.descendant_count();
                let order = (start, Reverse(end), Reverse(inside), one.pattern_index);
                let local = parsed.locals.as_ref().and_then(|table| {
                    let (local, _) = table.of(capture.node)?;
                    Some(match local {
                        Local::Definition => None,
                        Local::Reference(place) => Some(table.entries[place]),
                    })
                });
                match local {
                    None => found.push((order, capture.index)),
                    Some(None) if grammar.not_local[one.pattern_index] => {}
                    Some(None) => found.push((order, capture.index)),
                    Some(Some(definition)) => references.push((order, capture.index, definition)),
                }
            }
        }
    })?;

    let definitions = references.iter().map(|(_, _, definition)| *definition);
    let highlights = highlights(parsed, definitions.collect(), until)?;
    for (order, own, definition) in references {
        let highlights = &highlights[&definition.id];
        if highlights.is_empty() {
            // A definition with no highlight: the reference is no local, and keeps what it has.
            found.push((order, own));
        } else {
            let (start, end, inside, _) = order;
            let each = highlights.iter();
            found.extend(each.map(|&(pattern, name)| ((start, end, inside, pattern), name)));
        }
    }

    // One that overlaps two of the ranges was found in each.
    found.sort_unstable();
    found.dedup();
    let each = found.into_iter();
    Ok(each
        .map(|((start, Reverse(end), ..), name)| (start, end, name))
        .collect())
}

/// Where a capture goes among the others: in the order they start, the wider first, the outer first,
/// then by pattern.
type Order = (usize, Reverse<usize>, Reverse<usize>, usize);

/// Definitions this near each other (bytes) are looked up with one query: looking through the
/// bytes between costs less than starting again.
const NEAR: usize = 128;

/// What the highlights query has on each of `definitions`' nodes, those marked `#is-not? local` left
/// out: each capture's pattern and name, in that order, by the node's id.
///
/// Each is looked up once in a tree's life and kept in it, those near each other with one query. The
/// lock is held to read or add, never while a query runs, so a call on a scheduler never waits for
/// one on a thread; two calls that look up the same one at once both do, and keep the same. What a
/// call looked up before it ran out is kept for the next.
fn highlights(
    parsed: &Parsed,
    mut definitions: Vec<Entry>,
    until: Until,
) -> Result<HashMap<usize, Vec<(usize, u32)>>, Failed> {
    let mut found = HashMap::new();
    {
        let known = parsed
            .known
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        definitions.retain(|definition| match known.get(&definition.id) {
            Some(highlights) => {
                found.insert(definition.id, highlights.clone());
                false
            }
            None => true,
        });
    }
    definitions.sort_unstable_by_key(|definition| (definition.start, definition.id));
    definitions.dedup_by_key(|definition| definition.id);

    let grammar = &parsed.grammar;
    let mut rest = definitions.as_slice();
    while let Some(first) = rest.first() {
        // Those near each other, and the bytes from the first to the last.
        let mut end = first.end;
        let group = rest
            .iter()
            .take_while(|definition| {
                let near = definition.start <= end + NEAR;
                end = end.max(definition.end);
                near
            })
            .count();
        let (these, after) = rest.split_at(group);
        rest = after;
        let end = these
            .iter()
            .map(|definition| definition.end)
            .max()
            .unwrap_or(first.end);

        let mut each: HashMap<usize, Vec<(usize, u32)>> = these
            .iter()
            .map(|definition| (definition.id, Vec::new()))
            .collect();
        ask(
            parsed,
            &grammar.query,
            Some(&[(first.start, end)]),
            until,
            |one, _| {
                for capture in one.captures {
                    let Some(highlights) = each.get_mut(&capture.node.id()) else {
                        continue;
                    };
                    if !grammar.not_local[one.pattern_index] {
                        highlights.push((one.pattern_index, capture.index));
                    }
                }
            },
        )?;
        for highlights in each.values_mut() {
            highlights.sort_unstable();
            highlights.dedup();
        }

        let mut known = parsed
            .known
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        for (id, highlights) in each {
            known.insert(id, highlights.clone());
            found.insert(id, highlights);
        }
    }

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
pub fn ask(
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

            let asks = || parsed.queried.fetch_add(1, Ordering::Relaxed);
            let mut on_progress = |_: &QueryCursorState| {
                asks();
                until.go_on()
            };
            let mut matches = cursor.matches_with_options(
                query,
                place.node,
                parsed.source.as_slice(),
                QueryCursorOptions::new().progress_callback(&mut on_progress),
            );

            while {
                asks();
                !until.passed()
            } {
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
