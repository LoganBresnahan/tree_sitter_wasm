//! A tree's locals (geex's ADR-0061): which of its nodes are definitions, and the definition each
//! reference resolves to. Worked out once for a tree, all of it, when it is parsed, and kept with it.
//!
//! It is tree-sitter-highlight's walk (`highlight.rs`, 0.26.9), rule for rule, over the captures of
//! the grammar's `locals.scm`:
//!
//! - they go in tree-sitter's order, by the byte they start at, then by pattern;
//! - a scope is left once a capture starts past the byte after its last; around everything is a
//!   scope that doesn't inherit;
//! - a definition goes into the innermost scope, with the end of its value (`0` with none);
//! - a reference is the latest definition of its text, in the innermost scope first, that ends its
//!   value at or before the reference's start; then scope by scope outwards, up to and including
//!   the first that doesn't inherit;
//! - a name that isn't UTF-8 defines nothing and refers to nothing;
//! - a node that is a definition is no reference.

use std::cmp::Reverse;
use std::collections::HashMap;
use std::ops::Range;

use tree_sitter::Node;

use crate::grammar::Locals;
use crate::parse::Parsed;
use crate::query::ask;
use crate::{Failed, Until};

/// What a node is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Local {
    Definition,
    /// The place of its definition in the table.
    Reference(usize),
}

/// A local node: its bytes, its id in the tree, and what it is.
#[derive(Clone, Copy, Debug)]
pub struct Entry {
    pub start: usize,
    pub end: usize,
    pub id: usize,
    pub local: Local,
}

/// A tree's locals, in the order they start.
#[derive(Default)]
pub struct Table {
    pub entries: Vec<Entry>,
    places: HashMap<usize, usize>,
}

impl Table {
    /// What `node` is, if it is a local.
    pub fn of(&self, node: Node) -> Option<(Local, &Entry)> {
        let entry = &self.entries[*self.places.get(&node.id())?];
        (entry.start == node.start_byte() && entry.end == node.end_byte())
            .then_some((entry.local, entry))
    }
}

/// One capture of the locals query.
struct Event {
    start: usize,
    end: usize,
    pattern: usize,
    inside: Reverse<usize>,
    id: usize,
    what: What,
}

#[derive(PartialEq, Eq)]
enum What {
    Scope,
    /// The end of its value.
    Definition(usize),
    Reference,
}

struct Scope<'a> {
    inherits: bool,
    end: usize,
    /// By name, the definitions in order: the end of each one's value, and its place in the table.
    names: HashMap<&'a [u8], Vec<(usize, usize)>>,
}

/// How many events are walked between looks at the clock.
const STEPS: usize = 1_024;

/// Work out the locals of `parsed`'s tree with `locals`, by `until`.
pub fn work_out(parsed: &Parsed, locals: &Locals, until: Until) -> Result<Table, Failed> {
    let mut events = Vec::new();

    ask(parsed, &locals.query, None, until, |one, _asked| {
        for capture in one.captures {
            let index = Some(capture.index);
            let what = if index == locals.scope {
                What::Scope
            } else if index == locals.definition {
                let value = one
                    .captures
                    .iter()
                    .filter(|other| Some(other.index) == locals.value)
                    .map(|other| other.node.end_byte())
                    .next_back()
                    .unwrap_or(0);
                What::Definition(value)
            } else if index == locals.reference {
                What::Reference
            } else {
                continue;
            };

            let Range { start, end } = capture.node.byte_range();
            events.push(Event {
                start,
                end,
                pattern: one.pattern_index,
                inside: Reverse(capture.node.descendant_count()),
                id: capture.node.id(),
                what,
            });
        }
    })?;

    // About tree-sitter's order: by start, then by pattern; of one pattern at one byte, the outer node
    // first. tree-sitter's `captures()` is close to that, not the same: it gives a finished match's
    // capture once no unfinished match has an earlier one, and a match with no capture yet doesn't
    // count, so a later pattern's capture can come before an earlier one's capture of a node inside
    // it at the same byte. Only there can the walks differ: when one of the two is a scope, for
    // instance, it opens before the other capture in one walk and after it in the other. A node
    // found twice by one pattern (a match over two places) is once.
    events.sort_by_key(|e| (e.start, e.pattern, Reverse(e.end), e.inside, e.id));
    events.dedup_by(|a, b| a.id == b.id && a.pattern == b.pattern && a.what == b.what);

    walk(&parsed.source, &events, locals, until)
}

fn walk(source: &[u8], events: &[Event], locals: &Locals, until: Until) -> Result<Table, Failed> {
    let mut table = Table::default();
    let mut scopes = vec![Scope {
        inherits: false,
        end: usize::MAX,
        names: HashMap::new(),
    }];

    for (step, event) in events.iter().enumerate() {
        if step % STEPS == 0 && until.passed() {
            return Err(Failed::Timeout);
        }

        // A scope is left once a capture starts past the byte after its last (`>`, as upstream).
        // The outermost never is.
        while scopes.len() > 1 && event.start > scopes[scopes.len() - 1].end {
            scopes.pop();
        }

        let name = &source[event.start..event.end];
        match event.what {
            What::Scope => scopes.push(Scope {
                inherits: locals.inherits[event.pattern],
                end: event.end,
                names: HashMap::new(),
            }),

            What::Definition(value) => {
                if std::str::from_utf8(name).is_err() {
                    continue;
                }
                let place = table.set(event, Local::Definition);
                let innermost = scopes
                    .last_mut()
                    .expect("there is always the outermost scope");
                innermost
                    .names
                    .entry(name)
                    .or_default()
                    .push((value, place));
            }

            What::Reference => {
                let is_definition = matches!(
                    table.at(event.id),
                    Some(Entry {
                        local: Local::Definition,
                        ..
                    })
                );
                if is_definition || std::str::from_utf8(name).is_err() {
                    continue;
                }
                if let Some(definition) = resolve(&scopes, name, event.start) {
                    table.set(event, Local::Reference(definition));
                }
            }
        }
    }

    Ok(table)
}

/// The definition `name` at `at` refers to, if any.
fn resolve(scopes: &[Scope], name: &[u8], at: usize) -> Option<usize> {
    for scope in scopes.iter().rev() {
        let found = scope.names.get(name).and_then(|definitions| {
            definitions
                .iter()
                .rev()
                .find(|(value_end, _)| at >= *value_end)
        });
        if let Some(&(_, place)) = found {
            return Some(place);
        }
        if !scope.inherits {
            return None;
        }
    }
    None
}

impl Table {
    fn at(&self, id: usize) -> Option<&Entry> {
        self.places.get(&id).map(|place| &self.entries[*place])
    }

    /// Record `event`'s node as `local` (a definition overrides what it was found as before), and
    /// give its place.
    fn set(&mut self, event: &Event, local: Local) -> usize {
        if let Some(&place) = self.places.get(&event.id) {
            self.entries[place].local = local;
            return place;
        }
        self.entries.push(Entry {
            start: event.start,
            end: event.end,
            id: event.id,
            local,
        });
        let place = self.entries.len() - 1;
        self.places.insert(event.id, place);
        place
    }
}
