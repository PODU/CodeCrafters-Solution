from app.model import softmax


def argmax(logits):
    """The id with the highest score, the lower id on a tie."""
    best = 0
    for i, value in enumerate(logits):
        if value > logits[best]:
            best = i
    return best


def sample_token(logits, temperature, top_p, r):
    probs = softmax([value / temperature for value in logits])
    # sorted() is stable, so the lower id comes first on a tie.
    order = sorted(range(len(probs)), key=lambda i: -probs[i])

    kept = []
    mass = 0.0
    for token in order:
        kept.append(token)
        mass += probs[token]
        if mass >= top_p:
            break

    kept_mass = 0.0
    for token in kept:
        kept_mass += probs[token]
    total = 0.0
    for token in kept:
        total += probs[token] / kept_mass
        if total > r:
            return token
    return kept[-1]
