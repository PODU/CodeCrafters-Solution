# frozen_string_literal: true

# A sorted set: members ordered by score, with ties broken by the member's bytes.
# (Named ZSet because older Rubies reserve SortedSet for an extracted gem.)
class ZSet
  def initialize
    # Two views of the same members: one to look up a score, one to keep the order.
    @scores = {}
    @ordered = [] # sorted [score, name] pairs
  end

  # True when the member is new, false when only its score changed.
  def add(name, score)
    previous = @scores[name]
    @scores[name] = score
    discard(previous, name) unless previous.nil?
    entry = [score, name]
    @ordered.insert(lower_bound(entry), entry)
    previous.nil?
  end

  def remove(name)
    score = @scores.delete(name)
    return false if score.nil?

    discard(score, name)
    true
  end

  def score(name)
    @scores[name]
  end

  # Zero-based position, or nil when the member isn't here.
  def rank(name)
    score = @scores[name]
    score.nil? ? nil : lower_bound([score, name])
  end

  def size
    @scores.size
  end

  # Names from position start to stop, both included.
  def range(start, stop)
    (@ordered[start..stop] || []).map { |entry| entry[1] }
  end

  # name => score, for walking every member.
  def scores
    @scores
  end

  private

  def lower_bound(entry)
    @ordered.bsearch_index { |existing| (existing <=> entry) >= 0 } || @ordered.size
  end

  def discard(score, name)
    index = lower_bound([score, name])
    @ordered.delete_at(index) if index < @ordered.size && @ordered[index][1] == name
  end
end
