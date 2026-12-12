//! A text's syntax tree, made from nothing or from the tree of an earlier version of the text.

use std::ops::{ControlFlow, Range};
use std::sync::{mpsc, OnceLock};
use std::thread;

use rustler::ResourceArc;
use tree_sitter::{InputEdit, ParseOptions, ParseState, Point, Tree};

use crate::grammar::Grammar;
use crate::{Failed, Until};

/// A text and its tree, never changed once made, so any number of callers read it at once.
pub struct Parsed {
    // There until it is dropped.
    tree: Option<Tree>,
    pub source: Vec<u8>,
    pub grammar: ResourceArc<Grammar>,
    /// What making the tree took: how often the parser stopped to ask whether to go on, which it
    /// does every hundred steps. The same for the same parse, whatever else the machine is doing.
    pub work: usize,
}

#[rustler::resource_impl]
impl rustler::Resource for Parsed {}

impl Parsed {
    pub fn tree(&self) -> &Tree {
        self.tree
            .as_ref()
            .expect("a tree is there until it is dropped")
    }
}

impl Drop for Parsed {
    fn drop(&mut self) {
        if let Some(tree) = self.tree.take() {
            free_elsewhere(tree);
        }
    }
}

/// Free a tree in a thread kept for it. A big file's takes milliseconds (a node at a time), and
/// the drop runs wherever the last reference goes: in a garbage collection, on one of the BEAM's
/// own schedulers.
fn free_elsewhere(tree: Tree) {
    static FREER: OnceLock<Option<mpsc::Sender<Tree>>> = OnceLock::new();

    let freer = FREER.get_or_init(|| {
        let (freer, trees) = mpsc::channel::<Tree>();
        thread::Builder::new()
            .name("free_trees".into())
            .spawn(move || trees.into_iter().for_each(drop))
            .ok()
            .map(|_| freer)
    });

    // With no thread it is freed here.
    if let Some(freer) = freer {
        let _ = freer.send(tree);
    }
}

/// Parse `source`. With `after`, a tree of an earlier version of it, only what changed since is
/// read again: `edit` finds that, so there is no edit to be given wrong. A tree by another
/// grammar (its package replaced, say) is no use and is left aside. With `ranges`, only those
/// bytes are read, as if the rest weren't there, and every node keeps its place in `source`.
pub fn parse(
    grammar: &ResourceArc<Grammar>,
    source: &[u8],
    after: Option<&Parsed>,
    ranges: Option<&[(usize, usize)]>,
    until: Until,
) -> Result<Parsed, Failed> {
    let included = included(source, ranges)?;
    let after = after.filter(|old| same(&old.grammar, grammar));

    let edited = after.map(|old| {
        // A copy shares every node with the tree it is of.
        let mut tree = old.tree().clone();
        if let Some(edit) = edit(&old.source, source) {
            tree.edit(&edit);
        }
        tree
    });

    let mut parser = grammar.parser(until).ok_or(Failed::Timeout)?;
    parser
        .set_included_ranges(&included)
        .map_err(|e| Failed::Said(format!("ranges: out of order at {}", e.0)))?;

    let mut work = 0;
    let mut on_progress = |_: &ParseState| -> ControlFlow<()> {
        work += 1;
        until.go_on()
    };

    let tree = parser.parse_with_options(
        &mut |at, _| source.get(at..).unwrap_or_default(),
        edited.as_ref(),
        Some(ParseOptions::new().progress_callback(&mut on_progress)),
    );

    match tree {
        Some(tree) => Ok(Parsed {
            tree: Some(tree),
            source: source.to_vec(),
            grammar: grammar.clone(),
            work,
        }),
        None if until.passed() => Err(Failed::Timeout),
        None => Err(Failed::Said("parse returned None".into())),
    }
}

pub fn same(a: &ResourceArc<Grammar>, b: &ResourceArc<Grammar>) -> bool {
    std::ptr::eq::<Grammar>(&**a, &**b)
}

/// The one splice that turns `old` into `new`: what lies between their common beginning and their
/// common end. `None` when they are the same. It starts and ends between characters, so no node
/// is left holding half of one.
fn edit(old: &[u8], new: &[u8]) -> Option<InputEdit> {
    if old == new {
        return None;
    }

    let mut start = same_start(old, new);
    let end = same_end(&old[start..], &new[start..]);
    let (mut old_end, mut new_end) = (old.len() - end, new.len() - end);

    while start > 0 && (inside(old, start) || inside(new, start)) {
        start -= 1;
    }
    while inside(old, old_end) || inside(new, new_end) {
        old_end += 1;
        new_end += 1;
    }

    let mut was = Rows::of(old);
    let start_position = was.point(start);
    let mut is = Rows { text: new, ..was };

    Some(InputEdit {
        start_byte: start,
        old_end_byte: old_end,
        new_end_byte: new_end,
        start_position,
        old_end_position: was.point(old_end),
        new_end_position: is.point(new_end),
    })
}

// Compared in blocks, which is a comparison of memory, until the block that differs.
const BLOCK: usize = 256;

/// How many bytes `a` and `b` have in common at their start.
fn same_start(a: &[u8], b: &[u8]) -> usize {
    let blocks = a.chunks(BLOCK).zip(b.chunks(BLOCK));
    let same = BLOCK
        * blocks
            .take_while(|(a, b)| a == b && a.len() == BLOCK)
            .count();
    let rest = a[same..].iter().zip(&b[same..]);
    same + rest.take_while(|(a, b)| a == b).count()
}

/// How many bytes `a` and `b` have in common at their end.
fn same_end(a: &[u8], b: &[u8]) -> usize {
    let blocks = a.rchunks(BLOCK).zip(b.rchunks(BLOCK));
    let same = BLOCK
        * blocks
            .take_while(|(a, b)| a == b && a.len() == BLOCK)
            .count();
    let rest = a[..a.len() - same]
        .iter()
        .rev()
        .zip(b[..b.len() - same].iter().rev());
    same + rest.take_while(|(a, b)| a == b).count()
}

/// Whether byte `at` is one of a character's after its first.
fn inside(text: &[u8], at: usize) -> bool {
    text.get(at).is_some_and(|byte| byte & 0xC0 == 0x80)
}

/// Rows and columns of a text's bytes, asked for in order: a column counts bytes, as tree-sitter's
/// do.
struct Rows<'a> {
    text: &'a [u8],
    at: usize,
    point: Point,
}

impl<'a> Rows<'a> {
    fn of(text: &'a [u8]) -> Self {
        Rows {
            text,
            at: 0,
            point: Point::new(0, 0),
        }
    }

    fn point(&mut self, at: usize) -> Point {
        let passed = &self.text[self.at..at];
        let rows = passed.iter().filter(|byte| **byte == b'\n').count();

        self.point = match passed.iter().rposition(|byte| *byte == b'\n') {
            Some(last) => Point::new(self.point.row + rows, passed.len() - last - 1),
            None => Point::new(self.point.row, self.point.column + passed.len()),
        };
        self.at = at;
        self.point
    }
}

/// `ranges` as the parser takes them. None of them at all means the whole text to it, so a text
/// with nothing to read is one empty range.
fn included(
    source: &[u8],
    ranges: Option<&[(usize, usize)]>,
) -> Result<Vec<tree_sitter::Range>, Failed> {
    let Some(ranges) = ranges else {
        return Ok(Vec::new());
    };
    let ranges = if ranges.is_empty() { &[(0, 0)] } else { ranges };
    let mut rows = Rows::of(source);
    let mut last = 0;

    ranges
        .iter()
        .map(|&(from, to)| {
            if from < last || to < from || to > source.len() {
                return Err(Failed::Said(format!(
                    "ranges: {from}..{to} is out of place"
                )));
            }
            last = to;
            let Range { start, end } = rows.point(from)..rows.point(to);
            Ok(tree_sitter::Range {
                start_byte: from,
                end_byte: to,
                start_point: start,
                end_point: end,
            })
        })
        .collect()
}
