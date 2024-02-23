import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.TreeSet;

/** Members ordered by score, with ties broken alphabetically. */
final class SortedSet {
    private record Member(double score, String name) { }

    private static final Comparator<Member> ORDER =
            Comparator.comparingDouble(Member::score).thenComparing(Member::name);

    // Two views of the same members: one to look up a score, one to keep the order.
    private final Map<String, Double> scores = new HashMap<>();
    private final TreeSet<Member> ordered = new TreeSet<>(ORDER);

    /** True when the member is new, false when only its score changed. */
    boolean add(String name, double score) {
        Double previous = scores.put(name, score);
        if (previous != null) {
            ordered.remove(new Member(previous, name));
        }
        ordered.add(new Member(score, name));
        return previous == null;
    }

    boolean remove(String name) {
        Double score = scores.remove(name);
        if (score == null) {
            return false;
        }
        ordered.remove(new Member(score, name));
        return true;
    }

    Double score(String name) {
        return scores.get(name);
    }

    /** Zero-based position, or null when the member isn't here. */
    Integer rank(String name) {
        Double score = scores.get(name);
        return score == null ? null : ordered.headSet(new Member(score, name)).size();
    }

    int size() {
        return scores.size();
    }

    /** Names from position start to stop, both included. */
    List<String> range(int start, int stop) {
        List<String> names = new ArrayList<>();
        int position = 0;
        for (Member member : ordered) {
            if (position > stop) {
                break;
            }
            if (position >= start) {
                names.add(member.name);
            }
            position++;
        }
        return names;
    }

    Map<String, Double> scores() {
        return scores;
    }
}
