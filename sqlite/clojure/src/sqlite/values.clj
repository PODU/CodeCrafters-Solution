(ns sqlite.values
  "Comparing and printing column values (nil, Long, Double, String or byte[])."
  (:refer-clojure :exclude [compare format])
  (:import (java.math BigDecimal)
           (java.nio.charset StandardCharsets)
           (java.util Arrays)))

(set! *warn-on-reflection* true)

(defn- sort-class [value]
  (cond
    (nil? value) 0
    (number? value) 1
    (string? value) 2
    :else 3))

(defn compare
  "SQLite's sort order: NULL, then numbers, then text, then blobs. Text
  compares byte by byte as UTF-8, which is the default BINARY collation."
  ^long [a b]
  (let [class-a (sort-class a)
        class-b (sort-class b)]
    (cond
      (not= class-a class-b) (Long/compare class-a class-b)
      (nil? a) 0
      (and (instance? Long a) (instance? Long b)) (Long/compare a b)
      (number? a) (Double/compare (double a) (double b))
      (string? a) (Arrays/compareUnsigned (.getBytes ^String a StandardCharsets/UTF_8)
                                          (.getBytes ^String b StandardCharsets/UTF_8))
      (bytes? a) (Arrays/compareUnsigned ^bytes a ^bytes b)
      :else (throw (IllegalArgumentException. (str "can't compare " a))))))

(defn- as-number [^String text]
  (try
    (Long/parseLong (.strip text))
    (catch NumberFormatException _not-an-integer
      (try
        (Double/parseDouble (.strip text))
        (catch NumberFormatException _not-a-number
          nil)))))

(defn compare-loosely
  "Comparison for WHERE. Like SQLite comparing a text column with a number,
  text that looks like a number is compared as one."
  ^long [a b]
  (cond
    (and (number? a) (string? b)) (compare a (or (as-number b) b))
    (and (string? a) (number? b)) (compare (or (as-number a) a) b)
    :else (compare a b)))

(defn- format-real [^double d]
  (cond
    (Double/isInfinite d) (if (pos? d) "Inf" "-Inf")
    ;; Whole numbers keep a ".0", as in SQLite. Otherwise, print the fewest
    ;; digits that still give back the same double.
    (and (== d (Math/rint d)) (< (Math/abs d) 1e15)) (str (long d) ".0")
    :else (.toString (BigDecimal/valueOf d))))

(defn format
  "Formats a value the way the sqlite3 shell prints it: NULL as nothing at all."
  [value]
  (cond
    (nil? value) ""
    (instance? Double value) (format-real value)
    (bytes? value) (String. ^bytes value StandardCharsets/UTF_8)
    :else (str value)))
