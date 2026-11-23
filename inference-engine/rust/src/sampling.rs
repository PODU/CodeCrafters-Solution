use crate::model::softmax;

/// The id with the highest score, the lower id on a tie.
pub fn argmax(logits: &[f64]) -> usize {
    let mut best = 0;
    for (i, &v) in logits.iter().enumerate() {
        if v > logits[best] {
            best = i;
        }
    }
    best
}

/// Temperature, then the top-p nucleus, then walk the renormalised running
/// total until it passes `r`.
pub fn sample_token(logits: &[f64], temperature: f64, top_p: f64, r: f64) -> usize {
    let scaled: Vec<f64> = logits.iter().map(|v| v / temperature).collect();
    let probs = softmax(&scaled);
    let mut order: Vec<usize> = (0..probs.len()).collect();
    // sort_by is stable, so the lower id stays first on a tie.
    order.sort_by(|&a, &b| probs[b].total_cmp(&probs[a]));

    let mut kept = Vec::new();
    let mut mass = 0.0;
    for id in order {
        kept.push(id);
        mass += probs[id];
        if mass >= top_p {
            break;
        }
    }
    let kept_mass: f64 = kept.iter().map(|&id| probs[id]).sum();
    let mut total = 0.0;
    for &id in &kept {
        total += probs[id] / kept_mass;
        if total > r {
            return id;
        }
    }
    *kept.last().expect("kept is never empty")
}
