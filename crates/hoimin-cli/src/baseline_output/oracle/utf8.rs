//! Exhaust the single-scalar decisions that drive the retry loop.
use std::ops::RangeInclusive;

use serde::Deserialize;

use super::decode_prefix;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Table {
    schema: u8,
    tested: usize,
    rows: Vec<Vec<i8>>,
}

struct Walk {
    scalars: RangeInclusive<char>,
    tested: usize,
    invalid: [usize; 4],
}

const PREFIX: &str = "abcdefghijklmnopqrstuvwxyz0123456789λ🦀";

// The rejected byte may itself start a new scalar. Only that final byte
// can remain after the first error in a one-step probe.
fn check_retry(input: &[u8], bad: usize, root: &[i8]) {
    let following = input.get(bad).copied();
    assert!(input.len() - bad <= 1);
    let next = following.map(|b| (b, root[usize::from(b)]));
    for eof in [false, true] {
        let (text, consumed) = decode_prefix(input, eof);
        let mut chars = text.chars();
        assert_eq!(chars.next(), Some(char::REPLACEMENT_CHARACTER));
        let pending = !eof && next.is_some_and(|(_, tag)| tag > 0);
        assert_eq!(consumed, input.len() - usize::from(pending));
        if let Some((byte, tag)) = next
            && !pending
        {
            let expected = if tag == 0 {
                char::from(byte)
            } else {
                char::REPLACEMENT_CHARACTER
            };
            assert_eq!(chars.next(), Some(expected));
        }
        assert_eq!(chars.next(), None);
    }
}

impl Walk {
    fn visit(&mut self, table: &Table, index: usize, buffer: &mut Vec<u8>) {
        let row = &table.rows[index - 1];
        let root = table.rows.last().unwrap();
        for byte in u8::MIN..=u8::MAX {
            buffer.push(byte);
            let input = &buffer[PREFIX.len()..];
            self.tested += 1;
            let tag = row[usize::from(byte)];
            let raw = std::str::from_utf8(input);
            let prefixed = std::str::from_utf8(buffer);
            if tag == 0 {
                let scalar = self.scalars.next().unwrap();
                let mut encoded = [0; 4];
                let expected: &str = scalar.encode_utf8(&mut encoded);
                assert_eq!(raw.unwrap(), expected);
                assert_eq!(prefixed.unwrap().strip_prefix(PREFIX), Some(expected));
            } else {
                let width = (tag < 0).then(|| usize::from(tag.unsigned_abs()));
                for (error, offset) in
                    [(raw.unwrap_err(), 0), (prefixed.unwrap_err(), PREFIX.len())]
                {
                    assert_eq!(error.valid_up_to(), offset, "{input:?}");
                    assert_eq!(error.error_len(), width, "{input:?}");
                }
                if let Some(bad) = width {
                    self.invalid[bad] += 1;
                    check_retry(input, bad, root);
                } else {
                    let child = usize::try_from(tag).unwrap();
                    assert!(child < index && input.len() < 4);
                    self.visit(table, child, buffer);
                }
            }
            buffer.pop();
        }
    }
}

#[test]
fn every_next_byte_matches_lean_error_width_and_retry() {
    let table: Table = serde_json::from_str(include_str!(
        "../../../../../formal/HoiminOracle/corpus/baseline-utf8.jsonl"
    ))
    .unwrap();
    assert_eq!(table.schema, 1);
    assert_eq!(table.rows.len(), 11);
    assert!(table.rows.iter().all(|row| row.len() == 256));
    let mut walk = Walk {
        scalars: char::MIN..=char::MAX,
        tested: 0,
        invalid: [0; 4],
    };
    walk.visit(&table, table.rows.len(), &mut PREFIX.as_bytes().to_vec());
    assert_eq!(walk.scalars.next(), None);
    assert_eq!(walk.tested, table.tested);
    assert_eq!(walk.tested, 4_518_912);
    assert_eq!(walk.invalid, [0, 9_997, 233_472, 3_145_728]);
}
