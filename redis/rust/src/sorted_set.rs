//! Members ordered by score, with ties broken by comparing the member bytes.

use std::cmp::Ordering;
use std::collections::{BTreeSet, HashMap};

/// A score with a total order, so it can live in a BTreeSet. Scores are never NaN.
#[derive(Clone, Copy, Debug)]
struct Score(f64);

impl PartialEq for Score {
    fn eq(&self, other: &Score) -> bool {
        self.0.total_cmp(&other.0) == Ordering::Equal
    }
}

impl Eq for Score {}

impl PartialOrd for Score {
    fn partial_cmp(&self, other: &Score) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for Score {
    fn cmp(&self, other: &Score) -> Ordering {
        self.0.total_cmp(&other.0)
    }
}

#[derive(Default)]
pub struct SortedSet {
    // Two views of the same members: one to look up a score, one to keep the order.
    scores: HashMap<Vec<u8>, f64>,
    ordered: BTreeSet<(Score, Vec<u8>)>,
}

impl SortedSet {
    pub fn new() -> SortedSet {
        SortedSet::default()
    }

    /// True when the member is new, false when only its score changed.
    pub fn add(&mut self, name: &[u8], score: f64) -> bool {
        let previous = self.scores.insert(name.to_vec(), score);
        if let Some(old) = previous {
            self.ordered.remove(&(Score(old), name.to_vec()));
        }
        self.ordered.insert((Score(score), name.to_vec()));
        previous.is_none()
    }

    pub fn remove(&mut self, name: &[u8]) -> bool {
        match self.scores.remove(name) {
            Some(score) => {
                self.ordered.remove(&(Score(score), name.to_vec()));
                true
            }
            None => false,
        }
    }

    pub fn score(&self, name: &[u8]) -> Option<f64> {
        self.scores.get(name).copied()
    }

    /// Zero-based position, or `None` when the member isn't here.
    pub fn rank(&self, name: &[u8]) -> Option<usize> {
        let score = self.score(name)?;
        let key = (Score(score), name.to_vec());
        Some(self.ordered.range(..key).count())
    }

    pub fn len(&self) -> usize {
        self.scores.len()
    }

    /// Names from position start to stop, both included.
    pub fn range(&self, start: usize, stop: usize) -> Vec<Vec<u8>> {
        self.ordered
            .iter()
            .skip(start)
            .take(stop + 1 - start)
            .map(|(_, name)| name.clone())
            .collect()
    }

    pub fn members(&self) -> Vec<(Vec<u8>, f64)> {
        self.ordered.iter().map(|(score, name)| (name.clone(), score.0)).collect()
    }
}
