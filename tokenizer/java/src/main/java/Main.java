import com.google.gson.Gson;
import com.google.gson.GsonBuilder;
import com.google.gson.reflect.TypeToken;
import java.io.FileOutputStream;
import java.io.FileDescriptor;
import java.io.IOException;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/** Byte-level BPE tokenizer for the CodeCrafters "Build your own Tokenizer" challenge. */
public class Main {
  static final int FIRST_MERGE_ID = 256;

  // GPT-2's split pattern, unchanged. UNICODE_CHARACTER_CLASS makes \s match U+00A0.
  static final Pattern GPT2_SPLIT =
      Pattern.compile(
          "'(?:[sdmt]|ll|ve|re)| ?\\p{L}++| ?\\p{N}++| ?[^\\s\\p{L}\\p{N}]++|\\s++$|\\s+(?!\\S)|\\s",
          Pattern.UNICODE_CHARACTER_CLASS);

  static final Gson GSON = new GsonBuilder().disableHtmlEscaping().create();

  static long key(int a, int b) {
    return ((long) a << 32) | (b & 0xffffffffL);
  }

  /** Most frequent neighbouring pair; ties go to the pair that appears first. */
  static int[] topPair(int[] ids) {
    Map<Long, int[]> counts = new LinkedHashMap<>(); // key -> {left, right, count}
    for (int i = 0; i + 1 < ids.length; i++) {
      int left = ids[i], right = ids[i + 1];
      counts.computeIfAbsent(key(left, right), k -> new int[] {left, right, 0})[2]++;
    }
    int[] best = null;
    for (int[] entry : counts.values()) {
      if (best == null || entry[2] > best[2]) best = entry;
    }
    return best == null ? null : new int[] {best[0], best[1]};
  }

  /** Replaces non-overlapping occurrences of (left, right), scanning left to right. */
  static int[] merge(int[] ids, int left, int right, int newId) {
    int[] out = new int[ids.length];
    int n = 0;
    for (int i = 0; i < ids.length; ) {
      if (i + 1 < ids.length && ids[i] == left && ids[i + 1] == right) {
        out[n++] = newId;
        i += 2;
      } else {
        out[n++] = ids[i++];
      }
    }
    return java.util.Arrays.copyOf(out, n);
  }

  static int[] bytesToIds(byte[] data) {
    int[] ids = new int[data.length];
    for (int i = 0; i < data.length; i++) ids[i] = data[i] & 0xff;
    return ids;
  }

  static List<int[]> train(byte[] data, int numMerges) {
    int[] ids = bytesToIds(data);
    List<int[]> merges = new ArrayList<>();
    for (int i = 0; i < numMerges; i++) {
      int[] pair = topPair(ids);
      if (pair == null) break;
      ids = merge(ids, pair[0], pair[1], FIRST_MERGE_ID + i);
      merges.add(pair);
    }
    return merges;
  }

  static Map<Long, Integer> mergeRanks(int[][] merges) {
    Map<Long, Integer> ranks = new HashMap<>();
    for (int rank = 0; rank < merges.length; rank++) {
      ranks.putIfAbsent(key(merges[rank][0], merges[rank][1]), rank);
    }
    return ranks;
  }

  /** Applies learned merges by rank, earliest first, until none applies. */
  static int[] encodeIds(int[] ids, Map<Long, Integer> ranks) {
    while (ids.length >= 2) {
      int bestRank = -1, left = 0, right = 0;
      for (int i = 0; i + 1 < ids.length; i++) {
        Integer rank = ranks.get(key(ids[i], ids[i + 1]));
        if (rank != null && (bestRank < 0 || rank < bestRank)) {
          bestRank = rank;
          left = ids[i];
          right = ids[i + 1];
        }
      }
      if (bestRank < 0) break;
      ids = merge(ids, left, right, FIRST_MERGE_ID + bestRank);
    }
    return ids;
  }

  static List<String> gpt2Chunks(String text) {
    List<String> chunks = new ArrayList<>();
    Matcher m = GPT2_SPLIT.matcher(text);
    while (m.find()) chunks.add(m.group());
    return chunks;
  }

  static List<Integer> encode(byte[] data, int[][] merges, boolean pretokenize) {
    Map<Long, Integer> ranks = mergeRanks(merges);
    List<Integer> out = new ArrayList<>();
    if (!pretokenize) {
      for (int id : encodeIds(bytesToIds(data), ranks)) out.add(id);
      return out;
    }
    for (String chunk : gpt2Chunks(new String(data, StandardCharsets.UTF_8))) {
      for (int id : encodeIds(bytesToIds(chunk.getBytes(StandardCharsets.UTF_8)), ranks)) out.add(id);
    }
    return out;
  }

  static String decode(int[] ids, int[][] merges) {
    List<byte[]> vocab = new ArrayList<>();
    for (int b = 0; b < 256; b++) vocab.add(new byte[] {(byte) b});
    for (int[] m : merges) {
      byte[] a = vocab.get(m[0]), b = vocab.get(m[1]);
      byte[] joined = java.util.Arrays.copyOf(a, a.length + b.length);
      System.arraycopy(b, 0, joined, a.length, b.length);
      vocab.add(joined);
    }
    java.io.ByteArrayOutputStream buf = new java.io.ByteArrayOutputStream();
    for (int id : ids) buf.writeBytes(vocab.get(id));
    return decodeUtf8Lossy(buf.toByteArray());
  }

  /**
   * Decodes UTF-8 with one U+FFFD per maximal subpart of an ill-formed sequence (Unicode
   * chapter 3). {@code new String(bytes, UTF_8)} groups encoded surrogates differently, so the
   * rule is implemented directly.
   */
  static String decodeUtf8Lossy(byte[] buf) {
    StringBuilder sb = new StringBuilder();
    int i = 0;
    while (i < buf.length) {
      int b = buf[i] & 0xff;
      if (b < 0x80) {
        sb.append((char) b);
        i++;
        continue;
      }
      int size, lo = 0x80, hi = 0xBF; // allowed range for the second byte
      if (b >= 0xC2 && b <= 0xDF) size = 2;
      else if (b == 0xE0) { size = 3; lo = 0xA0; }
      else if (b == 0xED) { size = 3; hi = 0x9F; }
      else if (b >= 0xE1 && b <= 0xEF) size = 3;
      else if (b == 0xF0) { size = 4; lo = 0x90; }
      else if (b == 0xF4) { size = 4; hi = 0x8F; }
      else if (b >= 0xF1 && b <= 0xF3) size = 4;
      else {
        sb.append('�');
        i++;
        continue;
      }
      int cp = b & (0xFF >> (size + 1));
      int n = 1;
      for (; n < size && i + n < buf.length; n++) {
        int c = buf[i + n] & 0xff;
        boolean ok = n == 1 ? c >= lo && c <= hi : c >= 0x80 && c <= 0xBF;
        if (!ok) break;
        cp = (cp << 6) | (c & 0x3F);
      }
      if (n == size) sb.appendCodePoint(cp);
      else sb.append('�');
      i += n;
    }
    return sb.toString();
  }

  /** GPT-2's table that stores every byte as a printable character. */
  static String[] byteToUnicode() {
    String[] table = new String[256];
    int extra = 0;
    for (int b = 0; b < 256; b++) {
      boolean printable = (b >= 33 && b <= 126) || (b >= 161 && b <= 172) || (b >= 174 && b <= 255);
      table[b] = new String(Character.toChars(printable ? b : 256 + extra++));
    }
    return table;
  }

  static Map<String, Integer> loadGpt2Merges(Path path) throws IOException {
    String[] lines = Files.readString(path, StandardCharsets.UTF_8).split("\n", -1);
    int start = lines.length > 0 && lines[0].startsWith("#version") ? 1 : 0;
    Map<String, Integer> ranks = new HashMap<>();
    for (int i = start; i < lines.length; i++) {
      String line = lines[i].endsWith("\r") ? lines[i].substring(0, lines[i].length() - 1) : lines[i];
      if (line.isEmpty()) continue;
      int space = line.indexOf(' ');
      if (space < 0) throw new IllegalArgumentException("bad merges.txt line: " + line);
      ranks.putIfAbsent(line.substring(0, space) + " " + line.substring(space + 1), ranks.size());
    }
    return ranks;
  }

  static List<String> bpeSymbols(List<String> symbols, Map<String, Integer> ranks) {
    while (symbols.size() >= 2) {
      int bestRank = -1, bestIndex = -1;
      for (int i = 0; i + 1 < symbols.size(); i++) {
        Integer rank = ranks.get(symbols.get(i) + " " + symbols.get(i + 1));
        if (rank != null && (bestRank < 0 || rank < bestRank)) {
          bestRank = rank;
          bestIndex = i;
        }
      }
      if (bestIndex < 0) break;
      String left = symbols.get(bestIndex), right = symbols.get(bestIndex + 1);
      List<String> merged = new ArrayList<>(symbols.size());
      for (int i = 0; i < symbols.size(); ) {
        if (i + 1 < symbols.size() && symbols.get(i).equals(left) && symbols.get(i + 1).equals(right)) {
          merged.add(left + right);
          i += 2;
        } else {
          merged.add(symbols.get(i++));
        }
      }
      symbols = merged;
    }
    return symbols;
  }

  static List<Integer> encodeGpt2(byte[] data, String vocabDir) throws IOException {
    Map<String, Integer> vocab =
        GSON.fromJson(
            Files.readString(Paths.get(vocabDir, "vocab.json"), StandardCharsets.UTF_8),
            new TypeToken<Map<String, Integer>>() {}.getType());
    Map<String, Integer> ranks = loadGpt2Merges(Paths.get(vocabDir, "merges.txt"));
    String[] table = byteToUnicode();
    Map<String, List<Integer>> cache = new HashMap<>();
    List<Integer> out = new ArrayList<>();
    for (String chunk : gpt2Chunks(new String(data, StandardCharsets.UTF_8))) {
      List<Integer> ids = cache.get(chunk);
      if (ids == null) {
        List<String> symbols = new ArrayList<>();
        for (byte b : chunk.getBytes(StandardCharsets.UTF_8)) symbols.add(table[b & 0xff]);
        ids = new ArrayList<>();
        for (String piece : bpeSymbols(symbols, ranks)) {
          Integer id = vocab.get(piece);
          if (id == null) throw new IllegalStateException("token missing from vocab.json: " + piece);
          ids.add(id);
        }
        cache.put(chunk, ids);
      }
      out.addAll(ids);
    }
    return out;
  }

  static String read(String path) throws IOException {
    return Files.readString(Paths.get(path), StandardCharsets.UTF_8);
  }

  public static void main(String[] args) throws Exception {
    PrintStream stdout = new PrintStream(new FileOutputStream(FileDescriptor.out), true, StandardCharsets.UTF_8);
    if (args.length < 2) {
      System.err.println("usage: your_program.sh <command> <file> [--flag value ...]");
      System.exit(1);
    }
    String command = args[0], path = args[1];
    Map<String, String> flags = new HashMap<>();
    for (int i = 2; i < args.length; i += 2) {
      if (!args[i].startsWith("--") || i + 1 >= args.length) {
        System.err.println("Unexpected argument " + args[i]);
        System.exit(1);
      }
      flags.put(args[i], args[i + 1]);
    }

    Object result;
    switch (command) {
      case "bytes" -> result = bytesToIds(Files.readAllBytes(Paths.get(path)));
      case "top-pair" -> result = topPair(GSON.fromJson(read(path), int[].class));
      case "merge" -> {
        String[] pair = flags.get("--pair").split(",");
        result = merge(GSON.fromJson(read(path), int[].class), Integer.parseInt(pair[0]), Integer.parseInt(pair[1]), FIRST_MERGE_ID);
      }
      case "train" -> result = train(Files.readAllBytes(Paths.get(path)), Integer.parseInt(flags.get("--num-merges")));
      case "encode" -> {
        byte[] data = Files.readAllBytes(Paths.get(path));
        if (flags.containsKey("--vocab")) {
          result = encodeGpt2(data, flags.get("--vocab"));
        } else {
          int[][] merges = GSON.fromJson(read(flags.get("--merges")), int[][].class);
          result = encode(data, merges, "gpt2".equals(flags.get("--pretokenize")));
        }
      }
      case "decode" -> {
        int[][] merges = GSON.fromJson(read(flags.get("--merges")), int[][].class);
        result = decode(GSON.fromJson(read(path), int[].class), merges);
      }
      default -> {
        System.err.println("Unknown command " + command);
        System.exit(1);
        return;
      }
    }
    stdout.println(GSON.toJson(result));
  }
}
